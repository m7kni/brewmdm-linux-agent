#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Crypto
import Foundation
import Glibc
import Testing

@Suite("Reports of an enrolled device")
struct LinuxReportTests {
    @Test("An enrolled device reports its observation with a session of its own key")
    func sendsTheFirstReport() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let first = try observation(minute: 0, homebrew: "7.0.0")

        #expect(try await machine.report(first, to: server) == .enrolled)

        #expect(await server.stored == [first.collectedAt: first])
        // A device that no administrator paired gets a session with the older reader.
        #expect(await server.readers == ["10", "9"])
    }

    @Test("A device that was offline comes back as the same device with one new observation")
    func updatesOnceAfterAReconnect() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let first = try observation(minute: 0, homebrew: "7.0.0")
        #expect(try await machine.report(first, to: server) == .enrolled)

        await server.set(offline: true)
        let missed = try observation(minute: 60, homebrew: "7.0.1")
        #expect(try await machine.report(missed, to: server) == .reportNotSent)
        #expect(await server.stored.count == 1)
        #expect(try await machine.start(EnrolmentServer()) == .enrolled)

        await server.set(offline: false)
        await server.loseNextAnswer()
        let sent = await server.uploads.count
        let latest = try observation(minute: 120, homebrew: "7.0.2")
        #expect(try await machine.report(latest, to: server) == .enrolled)
        let uploads = await server.uploads.dropFirst(sent)
        #expect(uploads.count == 2)
        #expect(Set(uploads).count == 1)
        #expect(await server.stored == [first.collectedAt: first, latest.collectedAt: latest])
    }

    @Test("An observation that is missing, empty, changed or open to others is not sent")
    func refusesUnusableObservations() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let bytes = try JSONEncoder().encode(observation(minute: 0, homebrew: "7.0.0"))
        let text = try #require(String(bytes: bytes, encoding: .utf8))
        let hash = try observation(minute: 0, homebrew: "7.0.0").contentHash
        let changed = Data(text.replacingOccurrences(of: hash, with: String(hash.reversed())).utf8)

        #expect(try await machine.report(bytes: nil, to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: Data(), to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: changed, to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: bytes, mode: 0o660, to: server) == .unusableObservation)
        #expect(await server.readers.isEmpty)
        #expect(try await machine.report(bytes: bytes, to: server) == .enrolled)
    }

    @Test("A device that the server no longer knows says so and keeps its enrolment")
    func reportsARefusal() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        await server.retire()
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .reportRefused)
        #expect(await server.uploads.isEmpty)
        #expect(try await machine.start(EnrolmentServer()) == .enrolled)
    }

    private func enrolledMachine() async throws -> (Machine, ReportServer) {
        let key = P256.Signing.PrivateKey()
        let machine = try Machine(key: key.rawRepresentation)
        do {
            let device = try await machine.open(EnrolmentServer(), request: testRequest)
            return (machine, ReportServer(device: device, publicKey: key.publicKey.x963Representation))
        } catch {
            machine.remove()
            throw error
        }
    }

    private func observation(minute: Int, homebrew version: String) throws -> HomebrewInventorySnapshotV2 {
        let content = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: HomebrewInventoryContentV1(
                hashRevision: HomebrewInventoryProtocolV1.contentHashRevision,
                sourceFormat: HomebrewInventoryProtocolV1.sourceFormat, formulae: [], casks: []),
            outdated: .init(sourceFormat: HomebrewInventoryProtocolV2.outdatedSourceFormat, formulae: [], casks: []),
            catalogueMetadata: [])
        let time = String(format: "%02d:%02d", 8 + minute / 60, minute % 60)
        return HomebrewInventorySnapshotV2(
            collectedAt: "2026-08-03T\(time):00.000Z", agentVersion: "1.0.0", endpointUpdateVariant: .production,
            sourceVersions: .init(homebrewVersion: version, workbrewVersion: nil), content: content,
            contentHash: try HomebrewInventoryConformance.contentHash(for: content))
    }
}

extension Machine {
    fileprivate func report(_ snapshot: HomebrewInventorySnapshotV2, to server: ReportServer) async throws -> AgentOutcome {
        // The report service writes one line.
        try await report(bytes: JSONEncoder().encode(snapshot) + Data("\n".utf8), to: server)
    }

    /// What the daemon does after the report service has started it.
    fileprivate func report(bytes: Data?, mode: mode_t = 0o640, to server: ReportServer) async throws -> AgentOutcome {
        let directory = root + "/report"
        try #require(mkdir(directory, 0o750) == 0 || errno == EEXIST)
        if let bytes {
            let file = directory + "/" + LinuxReport.name
            try bytes.write(to: URL(fileURLWithPath: file))
            try #require(chmod(file, mode) == 0)
        }
        let device = try await open(EnrolmentServer())
        let key = LinuxSignerClient(socketPath: signer.path, trusts: { _ in true })
        do {
            try await LinuxReport(directory: directory, owner: geteuid(), key: key, transport: server, pause: { _ in })
                .send(for: device)
            return .enrolled
        } catch {
            return error
        }
    }
}

/// Answers one enrolled device as the server does. It keeps one observation for each collection time.
private actor ReportServer: DeviceHTTPTransport {
    private(set) var readers = [String]()
    private(set) var uploads = [Data]()
    private(set) var stored = [String: HomebrewInventorySnapshotV2]()
    private let device: DeviceEnrollmentBindingV5
    private let publicKey: String
    private var challenges = [String: DeviceAuthenticationSignedEnvelopeV2]()
    private var token: String?
    private var isOffline = false
    private var isRetired = false
    private var losesAnswer = false

    init(device: DeviceEnrollmentBindingV5, publicKey: Data) {
        self.device = device
        self.publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey)
    }

    func set(offline: Bool) { isOffline = offline }
    func retire() { isRetired = true }
    func loseNextAnswer() { losesAnswer = true }

    func challenge(body: Data) async throws -> DeviceHTTPResponse {
        guard !isOffline else { throw AgentHTTPTransportError.transportFailed }
        let candidate = try object(body)
        let schema = try #require(candidate["schemaId"] as? String)
        let reader = try #require(schema.components(separatedBy: ":v").last)
        readers.append(reader)
        guard !isRetired, candidate["deviceId"] as? String == device.deviceId, candidate["keyId"] as? String == device.keyId else {
            return try answer(401, [:])
        }
        guard reader == "9" else { return try answer(409, ["error": "reader-pair-required", "retryable": false]) }
        let envelope = DeviceAuthenticationSignedEnvelopeV2(
            instanceId: device.instanceId, proofKind: .deviceSession, challenge: encoded(UInt8(readers.count)),
            challengeId: UUID().uuidString.lowercased(), deviceId: device.deviceId, keyId: device.keyId, method: "POST",
            registeredRoute: "/agent/v1/authentication/session", issuedAt: now, expiresAt: now + 300,
            bodyDigest: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: body))))
        challenges[envelope.challengeId] = envelope
        return try answer(
            200,
            [
                "messageType": "proof-challenge", "protocolVersion": 2, "instanceId": envelope.instanceId,
                "proofKind": "device-session", "challenge": envelope.challenge, "challengeId": envelope.challengeId,
                "deviceId": envelope.deviceId, "keyId": envelope.keyId, "method": envelope.method,
                "registeredRoute": envelope.registeredRoute, "issuedAt": now, "expiresAt": now + 300,
                "bodyDigest": envelope.bodyDigest,
            ])
    }

    func session(body: Data, idempotencyKey _: String) async throws -> DeviceHTTPResponse {
        let proof = try object(body)
        let id = try #require(proof["challengeId"] as? String)
        // A challenge is good for one session.
        let issued = challenges.removeValue(forKey: id)
        let envelope = try #require(issued)
        let signature = try #require(proof["signature"] as? String)
        guard try DeviceAuthenticationProtocolV2.verifySignature(publicKey: publicKey, signature: signature, envelope: envelope) else {
            return try answer(401, [:])
        }
        let token = encoded(UInt8(100 + readers.count))
        self.token = token
        let session: [String: Any] = [
            "messageType": "device-session", "protocolVersion": 2, "authorizationScheme": "Bearer", "sessionToken": token,
            "issuedAt": now, "idleExpiresAt": now + 300, "expiresAt": now + 900,
        ]
        let receipt = [
            "instanceId": device.instanceId, "deviceId": device.deviceId, "keyId": device.keyId, "challengeId": id,
            "sessionId": UUID().uuidString.lowercased(), "issuedAt": time(now), "idleExpiresAt": time(now + 300),
            "absoluteExpiresAt": time(now + 900),
        ]
        return try answer(200, ["credentialState": "issued", "receipt": receipt, "session": session])
    }

    func inventory(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        let bytes = credential.withUnsafeBytes { Data($0) }
        guard DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes) == token else { return try answer(401, [:]) }
        uploads.append(body)
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: body)
        let known = stored[snapshot.collectedAt]
        guard known == nil || known == snapshot else { return try answer(409, ["error": "conflict"]) }
        stored[snapshot.collectedAt] = snapshot
        if losesAnswer {
            losesAnswer = false
            throw AgentHTTPTransportError.transportFailed
        }
        let receipt: [String: Any] = [
            "id": "123e4567-e89b-42d3-a456-426614174008", "collectedAt": snapshot.collectedAt, "acceptedAt": time(now),
            "becameCurrent": true,
        ]
        return try answer(200, ["status": known == nil ? "committed" : "replayed", "receipt": receipt])
    }

    private func object(_ body: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func answer(_ status: Int, _ fields: [String: Any]) throws -> DeviceHTTPResponse {
        DeviceHTTPResponse(statusCode: status, retryAfter: nil, body: try JSONSerialization.data(withJSONObject: fields))
    }

    private func encoded(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }

    private func time(_ seconds: UInt64) -> String {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return clock.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }
}
#endif
