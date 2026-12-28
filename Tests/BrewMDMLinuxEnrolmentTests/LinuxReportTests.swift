#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
@testable import BrewMDMLinuxAgent
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Crypto
import Foundation
import Glibc
import Testing

@Suite("Reports of an enrolled device")
struct LinuxReportTests {
    @Test("A lost signer during the session is distinct from a server refusal")
    func signerDuringReport() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let body = try JSONEncoder().encode(observation(minute: 0, homebrew: "7.0.0"))
        #expect(try await machine.report(bytes: body, to: server, trustsSigner: false) == .signerUnavailable)
        #expect(await server.uploads.isEmpty)
        #expect(try await machine.report(bytes: nil, to: server) == .enrolled)
    }

    @Test("A server error on facts cannot disown inventory the server already accepted")
    func rejectedFacts() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        await server.failFacts()
        let result = try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server)
        #expect(result.rawValue == 25)
        #expect(result.explanation.contains("accepted inventory"))
        #expect(await server.stored.count == 1)
        #expect(await server.facts.count == 1)
    }

    @Test("An undocked machine still sends inventory and device facts")
    func undocked() async throws {
        var (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        machine.origin = MachineOrigin(machine: "fixture", addresses: [])
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .enrolled)
        #expect(await server.stored.count == 1)
        #expect(await server.facts.count == 1)
    }

    @Test("An unwritable report store is distinct from invalid observation data")
    func reportDisk() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let directory = machine.root + "/prepared"
        try #require(mkdir(directory, 0o700) == 0)
        let blocked = directory + "/" + AgentFiles.temporaryName(PreparedInventory.name)
        try #require(mkdir(blocked, 0o700) == 0)
        let result = try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server)
        #expect(result.rawValue == 23)
        #expect(result.explanation.contains("/var/lib/brewmdm-report"))
        for blocks in [true, false] {
            var volume = statvfs()
            volume.f_bavail = blocks ? 0 : 1
            volume.f_files = 1
            volume.f_favail = blocks ? 1 : 0
            let full = try await machine.report(bytes: nil, to: server, volume: volume)
            #expect(full == .storageFull)
            #expect(full.rawValue == 27 && full.explanation.contains("inodes"))
        }
        #expect(await server.uploads.isEmpty)
        try #require(rmdir(blocked) == 0)
        #expect(try await machine.report(bytes: nil, to: server) == .enrolled)
    }

    @Test("Missing device facts leave the accepted inventory visible and report partial delivery")
    func missingFacts() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let bytes = try JSONEncoder().encode(observation(minute: 0, homebrew: "7.0.0"))
        let result = try await machine.report(bytes: bytes, to: server, architecture: "unknown")
        #expect(result.rawValue == 24)
        #expect(result.explanation.contains("facts"))
        #expect(await server.stored.count == 1)
        #expect(await server.facts.isEmpty)
    }

    @Test("A timeout on device facts retries the same bytes")
    func factsTimeout() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        await server.timeoutNextFacts()
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .enrolled)
        let attempts = await server.facts
        try #require(attempts.count == 2)
        #expect(attempts[0] == attempts[1])
    }

    @Test("A server error at each hourly report keeps the binding and recovers with the latest observation")
    func reportOutage() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let binding = try machine.store.read()
        await server.failInventory(true)
        for minute in [0, 60] {
            let result = try await machine.report(observation(minute: minute, homebrew: "7.0.0"), to: server)
            #expect(result != .enrolled)
            #expect(result.explanation.contains("server health"))
        }
        #expect(await server.stored.isEmpty)
        #expect(await server.uploads.count == 2)
        #expect(try machine.store.read() == binding)
        await server.failInventory(false)
        #expect(try await machine.report(bytes: nil, to: server) == .enrolled)
        #expect(await server.stored.count == 1)
    }

    @Test("A reporting-only installation stays on the inventory reader before opening a channel")
    func reportingOnlyReader() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer())
        let key = LinuxSignerClient(socketPath: machine.signer.path, trusts: { _ in true })
        let report = LinuxReport(settings: machine.root, state: machine.store, key: key, transport: server)
        #expect(throws: FormulaRuntime.Unreleased.reportingOnly) { try FormulaRuntime(report: report, device: device) }
        let fields: [String: Any] = [
            "protocolVersion": device.protocolVersion, "origin": device.origin, "instanceId": device.instanceId,
            "claimId": device.claimId, "deviceId": device.deviceId, "keyId": device.keyId,
            "deviceKeyFingerprint": device.deviceKeyFingerprint, "deviceAuthorityVersion": device.deviceAuthorityVersion,
            "platform": device.platform, "deviceIdentityCustody": device.deviceIdentityCustody,
            "homebrewPrefix": "/opt/homebrew", "approvalSource": device.approvalSource,
        ]
        let unsupported = try JSONDecoder().decode(DeviceEnrollmentBindingV5.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(throws: FormulaRuntime.Unreleased.unsupported) { try FormulaRuntime(report: report, device: unsupported) }
    }

    @Test("Two daemon starts send the same bytes for one observation even if policy disappears")
    func replaysPreparedInventory() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer())
        var authority = PreviewAuthority(device: device)
        authority.allowsTree = true
        try authority.bootstrap().write(to: URL(fileURLWithPath: machine.root + "/settings/policy-bootstrap.json"))
        await server.setPolicy(try authority.policy())
        let line = try homebrew(installed: "2.2.1", at: now, catalogue: true)
        #expect(try await machine.report(bytes: line, to: server) == .enrolled)
        let first = try #require(await server.uploads.first)
        #expect(try HomebrewInventoryConformance.decodeSnapshotV2(from: first).content.catalogueMetadata.count == 1)

        await server.setPolicy(nil)
        #expect(try await machine.report(bytes: nil, to: server) == .enrolled)
        #expect(await server.uploads == [first, first])
        #expect(await server.facts.count == 2)
        #expect(await server.policyReads == 1)

        let next = try homebrew(installed: "2.2.1", at: now - 1, catalogue: true)
        #expect(try await machine.report(bytes: next, to: server) == .enrolled)
        let last = try #require(await server.uploads.last)
        #expect(try HomebrewInventoryConformance.decodeSnapshotV2(from: last).content.catalogueMetadata.isEmpty)
    }

    enum InventoryCancellation: CaseIterable, Sendable {
        case beforeSend, afterAcknowledgement, afterLostReply, beforeRetry
    }

    @Test("Cancelling inventory respects an acknowledged reply and preserves the bytes for another start", arguments: InventoryCancellation.allCases)
    func cancelsInventory(_ timing: InventoryCancellation) async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let line = try homebrew(installed: "2.2.1", at: now)
        let observation = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
        switch timing {
        case .beforeSend: break
        case .afterAcknowledgement: await server.cancelNextInventoryReply(acknowledged: true)
        case .afterLostReply: await server.cancelNextInventoryReply(acknowledged: false)
        case .beforeRetry: await server.loseNextAnswer()
        }

        let report = Task {
            if timing == .beforeSend { withUnsafeCurrentTask { $0?.cancel() } }
            let outcome = try await machine.report(
                bytes: line, to: server,
                pause: { _ in
                    #expect(timing == .beforeRetry)
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                })
            #expect(Task.isCancelled)
            return outcome
        }
        let outcome = try await report.value
        let uploads = await server.uploads
        let expected = [observation.collectedAt: observation]
        if timing == .beforeSend {
            #expect(await server.readers.isEmpty)
            #expect(uploads.isEmpty)
            #expect(await server.stored.isEmpty)
        } else {
            #expect(uploads.count == 1)
            #expect(await server.stored == expected)
        }

        if timing == .afterAcknowledgement {
            #expect(outcome == .enrolled)
            #expect(await server.facts.count == 1)
        } else {
            #expect(outcome == .reportNotSent)
            #expect(await server.facts.isEmpty)
            #expect(try await machine.report(bytes: nil, to: server) == .enrolled)
            let replayed = await server.uploads
            let original = try #require(replayed.first)
            #expect(replayed == (timing == .beforeSend ? [original] : [original, original]))
            #expect(await server.stored == expected)
        }
    }

    @Test("Damage after an attempted upload blocks reprojection until the observer supplies a new snapshot")
    func damagedInventory() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let directory = machine.root + "/prepared"
        try #require(mkdir(directory, 0o700) == 0)
        let file = URL(fileURLWithPath: directory + "/" + PreparedInventory.name)
        try Data("interrupted".utf8).write(to: file)
        try #require(chmod(file.path, 0o600) == 0)
        let first = try observation(minute: 0, homebrew: "7.0.0")
        #expect(try await machine.report(first, to: server) == .enrolled)
        try Data("damaged".utf8).write(to: file)
        #expect(try await machine.report(bytes: nil, to: server) == .unusableObservation)
        try FileManager.default.removeItem(at: file)
        #expect(try await machine.report(bytes: nil, to: server) == .unusableObservation)
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.1"), to: server) == .unusableObservation)
        #expect(await server.uploads.count == 1)
        #expect(try await machine.report(observation(minute: 1, homebrew: "7.0.1"), to: server) == .enrolled)
        #expect(await server.stored.count == 2)
    }

    @Test("Only verified policy terms carry the installed formula catalogue through the device session")
    func scopesCatalogue() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer())
        var authority = PreviewAuthority(device: device)
        var prohibiting = authority
        prohibiting.revision = 5
        let prohibited = try prohibiting.policy(version: 2)
        authority.allowsTree = true
        let allowed = try authority.policy(version: 3)
        let trust = URL(fileURLWithPath: machine.root + "/settings/policy-bootstrap.json")
        func report(_ secondsAgo: UInt64, policy: Data?) async throws -> [String] {
            await server.setPolicy(policy)
            let line = try homebrew(installed: "2.2.1", at: now - secondsAgo, catalogue: true)
            let local = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
            #expect(local.content.catalogueMetadata.map(\.identity) == ["homebrew/core/tree"])
            #expect(try await machine.report(bytes: line, to: server) == .enrolled)
            let sent = try #require(await server.stored[local.collectedAt])
            #expect(sent.content.installed == local.content.installed)
            #expect(sent.content.outdated == local.content.outdated)
            if let detail = sent.content.catalogueMetadata.first {
                #expect(detail.availableVersion == "2.2.4")
                #expect(detail.description == "List a directory")
                #expect(detail.availability.platform == "linux")
                #expect(detail.availability.status == "bottle")
                #if arch(arm64)
                #expect(detail.availability.bottleTag == "arm64_linux")
                #else
                #expect(detail.availability.bottleTag == "x86_64_linux")
                #endif
            }
            return sent.content.catalogueMetadata.map(\.identity)
        }
        #expect(try await report(9, policy: allowed).isEmpty)
        #expect(await server.policyReads == 0)
        try authority.bootstrap().write(to: trust)
        await server.loseNextAnswer()
        #expect(try await report(8, policy: allowed) == ["homebrew/core/tree"])
        #expect(await server.policyReads == 1)
        #expect(await Set(server.uploads.suffix(2)).count == 1)
        #expect(try await report(12, policy: allowed) == ["homebrew/core/tree"])
        authority.revision = 4
        await server.setPolicy(try authority.policy(version: 2))
        #expect(try await machine.report(bytes: homebrew(installed: "2.2.1", at: now - 11), to: server) == .enrolled)
        let store = try LinuxPolicyStore(files: machine.store, device: device, bootstrap: Data(contentsOf: trust))
        #expect(try store.recover()?.floor.revision == 4)
        #expect(try await report(10, policy: allowed).isEmpty)
        #expect(try await report(7, policy: prohibited).isEmpty)
        #expect(try store.recover()?.floor.revision == 5)
        authority.revision = 6
        let unchanged = try authority.policy(version: 2, issued: now - 7201)
        #expect(try await report(6, policy: unchanged) == ["homebrew/core/tree"])
        #expect(try await report(13, policy: unchanged) == ["homebrew/core/tree"])
        #expect(try await report(14, policy: authority.policy(version: 2)).isEmpty)
        authority.revision = 7
        var other = PreviewAuthority(device: device)
        other.allowsTree = true
        other.revision = 7
        #expect(try await report(15, policy: other.policy(version: 2)).isEmpty)
        #expect(try await report(16, policy: authority.policy(version: 2, issued: now + 1)).isEmpty)
        #expect(try await report(7201, policy: unchanged).isEmpty)
        #expect(try store.recover()?.floor.revision == 6)
        #expect(try await report(5, policy: authority.policy(cask: true)).isEmpty)
        #expect(try await report(4, policy: authority.policy(target: device.keyId)).isEmpty)
        #expect(try await report(3, policy: Data("invalid".utf8)).isEmpty)
        #expect(try await report(2, policy: nil).isEmpty)
        let reads = await server.policyReads
        try #require(chmod(trust.path, 0o666) == 0)
        #expect(try await report(1, policy: allowed).isEmpty)
        #expect(await server.policyReads == reads)
    }

    @Test("An enrolled device reports its observation with a session of its own key")
    func sendsTheFirstReport() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let first = try observation(minute: 0, homebrew: "7.0.0")

        #expect(try await machine.report(first, to: server) == .enrolled)

        #expect(await server.stored == [first.collectedAt: first])
        #expect(await server.readers == ["1"], "expected a single capability-free reporting session")

        let body = try #require(await server.facts.first)
        guard case .linux(let facts) = try DeviceFactsProtocolV3.decode(body) else {
            Issue.record("Expected Linux device facts")
            return
        }
        let info = try String(contentsOfFile: "/proc/meminfo", encoding: .utf8)
        let total = try #require(info.split(separator: "\n").first { $0.hasPrefix("MemTotal:") })
        let kibibytes = try #require(UInt64(total.split(whereSeparator: \.isWhitespace)[1]))
        #expect(facts.hardware.physicalMemoryBytes == kibibytes * 1024)
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: "/")
        let size = try #require(attributes[.systemSize] as? NSNumber)
        #expect(facts.hardware.storageCapacityBytes == size.uint64Value)
        let available = try #require(facts.hardware.storageFreeBytes)
        #expect(available <= size.uint64Value)
    }

    @Test("The root filesystem can be full, reserved or too large to report")
    func capacityLimits() throws {
        var root = statvfs()
        root.f_frsize = 1024
        root.f_bsize = 4096
        root.f_blocks = 100
        root.f_bfree = 60
        root.f_bavail = 40
        var facts = LinuxDeviceFacts()
        func hardware(pages: Int = -1) throws -> DeviceHardwareV1 {
            facts.readCapacity = { [root] in LinuxCapacity(pages: pages, pageSize: 4096, root: root) }
            let bytes = try #require(facts.encoded(at: Date()))
            guard case .linux(let record) = try DeviceFactsProtocolV3.decode(bytes) else { throw AgentOutcome.unusableObservation }
            return record.hardware
        }
        let measured = try hardware()
        #expect(measured.storageCapacityBytes == 102400)
        #expect(measured.storageFreeBytes == 40960)
        #expect(measured.physicalMemoryBytes == nil)
        root.f_bavail = 0
        #expect(try hardware().storageFreeBytes == 0)
        root.f_bavail = 101
        #expect(try hardware().storageFreeBytes == nil)
        root.f_blocks = .max
        #expect(try hardware().storageCapacityBytes == nil)
        #expect(try hardware(pages: 1 << 41).physicalMemoryBytes == nil)
        #expect(try hardware(pages: .max).physicalMemoryBytes == nil)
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
        let uploads = await server.uploads
        let retries = uploads.dropFirst(sent)
        #expect(retries.count == 2)
        #expect(Set(retries).count == 1)
        #expect(uploads.allSatisfy { $0.last != 0x0A })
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

        #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
            try homebrew(installed: "2.2.1", at: now, formulaNames: "tree\nmissing\n")
        }
        #expect(try await machine.report(bytes: nil, to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: Data(), to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: changed, to: server) == .unusableObservation)
        #expect(try await machine.report(bytes: bytes, mode: 0o660, to: server) == .unusableObservation)
        #expect(await server.readers.isEmpty)
        #expect(await server.uploads.isEmpty)
        #expect(try await machine.report(bytes: bytes, to: server) == .enrolled)
    }

    private func stageUpdates(_ machine: Machine, replacement: (String, String)? = nil, mode: mode_t = 0o640) throws {
        let directory = machine.root + "/report"
        try #require(mkdir(directory, 0o750) == 0 || errno == EEXIST)
        let file = directory + "/" + UbuntuSecurityAssessment.name
        var preview = """
            {"schemaRevision":"brewmdm.native-updates/v1","localPreview":true,"state":"complete","distribution":"ubuntu",
            "release":"24.04","ecosystem":"deb","architecture":"amd64","observedAt":"2026-08-03T09:59:30Z",
            "indexDate":"2026-08-02T12:00:00Z","indexExpiresAt":"2026-08-04T12:00:00Z","reason":"local detail",
            "updates":[{"name":"jq","architecture":"amd64","installed":"1.7.1-3build1","candidate":"1.7.1-3ubuntu0.1",
            "origin":"Ubuntu","suite":"noble-security","component":"main","eligibility":"held","reason":"held by dpkg"}]}
            """
        if let replacement { preview = preview.replacingOccurrences(of: replacement.0, with: replacement.1) }
        try Data(preview.utf8).write(to: URL(fileURLWithPath: file))
        try #require(chmod(file, mode) == 0)
    }

    @Test("An enrolled host reports a bounded native assessment on the inventory session and retries the original bytes")
    func ubuntuUpdates() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        try stageUpdates(machine)
        await server.loseNextFactsAnswer()
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .enrolled)
        let reports = await server.facts
        try #require(reports.count == 2)
        #expect(reports[0] == reports[1])
        #expect(await server.readers == ["1"])
        let result = try DeviceFactsProtocolV5.decode(reports[0]).ubuntuSecurityUpdates
        #expect(result.observedAt == "2026-08-03T09:59:30Z")
        #expect(result.updates == [.init(name: "jq", architecture: "amd64", installed: "1.7.1-3build1", candidate: "1.7.1-3ubuntu0.1", eligibility: "held")])
        let json = try #require(String(data: reports[0], encoding: .utf8))
        #expect(!json.contains("reason"))
    }

    @Test("A failed collector, a writable preview or inconsistent evidence cannot report a clean host")
    func unusableUpdates() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        let examples = [
            ("ubuntu", "other"), ("24.04", "22.04"), ("amd64", "arm64"), ("noble-security", "noble-updates"),
            ("Ubuntu", "Other"), ("complete", "failed"), ("09:59:30", "10:00:01"),
        ]
        for (index, pair) in examples.enumerated() {
            try stageUpdates(machine, replacement: pair)
            #expect(try await machine.report(observation(minute: index, homebrew: "7.0.0"), to: server) == .enrolled)
            let body = try #require(await server.facts.last)
            #expect(try DeviceFactsProtocolV5.decode(body).ubuntuSecurityUpdates == .init(state: "unavailable"))
        }
        try stageUpdates(machine, mode: 0o660)
        #expect(try await machine.report(observation(minute: 9, homebrew: "7.0.0"), to: server) == .enrolled)
        let writable = try #require(await server.facts.last)
        #expect(try DeviceFactsProtocolV5.decode(writable).ubuntuSecurityUpdates == .init(state: "unavailable"))
        try stageUpdates(machine, replacement: ("09:59:30", "07:59:59"))
        #expect(try await machine.report(observation(minute: 10, homebrew: "7.0.0"), to: server) == .enrolled)
        let stale = try #require(await server.facts.last)
        #expect(try DeviceFactsProtocolV5.decode(stale).ubuntuSecurityUpdates == .init(state: "stale"))
    }

    @Test("Only explicit schema and size rejections allow the original Linux report")
    func legacyServer() async throws {
        for (code, reason, allowed) in [
            (400, "invalid-request", true), (413, "request-too-large", true), (400, "collected-at-in-future", false),
            (403, "forbidden", false), (409, "device-facts-conflict", false),
        ] {
            let (machine, server) = try await enrolledMachine()
            defer { machine.remove() }
            try stageUpdates(machine)
            await server.rejectNextFacts(code, reason)
            let outcome = try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server)
            let reports = await server.facts
            try #require(reports.count == (allowed ? 2 : 1))
            let full = try DeviceFactsProtocolV5.decode(reports[0])
            if allowed {
                #expect(outcome == .enrolled)
                guard case .linux(let old) = try DeviceFactsProtocolV3.decode(reports[1]) else { throw AgentOutcome.unusableObservation }
                #expect(full.collectedAt == old.collectedAt)
                #expect(full.operatingSystem == old.operatingSystem)
                #expect(full.hardware == old.hardware)
            } else {
                #expect(outcome == .factsNotConfirmed)
            }
        }
    }

    @Test("The agent sends what the server's own test accepts")
    func sendsTheSharedMessages() async throws {
        let (machine, server) = try await enrolledMachine(security: LinuxKernelSecurity())
        defer { machine.remove() }
        await server.loseNextFactsAnswer()
        // The control plane posts a copy of this file to its real routes. A change here needs a new copy there.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/linux-agent-reports.v1.json")
        let messages = try object(Data(contentsOf: file))
        func shared(_ names: [String]) throws -> [String] {
            try names.map { name in
                let message = try #require(messages[name])
                return try text(message)
            }
        }

        // The shared fixture describes a machine whose capacity could not be read.
        let missing = LinuxCapacity(pages: -1, pageSize: -1, root: nil)
        #expect(try await machine.report(bytes: homebrew(installed: "2.2.1", at: now), to: server, capacity: missing) == .enrolled)
        #expect(try await machine.report(bytes: homebrew(installed: "2.2.2", at: now + 4 * 3600), to: server, capacity: missing) == .enrolled)

        let candidates = try await server.candidates.map { try text(object($0)) }
        // The shared fixture still includes the legacy reader negotiation. Only its binding applies here.
        let legacy = try #require(messages["readerV9"] as? [String: Any])
        let reporting = try text(legacy.filter { ["deviceId", "keyId"].contains($0.key) })
        #expect(candidates == [reporting, reporting])
        let uploads = try await server.uploads.map { try text(object($0)) }
        #expect(try uploads == shared(["inventory", "inventoryAfterGap"]))
        // One session carried everything in a run. The lost answer to the first facts repeats the same bytes.
        let facts = await server.facts
        try #require(facts.count == 3)
        #expect(facts[0] == facts[1])
        #expect(try [text(object(facts[0]))] == shared(["deviceFacts"]))
    }

    @Test("Facts are read from the first release file there is, and unusable values are left out")
    func readsTheRelease() throws {
        let root = NSTemporaryDirectory() + "/brewmdm-release-\(UUID().uuidString)"
        try #require(mkdir(root, 0o700) == 0)
        defer { try? FileManager.default.removeItem(atPath: root) }
        func system(_ text: String?, machine: String = "aarch64") throws -> [String]? {
            var facts = LinuxDeviceFacts()
            facts.releaseFiles = [root + "/missing", root + "/release"]
            facts.kernel = LinuxDeviceFacts.Kernel(release: "6.8.0", machine: machine)
            unlink(root + "/release")
            if let text { try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/release")) }
            guard let bytes = facts.encoded(at: Date(timeIntervalSince1970: TimeInterval(now))),
                case .linux(let record) = try DeviceFactsProtocolV3.decode(bytes)
            else { return nil }
            let system = record.operatingSystem
            return [system.distributionId ?? "none", system.version ?? "none", record.hardware.architecture.rawValue]
        }
        #expect(try system("NAME=\"Fedora Linux\"\nID=fedora\nVERSION_ID=44\n") == ["fedora", "44", "arm64"])
        #expect(try system("# ID=other\nID='debian'\nVERSION_ID=\"13\"") == ["debian", "13", "arm64"])
        #expect(try system("ID=arch\n", machine: "x86_64") == ["arch", "none", "x86_64"])
        #expect(try system("ID=Not Valid\nVERSION_ID=\"$(date)\"\n") == ["none", "none", "arm64"])
        #expect(try system("ID=a\nVERSION_ID=\(String(repeating: "1", count: 65))\n") == ["a", "none", "arm64"])
        #expect(try system(nil) == ["none", "none", "arm64"])
        #expect(try system("ID=debian\n", machine: "riscv64") == nil)
        #expect(LinuxDeviceFacts().encoded(at: Date()) != nil)
    }

    @Test("An authentication or inventory refusal is terminal for that report but keeps enrolment", arguments: [false, true])
    func reportsARefusal(atUpload: Bool) async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        if atUpload { await server.refuseNextInventory() } else { await server.retire() }
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .reportRefused)
        #expect(await server.uploads.count == (atUpload ? 1 : 0))
        #expect(await server.stored.isEmpty)
        #expect(try await machine.start(EnrolmentServer()) == .enrolled)
        if atUpload {
            let next = try observation(minute: 1, homebrew: "7.0.1")
            #expect(try await machine.report(next, to: server) == .enrolled)
            #expect(await server.uploads.count == 2)
            #expect(await server.stored == [next.collectedAt: next])
        }
    }

    @Test("A report carries the kernel's active security settings, or unknown without a host view")
    func reportsKernelSecurity() async throws {
        let (machine, server) = try await enrolledMachine()
        defer { machine.remove() }
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .enrolled)
        let body = try #require(await server.facts.first)
        guard case .linux(let record) = try DeviceFactsProtocolV3.decode(body) else { throw AgentOutcome.unusableObservation }
        let security = record.security
        #expect(security.uefiSecureBoot == .unknown)
        #expect(security.rootVolumeEncryption == .unknown)
        // The Swift image has no securityfs. The native service can see the host's active modules.
        let list = try? String(contentsOfFile: "/sys/kernel/security/lsm", encoding: .utf8)
        if let list {
            let names = list.split { $0 == "," || $0 == "\n" }
            if !names.contains("selinux") { #expect(security.selinux == .notActive) }
            if !names.contains("apparmor") {
                #expect(security.appArmor == .notActive)
            } else if (try? String(contentsOfFile: "/sys/module/apparmor/parameters/enabled", encoding: .utf8)) == "Y\n" {
                #expect(security.appArmor == .enabled)
            }
            if let modes = try? String(contentsOfFile: "/sys/kernel/security/lockdown", encoding: .utf8) {
                #expect(modes.contains("[\(security.kernelLockdown.rawValue)]"))
            }
        } else {
            #expect(security.appArmor == .unknown)
            #expect(security.selinux == .unknown)
            #expect(security.kernelLockdown == .unknown)
        }
    }

    @Test("SELinux and AppArmor require their own active module and a readable setting")
    func securityEvidence() async throws {
        let input = LinuxKernelSecurity(modules: "lockdown,capability,selinux", modes: "none [integrity] confidentiality\n", enforcing: "0", enabled: "Y")
        let (machine, server) = try await enrolledMachine(security: input)
        defer { machine.remove() }
        #expect(try await machine.report(observation(minute: 0, homebrew: "7.0.0"), to: server) == .enrolled)
        let body = try #require(await server.facts.first)
        guard case .linux(let record) = try DeviceFactsProtocolV3.decode(body) else { throw AgentOutcome.unusableObservation }
        #expect(record.security.selinux == .permissive)
        #expect(record.security.appArmor == .notActive)
        #expect(record.security.kernelLockdown == .integrity)

        let active = LinuxKernelSecurity(modules: "capability,apparmor,lockdown\n", modes: "none integrity [confidentiality]", enforcing: "1", enabled: "Y\n")
        #expect(active.appArmor == .enabled)
        #expect(active.selinux == .notActive)
        #expect(active.lockdown == .confidentiality)
        let enforced = LinuxKernelSecurity(modules: "capability,selinux", enforcing: "1\n")
        #expect(enforced.selinux == .enforcing)
        #expect(enforced.lockdown == .none)
        #expect(LinuxKernelSecurity(modules: "capability,lockdown", modes: "[none] integrity confidentiality").lockdown == .none)
    }

    @Test("Unreadable or malformed evidence cannot turn into an inactive module")
    func unknownSecurity() {
        for list in [nil, "", "selinux", "capability,", "capability,,yama", "capability,apparmor\nother", "capability,capability"] {
            let state = LinuxKernelSecurity(modules: list, enforcing: "1", enabled: "Y")
            #expect(state.appArmor == .unknown)
            #expect(state.selinux == .unknown)
            #expect(state.lockdown == .unknown)
        }
        for value in [nil, "", "N", "2", "Y\nY", "0\n1", "none", "[none] [integrity] confidentiality"] {
            let state = LinuxKernelSecurity(modules: "capability,lockdown,apparmor,selinux", modes: value, enforcing: value, enabled: value)
            #expect(state.appArmor == .unknown)
            #expect(state.selinux == .unknown)
            #expect(state.lockdown == .unknown)
        }
    }

    private func enrolledMachine(security: LinuxKernelSecurity? = nil) async throws -> (Machine, ReportServer) {
        let key = P256.Signing.PrivateKey()
        var machine = try Machine(key: key.rawRepresentation)
        machine.security = security
        do {
            let device = try await machine.open(EnrolmentServer(), request: testRequest)
            return (machine, ReportServer(device: device, publicKey: key.publicKey.x963Representation))
        } catch {
            machine.remove()
            throw error
        }
    }

    /// The line that `brewmdm observe --format=v2` prints for one formula.
    func homebrew(installed version: String, at seconds: UInt64, catalogue: Bool = false, formulaNames: String = "tree\n") throws -> Data {
        let formula = #"""
            {"formulae":[{"name":"tree","tap":"homebrew/core","installed":[{"version":"\#(version)","installed_on_request":true}],
              "linked_keg":"\#(version)","keg_only":false,"pinned":false,"outdated":true,"license":"GPL-2.0-only"}],"casks":[]}
            """#
        let outdated = #"""
            {"formulae":[{"name":"tree","installed_versions":["\#(version)"],"current_version":"2.2.4","pinned":false,
              "pinned_version":null}],"casks":[]}
            """#
        let catalogueFields = #"""
            "name":"tree","desc":"List a directory","versions":{"stable":"2.2.4","bottle":true},
            "bottle":{"stable":{"files":{"arm64_linux":{},"x86_64_linux":{},"all":{}}}}
            """#
        let snapshot = try LinuxHomebrewObservation.collectSnapshot(
            at: Date(timeIntervalSince1970: TimeInterval(seconds)), receiptTap: { _, _, _ in "homebrew/core" },
            run: { probe in
                switch probe {
                case .version: Data("Homebrew 7.0.0\n".utf8)
                case .cellar: Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
                case .installed: Data(formula.utf8)
                case .catalogue: Data((catalogue ? formula.replacingOccurrences(of: #""name":"tree""#, with: catalogueFields) : formula).utf8)
                case .formulaNames: Data(formulaNames.utf8)
                case .outdated: Data(outdated.utf8)
                }
            })
        return snapshot + Data("\n".utf8)
    }

    private func object(_ body: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    /// The members in one order, because the encoder gives them in any order.
    private func text(_ value: Any) throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try #require(String(bytes: bytes, encoding: .utf8))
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
    fileprivate func report(
        bytes: Data?, mode: mode_t = 0o640, to server: ReportServer, capacity: LinuxCapacity? = nil, architecture: String = "x86_64", trustsSigner: Bool = true,
        volume: statvfs? = nil, pause: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in }
    ) async throws -> AgentOutcome {
        let directory = root + "/report"
        let reports = LinuxBindingStore(directory: root + "/prepared", isPersistent: { _ in true })
        try #require(mkdir(reports.directory, 0o700) == 0 || errno == EEXIST)
        try #require(mkdir(directory, 0o750) == 0 || errno == EEXIST)
        if let bytes {
            let file = directory + "/" + LinuxReport.name
            try bytes.write(to: URL(fileURLWithPath: file))
            try #require(chmod(file, mode) == 0)
        }
        let device = try await open(EnrolmentServer())
        let key = LinuxSignerClient(socketPath: signer.path, trusts: { _ in trustsSigner })
        var facts = LinuxDeviceFacts()
        if let capacity { facts.readCapacity = { capacity } }
        facts.releaseFiles = [root + "/os-release"]
        facts.kernel = LinuxDeviceFacts.Kernel(release: "6.8.0-31-generic", machine: architecture)
        if let security { facts.readSecurity = { security } }
        try Data("ID=ubuntu\nVERSION_ID=\"24.04\"\n".utf8).write(to: URL(fileURLWithPath: root + "/os-release"))
        do {
            var sender = LinuxReport(
                directory: directory, reports: reports, owner: geteuid(), settings: root + "/settings", state: store, key: key, transport: server, facts: facts,
                now: { Date(timeIntervalSince1970: TimeInterval(now)) }, pause: pause
            )
            if let volume {
                sender.readSpace = { _, space in
                    space = volume
                    return 0
                }
            }
            try await sender.send(for: device)
            return .enrolled
        } catch {
            return error
        }
    }
}

/// Answers one enrolled device as the server does. It keeps one observation for each collection time.
private actor ReportServer: LinuxReportTransport {
    private(set) var candidates = [Data]()
    private(set) var facts = [Data]()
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
    private var refusesNextInventory = false
    private var acknowledgedOnCancellation: Bool?
    private var inventoryUnavailable = false
    private var factsUnavailable = false
    func failFacts() { factsUnavailable = true }
    private var rejection: (Int, String)?
    func rejectNextFacts(_ code: Int, _ reason: String) { rejection = (code, reason) }
    private var factsTimeout = false
    func failInventory(_ value: Bool) { inventoryUnavailable = value }
    func timeoutNextFacts() { factsTimeout = true }
    private var losesFactsAnswer = false
    private var policy: Data?
    private(set) var policyReads = 0

    func setPolicy(_ body: Data?) { policy = body }

    func effectivePolicy(credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        guard isCurrent(credential) else { return try answer(401, [:]) }
        policyReads += 1
        // A script reader cannot satisfy the control plane's Linux issuance checks.
        guard readers.last == "1" else { return try answer(503, [:]) }
        guard let policy else { return try answer(404, [:]) }
        return DeviceHTTPResponse(statusCode: 200, retryAfter: nil, body: policy)
    }

    init(device: DeviceEnrollmentBindingV5, publicKey: Data) {
        self.device = device
        self.publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicKey)
    }

    func set(offline: Bool) { isOffline = offline }
    func retire() { isRetired = true }
    func loseNextAnswer() { losesAnswer = true }
    func refuseNextInventory() { refusesNextInventory = true }
    func cancelNextInventoryReply(acknowledged: Bool) { acknowledgedOnCancellation = acknowledged }
    func loseNextFactsAnswer() { losesFactsAnswer = true }

    func challenge(body: Data) async throws -> DeviceHTTPResponse {
        guard !isOffline else { throw AgentHTTPTransportError.transportFailed }
        candidates.append(body)
        let candidate = try object(body)
        let schema = candidate["schemaId"] as? String
        let reader = schema?.components(separatedBy: ":v").last ?? "1"
        readers.append(reader)
        guard !isRetired, candidate["deviceId"] as? String == device.deviceId, candidate["keyId"] as? String == device.keyId else {
            return try answer(401, [:])
        }
        if reader == "10" { return try answer(409, ["error": "reader-pair-required", "retryable": false]) }
        if reader != "9" && candidate.count != 2 { return try answer(400, [:]) }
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

    func deviceFacts(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        guard isCurrent(credential) else { return try answer(401, [:]) }
        facts.append(body)
        if let (code, reason) = rejection {
            rejection = nil
            return try answer(code, ["error": reason])
        }
        if factsUnavailable { return try answer(500, [:]) }
        if factsTimeout {
            factsTimeout = false
            return try answer(408, [:])
        }
        if losesFactsAnswer {
            losesFactsAnswer = false
            throw AgentHTTPTransportError.transportFailed
        }
        return try answer(200, [:])
    }

    private func isCurrent(_ credential: DeviceSessionCredential) -> Bool {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(credential.withUnsafeBytes { Data($0) }) == token
    }

    func inventory(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        guard isCurrent(credential) else { return try answer(401, [:]) }
        uploads.append(body)
        if inventoryUnavailable { return try answer(500, [:]) }
        if refusesNextInventory {
            refusesNextInventory = false
            return try answer(403, [:])
        }
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: body)
        let known = stored[snapshot.collectedAt]
        guard known == nil || known == snapshot else { return try answer(409, ["error": "conflict"]) }
        stored[snapshot.collectedAt] = snapshot
        if let acknowledged = acknowledgedOnCancellation {
            acknowledgedOnCancellation = nil
            withUnsafeCurrentTask { $0?.cancel() }
            if !acknowledged { try Task.checkCancellation() }
        }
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
