#if os(Linux)
import BrewMDMDeviceProof
@testable import BrewMDMLinuxEnrolment
@testable import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc
import Synchronization
import Testing

@Suite("Enrolment of a Linux device")
struct LinuxEnrolmentTests {
    @Test("Only an opted-in enrolment requests a bootstrap and an invalid answer grants no trust", arguments: [false, true])
    func bootstrapCandidate(optedIn: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        if optedIn {
            try Data().write(to: URL(fileURLWithPath: machine.root + "/settings/enable-formula-operations"))
        }
        let device = try await machine.open(server, request: testRequest)
        #expect(try await machine.open(server) == device)
        #expect(await server.bootstrapRequests == (optedIn ? 1 : 0))
        #expect(!FileManager.default.fileExists(atPath: machine.state + "/policy-bootstrap.candidate"))
        #expect(!FileManager.default.fileExists(atPath: machine.root + "/settings/policy-bootstrap.json"))
    }

    @Test("A signer lost after the initial key check is a local failure")
    func signerDuringClaim() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        let file = machine.root + "/request"
        try JSONEncoder().encode(testRequest).write(to: URL(fileURLWithPath: file))
        let descriptor = open(file, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let checks = Mutex(0)
        let key = LinuxSignerClient(
            socketPath: machine.signer.path,
            trusts: { _ in
                checks.withLock {
                    $0 += 1
                    return $0 <= 2
                }
            })
        let client = LinuxEnrolment(
            inputs: AgentInputs(settingsDirectory: machine.root + "/settings", settingsOwner: geteuid(), request: descriptor),
            store: machine.store, key: key, transport: { _ in server }, unixSeconds: { now }, pause: { _ in })
        await #expect(throws: AgentOutcome.signerUnavailable) { try await client.run() }
        #expect(checks.withLock { $0 } > 2)
        #expect(machine.store.isEmpty)
    }

    @Test("Repeated server errors bound the claim attempts and leave no binding")
    func unavailableClaim() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        await server.stopClaims()
        #expect(try await machine.start(server, request: testRequest) == .unreachable)
        #expect(await server.claims.count == 5)
        #expect(machine.store.isEmpty)
    }

    @Test("A missing machine ID leaves the token unused")
    func beforeClaim() async throws {
        var machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        machine.origin = nil
        #expect(try await machine.start(server, request: testRequest) == .machineChanged)
        #expect(await server.requestCount == 0)
        #expect(machine.store.isEmpty)
        machine.origin = MachineOrigin(machine: "fixture", addresses: [])
        #expect(try await machine.start(server, request: testRequest) == .enrolled)
    }

    @Test("A failed fingerprint publication never leaves a binding behind")
    func markerFirst() throws {
        let machine = try Machine()
        defer { machine.remove() }
        let temporary = machine.state + "/" + AgentFiles.temporaryName(LinuxBindingStore.marker)
        try #require(mkdir(temporary, 0o700) == 0)
        #expect(throws: AgentOutcome.enrolmentNotStored) { try machine.store.create(Data("binding".utf8)) }
        #expect(!FileManager.default.fileExists(atPath: machine.binding))
    }

    @Test("A token enrols the device once, and later starts open what was stored")
    func enrolsOnce() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()

        #expect(try await machine.start(server, request: testRequest) == .enrolled)
        var status = stat()
        let found = lstat(machine.binding, &status)
        #expect(found == 0)
        #expect(status.st_mode & 0o7777 == 0o600)
        let record = try Data(contentsOf: URL(fileURLWithPath: machine.binding))
        let sent = await server.requestCount

        #expect(try await machine.start(server) == .enrolled)
        // An enrolled device does not look at a new request.
        #expect(try await machine.start(server, request: testRequest) == .enrolled)
        #expect(await server.requestCount == sent)
        #expect(try Data(contentsOf: URL(fileURLWithPath: machine.binding)) == record)
    }

    @Test("Only the start that enrols is new, also when an interrupted command left its request")
    func knowsANewEnrolment() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        #expect(try await machine.run(server, request: testRequest).isNew)
        #expect(try await !machine.run(server, request: nil).isNew)
        #expect(try await !machine.run(server, request: testRequest).isNew)
    }

    @Test("Each step survives a lost answer, and the completion is repeated unchanged")
    func repeatsLostAnswers() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer(losing: Set(EnrolmentServer.Step.allCases))

        #expect(try await machine.start(server, request: testRequest) == .enrolled)
        let bodies = await server.completions
        let keys = await server.completionKeys
        try #require(bodies.count == 2 && keys.count == 2)
        #expect(bodies[0] == bodies[1])
        #expect(keys[0] == keys[1])
    }

    @Test("A device that stopped before it stored the enrolment does not claim to be enrolled")
    func reportsAnEnrolmentThatWasNotStored() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        #expect(try await machine.start(server, request: testRequest) == .enrolled)
        // A stop after the marker but before the binding must leave the enrolment blocked.
        #expect(unlink(machine.binding) == 0)
        #expect(try await machine.start(server) == .damagedEnrolment)
        #expect(!machine.store.isEmpty)
        // The same state as a stop between the server's answer and the first write.
        #expect(unlink(machine.state + "/" + LinuxBindingStore.marker) == 0)

        #expect(try await machine.start(server) == .notEnrolled)
        #expect(try await machine.start(server, request: testRequest) == .tokenRefused)
        #expect(machine.store.isEmpty)

        // A stop during the write.
        let sent = await server.requestCount
        try Data().write(to: URL(fileURLWithPath: machine.state + "/.\(LinuxBindingStore.name).new"))
        #expect(try await machine.start(server, request: testRequest) == .damagedEnrolment)
        #expect(await server.requestCount == sent)
    }

    @Test(
        "A receipt for another claim, key, name or platform is not stored",
        arguments: [
            ["claimId": "123e4567-e89b-42d3-a456-426614174009"], ["keyId": "123e4567-e89b-42d3-a456-426614174009"],
            ["deviceName": "Another host"],
            [
                "platform": "macos", "deviceIdentityCustody": "system-keychain-root-helper/v1",
                "homebrewPrefix": "/opt/homebrew",
            ],
        ])
    func refusesAnotherReceipt(_ changes: [String: String]) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        #expect(try await machine.start(EnrolmentServer(receipt: changes), request: testRequest) == .serverRefused)
        #expect(machine.store.isEmpty)
    }

    @Test("A refused token is tried once, for Linux, and leaves nothing behind")
    func reportsARefusedToken() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        let unknown = EnrolmentRequest(token: "CAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg", deviceName: "Build host")

        #expect(try await machine.start(server, request: unknown) == .tokenRefused)
        let claims = await server.claims
        try #require(claims.count == 1)
        let claim = try #require(try JSONSerialization.jsonObject(with: claims[0]) as? [String: Any])
        #expect(claim["protocolVersion"] as? Int == 3)
        #expect(claim["platform"] as? String == "linux")
        #expect(machine.store.isEmpty)
    }

    @Test("Two machines made from one image cannot both enrol")
    func refusesACopiedKey() async throws {
        let key = P256.Signing.PrivateKey().rawRepresentation
        let first = try Machine(key: key)
        defer { first.remove() }
        let second = try Machine(key: key)
        defer { second.remove() }
        let server = EnrolmentServer()

        #expect(try await first.start(server, request: testRequest) == .enrolled)
        await server.issueToken()
        #expect(try await second.start(server, request: testRequest) == .serverRefused)
        #expect(second.store.isEmpty)
        #expect(try await first.start(server) == .enrolled)
    }

    enum Damage: CaseIterable { case changedByte, empty, tooLong, readable, linked, otherKey, otherServer }

    @Test("A stored enrolment that does not open is reported, kept and never replaced", arguments: Damage.allCases)
    func reportsDamage(_ damage: Damage) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        #expect(try await machine.start(server, request: testRequest) == .enrolled)
        await server.issueToken()
        let file = URL(fileURLWithPath: machine.binding)
        var record = try Data(contentsOf: file)
        switch damage {
        case .changedByte: record[record.count / 2] ^= 1
        case .empty: record = Data()
        case .tooLong: record.append(0)
        case .readable: #expect(chmod(machine.binding, 0o644) == 0)
        case .linked: #expect(link(machine.binding, machine.root + "/copy") == 0)
        case .otherServer: try machine.use(server: "https://other.example.com")
        case .otherKey:
            let other = try Machine()
            defer { other.remove() }
            #expect(try await other.start(EnrolmentServer(), request: testRequest) == .enrolled)
            record = try Data(contentsOf: URL(fileURLWithPath: other.binding))
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: record)
        try handle.close()
        let sent = await server.requestCount

        #expect(try await machine.start(server, request: testRequest) == .damagedEnrolment)
        #expect(await server.requestCount == sent)
        #expect(try Data(contentsOf: file) == record)
    }

    @Test("Nothing is sent when the signer is not the one expected")
    func requiresTheSigner() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        #expect(try await machine.start(server, request: testRequest, trustsSigner: false) == .signerUnavailable)
        #expect(await server.requestCount == 0)
    }

    @Test("The signer is checked before the daemon sends anything")
    func checksTheSignerFirst() async throws {
        let path = NSTemporaryDirectory() + "/s-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        let listener = brewmdm_listen(path)
        try #require(listener >= 0)
        defer {
            close(listener)
            unlink(path)
        }
        // A daemon that asked first would wait this long for an answer.
        let client = LinuxSignerClient(socketPath: path, trusts: { _ in false }, patienceMilliseconds: 100)
        await #expect(throws: DeviceIdentityError.self) { try await client.publicKeyX963() }
        let connection = brewmdm_accept(listener)
        try #require(connection >= 0)
        defer { close(connection) }
        var byte: UInt8 = 0
        #expect(brewmdm_receive(connection, &byte, 1, 100) <= 0)
    }

    @Test("The signer is checked again before its answer counts")
    func checksTheSignerAgain() async throws {
        let signer = try RunningSigner()
        defer { signer.stop() }
        let trusted = LinuxSignerClient(socketPath: signer.path, trusts: { _ in true })
        #expect(try await trusted.publicKeyX963().count == 65)

        let checks = Mutex(0)
        let changed = LinuxSignerClient(
            socketPath: signer.path,
            trusts: { _ in
                checks.withLock {
                    $0 += 1
                    return $0 == 1
                }
            })
        await #expect(throws: DeviceIdentityError.self) { try await changed.publicKeyX963() }
        #expect(checks.withLock { $0 } == 2)
    }

    @Test("A stored enrolment cannot be written over")
    func writesOnce() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        try machine.store.create(Data("first".utf8))
        #expect(throws: AgentOutcome.enrolmentNotStored) { try machine.store.create(Data("second".utf8)) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: machine.binding)) == Data("first".utf8))
    }

    @Test("The signer is root in the signer's own service")
    func recognisesTheSigner() {
        func isSigner(user: uid_t = 0, group: String = "0::/system.slice/brewmdm-signer.service\n") -> Bool {
            LinuxSignerClient.isSigner(SignerPeerFacts(user: user, controlGroup: group, status: "", startedAtTick: 1))
        }
        #expect(isSigner())
        #expect(!isSigner(user: 990))
        #expect(!isSigner(group: "0::/init.scope\n"))
        #expect(!isSigner(group: "0::/system.slice/brewmdm-signer.service/child\n"))
        #expect(!isSigner(group: "0::/user.slice/brewmdm-signer.service\n"))
    }

    @Test(
        "An address that a binding cannot hold is refused before anything is sent",
        arguments: ["http://mdm.example.com", "https://mdm.example.com/", "https://MDM.example.com", "https://a@mdm.example.com", ""])
    func refusesUnusableServers(_ address: String) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        try machine.use(server: address)
        let server = EnrolmentServer()
        #expect(try await machine.start(server, request: testRequest) == .unusableSettings)
        #expect(await server.requestCount == 0)
    }
}
#endif
