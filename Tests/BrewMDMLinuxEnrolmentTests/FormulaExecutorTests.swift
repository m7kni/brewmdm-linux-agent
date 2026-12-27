#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Foundation
import Glibc
import Testing

@Suite("One contained Linux formula")
struct FormulaExecutorTests {
    @Test("A missing or mismatched archive tool refuses the worker and explains the missing prerequisite")
    func archiveTool() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let tool = machine.root + "/bsdtar"
        let mounted = machine.root + "/tar"
        let device = try await machine.open(EnrolmentServer(), request: testRequest)
        #expect(!FormulaRuntime.supports(device, archiveProblem: FormulaArchive.problem(tool)))
        #expect(FormulaRuntime.supports(device, archiveProblem: nil))
        let mounts = """
            1 0 1:1 / / ro
            2 0 1:2 / /tmp rw
            3 0 1:3 / /home/linuxbrew/.linuxbrew rw
            """
        func ready(_ mode: String) -> Bool {
            FormulaRole.worker.acceptsMounts(mounts + "\n4 0 1:4 / \(mounted) \(mode)", extractor: tool, archive: mounted)
        }
        #expect(FormulaArchive.problem(tool) == "Formula operations are unavailable because /usr/bin/bsdtar is missing or cannot run.")
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: tool))
        #expect(FormulaArchive.problem(tool) != nil)
        try #require(chmod(tool, 0o755) == 0)
        #expect(FormulaArchive.problem(tool, wrapper: mounted)?.contains("brewmdm-tar") == true)
        #expect(FormulaArchive.problem(tool, wrapper: tool) == nil)
        #expect(!FormulaArchive.matches(tool, mounted))
        try Data("fixture".utf8).write(to: URL(fileURLWithPath: mounted))
        #expect(!FormulaArchive.matches(tool, mounted))
        #expect(!ready("ro"))
        try FileManager.default.removeItem(atPath: mounted)
        try #require(link(tool, mounted) == 0)
        #expect(FormulaArchive.matches(tool, mounted))
        #expect(!ready("rw"))
        #expect(ready("ro"))
    }

    @Test("The worker refuses the host mount table before opening its socket")
    func workerMountGate() {
        #expect(throws: FormulaRole.InvalidMounts.self) {
            try FormulaService.run(observer: false) {
                Issue.record("A worker outside the unit reached collection")
                return Data()
            }
        }
    }

    @Test("The worker accepts one canonical core formula and no options, taps, paths or casks")
    func arguments() throws {
        for invalid in ["tree", "homebrew/core/--force", "other/tap/tree", "homebrew/core/tree\n", "homebrew/core/a/b", "homebrew/core/..", "homebrew/core/TREE", "homebrew/core/tree;id"] {
            #expect(throws: (any Error).self) { try FormulaJob(operation: .install, target: .init(kind: .formula, identity: invalid)) }
        }
        #expect(throws: (any Error).self) { try FormulaJob(operation: .install, target: .init(kind: .cask, identity: "homebrew/core/tree")) }
        for operation in [HomebrewPolicyOperationV1.install, .upgrade, .uninstall] {
            let job = try FormulaJob(operation: operation, target: .init(kind: .formula, identity: "homebrew/core/tree"))
            if operation != .uninstall {
                #expect(throws: FormulaJob.Refusal.invalid) { try FormulaJob(operation: operation, target: job.target, removeAllVersions: true) }
            }
            let options = operation == .uninstall ? [] : ["--force-bottle"]
            #expect(job.arguments == [operation.rawValue, "--formula"] + options + ["--", "homebrew/core/tree"])
        }
    }

    @Test("A missing bottle, a mismatched identity, dependencies and pinned targets fail closed")
    func metadata() throws {
        let job = try FormulaJob(operation: .install, target: .init(kind: .formula, identity: "homebrew/core/tree"))
        let cloc = try FormulaJob(operation: .install, target: .init(kind: .formula, identity: "homebrew/core/cloc"))
        let linuxDependencies = Self.metadata.replacingOccurrences(of: "tree", with: "cloc")
            .replacingOccurrences(of: #""uses_from_macos":[]"#, with: #""uses_from_macos":["gdbm","perl"]"#)
        #expect(throws: FormulaJob.Refusal.invalid) { try cloc.candidate(Data(linuxDependencies.utf8), dependencies: Data()) }
        let valid = Self.metadata
        #expect(try job.candidate(Data(valid.utf8), dependencies: Data()).version == "2.2.1")
        for (key, value) in [
            ("tree", "other"), ("linux", "unknown"), ("\"pinned\":false", "\"pinned\":true"),
            ("\"dependencies\":[]", "\"dependencies\":[\"other\"]"), ("https:", "http:"), (String(repeating: "a", count: 64), "bad"),
        ] {
            let body = Data(valid.replacingOccurrences(of: key, with: value).utf8)
            #expect(throws: (any Error).self) { try job.candidate(body, dependencies: Data()) }
        }
    }

    static let bottleDigest = String(repeating: "a", count: 64)
    static let metadata = """
        {"formulae":[{"name":"tree","tap":"homebrew/core","versions":{"stable":"2.2.1","bottle":true},"revision":0,
        "pinned":false,"dependencies":[],"recommended_dependencies":[],"uses_from_macos":[],"requirements":[],"disabled":false,
        "bottle":{"stable":{"files":{"\(FormulaJob.architecture)":{"url":"https://ghcr.io/v2/homebrew/core/tree/blobs/sha256:\(bottleDigest)","sha256":"\(bottleDigest)"}}}}}],"casks":[]}
        """
}

extension FormulaExecutorTests {
    struct Crash: Error {}
    final class Harness {
        let offer: OperationOfferV1
        let policy: Data
        let marker: String
        let brew: FormulaBrew
        var clock = now
        enum Correction: CaseIterable { case waiting, collecting, repeated }
        var correction: Correction?
        var waits = 0
        var scans: [Data] = []
        var serverClock: UInt64?
        var bootNanoseconds: UInt64 = 123
        var pollDelay: UInt64 = 0
        var acknowledgementDelay: UInt64 = 0
        var startDelay: UInt64 = 0
        var suspendAt: FormulaExecutor.Step?
        var expireInWorker = false
        var enabled = true
        var disableAfterAck = false
        var polls = 0
        var startBytes: [Data] = []
        var loseStartReply = false
        var resultBytes: [Data] = []
        var outcomes: [HomebrewContainmentOutcomeV1] = []
        var stop: FormulaExecutor.Step?
        var losesReply = false
        var rejectStart = false
        var elapsedOnRewind: UInt64?
        var expireDuringResolution = false
        var refusals = 0
        var satisfied = false
        var missingAfterExit = false
        var retainedKeg = false
        var previousKegs: [String] = []
        var leaveUnlinked = false
        var missingLink = false
        let recipe: String
        let nextVersion: String
        var leaveOlderKeg = false
        var launchedArguments: [String] = []
        var headAfterStart: Data?
        var started = false

        init(root: String, offer: OperationOfferV1, policy: Data, nextVersion: String = "2.2.1") throws {
            self.nextVersion = nextVersion
            recipe = FormulaExecutorTests.metadata.replacingOccurrences(of: "2.2.1", with: nextVersion)
            self.offer = offer
            self.policy = policy
            marker = root + "/installed"
            let executable = root + "/brew"
            let script = """
                #!/bin/sh
                set -eu
                test "$(id -u)" != 0
                test "$HOMEBREW_NO_INSTALL_CLEANUP:$HOMEBREW_NO_AUTO_UPDATE:$HOMEBREW_NO_AUTOREMOVE:$HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" = 1:1:1:1
                case "$*" in
                    "info --json=v2 --formula -- homebrew/core/tree") echo '\(recipe)' ;;
                    "deps --full-name --formula --include-implicit -- homebrew/core/tree") test ! -f '\(root)/implicit' || echo gdbm ;;
                    "uses --installed --recursive -- homebrew/core/tree") exit 0 ;;
                    "upgrade --formula --force-bottle -- homebrew/core/tree") echo tree >> '\(marker)' ;;
                    "uninstall --formula --force -- homebrew/core/tree") echo tree >> '\(marker)' ;;
                    "uninstall --formula -- homebrew/core/tree") echo tree >> '\(marker)' ;;
                    "install --formula --force-bottle -- homebrew/core/tree") echo tree >> '\(marker)' ;;
                    *) exit 42 ;;
                esac
                """
            try Data(script.utf8).write(to: URL(fileURLWithPath: executable))
            try #require(chmod(executable, 0o700) == 0)
            brew = FormulaBrew(executable: executable, ownsPrefix: { true })
        }

        var launches: Int { ((try? String(contentsOfFile: marker, encoding: .utf8)) ?? "").split(separator: "\n").count }

        func observe() throws -> Data {
            if let current = previousKegs.last {
                let versions = launches == 0 || previousKegs.contains(nextVersion) ? previousKegs : previousKegs + [nextVersion]
                let linked = launches == 0 || leaveUnlinked ? current : nextVersion
                let line = try LinuxReportTests().homebrew(installed: linked, at: clock)
                var snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
                snapshot.content.installed.formulae[0].installed = versions.map { .init(version: $0, installedOnRequest: true) }
                if missingLink { snapshot.content.installed.formulae[0].linkedVersion = nil }
                if launches == 0 && !satisfied {
                    snapshot.content.outdated.formulae[0].installedVersions = versions
                } else {
                    snapshot.content.installed.formulae[0].outdated = false
                    snapshot.content.outdated.formulae = []
                }
                snapshot.contentHash = try HomebrewInventoryConformance.contentHash(for: snapshot.content)
                return try LinuxPolicyStore.encoded(snapshot) + Data("\n".utf8)
            }
            var value = try HomebrewInventoryConformance.decodeSnapshotV2(from: LinuxReportTests().homebrew(installed: "2.2.1", at: clock))
            value.content.outdated.formulae = []
            value.content.catalogueMetadata = []
            if offer.operation == .upgrade && launches == 0 && !satisfied {
                return try LinuxReportTests().homebrew(installed: "2.2.0", at: clock)
            }
            if retainedKeg && launches == 0 {
                value.content.installed.formulae[0].installed.insert(.init(version: "2.2.0", installedOnRequest: true), at: 0)
            }
            let present =
                offer.operation == .uninstall
                ? (launches == 0 && !satisfied) || leaveOlderKeg
                : satisfied || (launches > 0 && !missingAfterExit)
            if present { value.content.installed.formulae[0].outdated = false } else { value.content.installed.formulae = [] }
            value.contentHash = try HomebrewInventoryConformance.contentHash(for: value.content)
            return try LinuxPolicyStore.encoded(value) + Data("\n".utf8)
        }

        func reply(_ route: FormulaRoute, _ bytes: Data) throws -> Data {
            func receipt(_ schema: String, _ fields: [String: Any]) throws -> Data {
                var object = fields
                object["schemaId"] = schema
                object["protocolVersion"] = 1
                object["operationId"] = offer.operationId
                object["deliveryAttemptId"] = offer.deliveryAttemptId
                object["offerDigest"] = offer.offerDigest
                object["acceptedAt"] = serverClock ?? clock
                return try JSONSerialization.data(withJSONObject: object) + Data("\n".utf8)
            }
            switch route {
            case .poll:
                bootNanoseconds += pollDelay
                polls += 1
                return try LinuxPolicyStore.encoded(offer) + Data("\n".utf8)
            case .acknowledge:
                bootNanoseconds += acknowledgementDelay
                let request = try decodeOperationAcknowledgementRequestV1(bytes)
                return try receipt(OperationSchemaIDsV1.operation_acknowledgement_receipt, ["journalDigest": request.journalDigest, "state": "acknowledged"])
            case .start:
                bootNanoseconds += startDelay
                if rejectStart { throw FormulaJob.Refusal.changed }
                started = true
                let request = try decodeOperationStartRequestV1(bytes)
                startBytes.append(bytes)
                if loseStartReply {
                    loseStartReply = false
                    throw Crash()
                }
                return try receipt(
                    OperationSchemaIDsV1.operation_start_receipt, ["state": "running", "policyIdentity": JSONSerialization.jsonObject(with: JSONEncoder().encode(request.policyIdentity))])
            case .containment:
                let report = try decodeHomebrewContainmentReportV1(bytes)
                outcomes.append(report.outcome)
                return try JSONSerialization.data(withJSONObject: ["status": "committed", "receipt": ["executionId": report.executionId, "outcome": report.outcome.rawValue]])
            case .result:
                let result = try decodeOperationResultV1(bytes)
                resultBytes.append(bytes)
                if losesReply {
                    losesReply = false
                    throw Crash()
                }
                let digest = try DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(hashOperationV1(.outputManifest(result.outputManifest)))
                return try receipt(
                    OperationSchemaIDsV1.operation_result_receipt,
                    ["containmentReportDigest": result.containmentReportDigest, "outputManifestDigest": digest, "targetState": outcomes.last == .executedContained ? "succeeded" : "failed"])
            case .failure:
                refusals += 1
                let failure = try decodeOperationFailureRequestV1(bytes)
                return try receipt(
                    OperationSchemaIDsV1.operation_failure_receipt,
                    ["journalDigest": failure.journalDigest, "stage": failure.stage, "failureReason": failure.failureReason, "targetState": "failed"])
            }
        }

        func run(_ state: LinuxPolicyStore) async throws {
            var store = state
            store.formulaReader = true
            var postStartChecks = 0
            let driver = FormulaExecutor(
                store: store, now: { self.clock },
                wait: {
                    self.waits += 1
                    if self.waits == 1 && self.correction == .waiting { self.clock -= 300 }
                    self.clock += 2
                },
                policy: { self.started ? self.headAfterStart ?? self.policy : self.policy },
                observe: {
                    let bytes = try self.observe()
                    if let correction = self.correction, self.waits > 0 {
                        self.scans.append(bytes)
                        if correction == .repeated || (correction == .collecting && self.waits == 1) { self.clock -= 300 }
                        self.clock += 8
                    }
                    return bytes
                },
                resolve: { job in
                    if self.expireDuringResolution { self.bootNanoseconds += 1_000_000_000 }
                    if geteuid() == 0 && job.operation == .uninstall { return nil }
                    if geteuid() == 0 { return try job.candidate(Data(self.recipe.utf8), dependencies: Data()) }
                    return try self.brew.resolve(job)
                },
                launch: { job, candidate, deadline in
                    let decoded = try JSONDecoder().decode(FormulaDeadline.self, from: JSONEncoder().encode(deadline))
                    #expect(decoded == deadline)
                    self.launchedArguments = job.arguments
                    #expect(try store.recover()?.pending?.events.count == 4)
                    var worker = self.brew
                    worker.bootTime = { self.bootNanoseconds }
                    if self.expireInWorker { self.bootNanoseconds += 1_000_000_000 }
                    if geteuid() == 0 {
                        #expect(throws: FormulaJob.Refusal.unavailable) { try worker.execute(job, approved: candidate, deadline: deadline) }
                        guard self.bootNanoseconds < deadline.bootNanoseconds else { throw FormulaJob.Refusal.changed }
                        try Data("tree\n".utf8).write(to: URL(fileURLWithPath: self.marker))
                    } else {
                        try worker.execute(job, approved: candidate, deadline: deadline)
                    }
                }, request: reply,
                currentDate: {
                    let date = Date(timeIntervalSince1970: TimeInterval(self.clock))
                    if self.started, let elapsed = self.elapsedOnRewind {
                        postStartChecks += 1
                        // Move the clocks after sampling the final policy time, just before handoff.
                        if postStartChecks == 2 {
                            self.clock = self.offer.offeredAt - 1
                            self.bootNanoseconds += elapsed
                        }
                    }
                    return date
                }, enabled: { self.enabled }, bootTime: { self.bootNanoseconds },
                checkpoint: { step in
                    if self.elapsedOnRewind != nil && step == .launched {
                        #expect(self.clock < self.offer.offeredAt)
                        self.clock = now
                    }
                    if step == self.suspendAt { self.bootNanoseconds += 1_000_000_000 }
                    if step == .acknowledged && self.disableAfterAck { self.enabled = false }
                    if step == self.stop { throw Crash() }
                })
            try await driver.run()
        }
    }

    @Test("All verbs reconcile the observed state and avoid a satisfied mutation", arguments: [HomebrewPolicyOperationV1.install, .upgrade, .uninstall], [false, true])
    func verbs(_ operation: HomebrewPolicyOperationV1, satisfied: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(operation, formulaReader: true), policy: policy)
        harness.satisfied = satisfied
        try await harness.run(store)
        #expect(harness.launches == (satisfied ? 0 : 1))
        #expect(harness.outcomes == [.executedContained])
        #expect(try store.recover()?.pending == nil)
    }

    @Test("The linked keg and installed versions must both allow an upgrade", arguments: ["wrong link", "no link", "already installed"])
    func upgradeEvidence(_ condition: String) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(.upgrade, formulaReader: true), policy: policy)
        harness.previousKegs = condition == "already installed" ? ["2.2.1", "2.2.2"] : ["2.2.0"]
        harness.satisfied = condition == "wrong link"
        harness.missingLink = condition == "no link"
        try await harness.run(store)
        #expect(!harness.started && harness.launches == 0)
        #expect(harness.refusals == 1 && harness.outcomes.isEmpty)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("Two upgrades keep the old kegs and must link the new one", arguments: [false, true])
    func consecutiveUpgrades(_ leaveUnlinked: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        var kegs = ["2.2.0"]
        for version in ["2.2.1", "2.2.2"] {
            let root = machine.root + "/" + version
            try #require(mkdir(root, 0o700) == 0)
            let harness = try Harness(root: root, offer: host.offer(.upgrade, formulaReader: true), policy: policy, nextVersion: version)
            harness.previousKegs = kegs
            harness.leaveUnlinked = leaveUnlinked && kegs.count > 1
            try await harness.run(store)
            #expect(harness.launches == 1)
            #expect(harness.outcomes == [harness.leaveUnlinked ? .executionFailedContained : .executedContained])
            #expect(try store.recover()?.pending == nil)
            let post = try HomebrewInventoryConformance.decodeSnapshotV2(from: harness.observe())
            kegs = try #require(post.content.installed.formulae.first).installed.map(\.version)
            #expect(kegs.last == version)
        }
    }

    @Test("Required or pinned formulae never reach the removal resolver", arguments: [false, true])
    func removalGuards(_ pin: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        authority.requiresTree = !pin
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let offer = try host.offer(.uninstall, formulaReader: true)
        let line = try LinuxReportTests().homebrew(installed: "2.2.1", at: now)
        var snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
        snapshot.content.installed.formulae[0].pinned = pin
        snapshot.content.installed.formulae[0].outdated = false
        snapshot.content.outdated.formulae = []
        snapshot.contentHash = try HomebrewInventoryConformance.contentHash(for: snapshot.content)
        let terms = try store.catalogueTerms(policy, inventory: snapshot, at: Date(timeIntervalSince1970: Double(now)))
        #expect(throws: FormulaJob.Refusal.invalid) {
            try FormulaPlan(offer: offer, terms: terms, inventory: snapshot) { _ in
                Issue.record("Attempted to resolve a protected removal")
                return nil
            }
        }
    }

    @Test("The worker must resolve the same removal before execution", arguments: [false, true])
    func removalHandshake(_ retained: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let offer = try host.offer(.uninstall, formulaReader: true)
        let harness = try Harness(root: machine.root, offer: offer, policy: policy)
        harness.retainedKeg = retained
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: harness.observe())
        let terms = try store.catalogueTerms(policy, inventory: snapshot, at: Date(timeIntervalSince1970: Double(now)))
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, Int32(SOCK_SEQPACKET.rawValue), 0, &sockets) == 0)
        defer {
            for socket in sockets { close(socket) }
        }

        func transfer(_ message: FormulaMessage, from: Int, to: Int) throws -> FormulaMessage {
            let bytes = try LinuxPolicyStore.encoded(message)
            let sent = bytes.withUnsafeBytes { brewmdm_send(sockets[from], $0.baseAddress, bytes.count) }
            try #require(sent == 0)
            var buffer = [UInt8](repeating: 0, count: 32768)
            let count = brewmdm_receive(sockets[to], &buffer, buffer.count, 1000)
            try #require(count == bytes.count)
            return try JSONDecoder().decode(FormulaMessage.self, from: Data(buffer.prefix(count)))
        }

        var session = FormulaService.WorkerSession()
        var planned: FormulaJob?
        var executed: [FormulaJob] = []
        func request(_ message: FormulaMessage) throws -> FormulaMessage {
            let reply = try session.reply(
                to: transfer(message, from: 0, to: 1),
                resolve: { job in
                    planned = job
                    return nil
                }, execute: { job, _, _ in executed.append(job) })
            return try transfer(reply, from: 1, to: 0)
        }
        let plan = try FormulaPlan(offer: offer, terms: terms, inventory: snapshot) { job in
            guard case .resolved(let candidate) = try request(.resolve(job)) else { throw FormulaJob.Refusal.invalid }
            return candidate
        }
        #expect(planned == plan.job)
        #expect(plan.job.removeAllVersions == retained)
        let deadline = try FormulaDeadline(expires: 110, serverTime: 100, sentAt: 0)
        let execute = FormulaMessage.execute(plan.job, plan.candidate, deadline)
        guard case .accepted = try request(execute) else { throw FormulaJob.Refusal.unavailable }
        #expect(throws: FormulaJob.Refusal.invalid) { try request(execute) }
        #expect(executed == [plan.job])
    }

    @Test("Removing a formula includes retained versions and fails if any keg remains", arguments: [false, true])
    func retainedKegs(_ remaining: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(.uninstall, formulaReader: true), policy: policy)
        harness.retainedKeg = true
        harness.leaveOlderKeg = remaining
        try await harness.run(store)
        #expect(harness.launchedArguments == ["uninstall", "--formula", "--force", "--", "homebrew/core/tree"])
        #expect(harness.outcomes == [remaining ? .executionFailedContained : .executedContained])
        #expect(try store.recover()?.pending == nil)
    }

    @Test("A changed signed head after start or a missing keg after exit cannot succeed", arguments: [false, true])
    func finalCheck(_ changed: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        authority.revision += 1
        harness.headAfterStart = changed ? try authority.policy(version: 2) : nil
        harness.missingAfterExit = true
        try await harness.run(store)
        #expect(harness.launches == (changed ? 0 : 1))
        #expect(harness.outcomes == [changed ? .containmentUnknown : .executionFailedContained])
    }

    @Test("A backward clock step discards the first scan and reports only a fresh inventory", arguments: Harness.Correction.allCases)
    func correctedInventory(_ step: Harness.Correction) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.serverClock = now
        harness.correction = step
        if step == .repeated {
            await #expect(throws: LinuxPolicyStore.Refusal.conflict) { try await harness.run(store) }
            #expect(harness.waits == 2 && harness.scans.count == 2)
            #expect(try store.recover()?.pending?.phase == .awaitingInventory)
            #expect(harness.resultBytes.isEmpty && harness.outcomes.isEmpty)
            harness.correction = .collecting
            try await harness.run(host.open())
            #expect(harness.outcomes == [.containmentUnknown])
        } else {
            harness.stop = .resultPending
            await #expect(throws: Crash.self) { try await harness.run(store) }
            try #require(harness.waits == 2 && harness.scans.count == 2)
            let pending = try #require(try store.recover()?.pending)
            #expect(!pending.events.contains(.observed(harness.scans[0])))
            #expect(pending.events.contains(.observed(harness.scans[1])))
            harness.stop = nil
            try await harness.run(host.open())
            #expect(harness.waits == 2 && harness.outcomes == [.executedContained])
        }
        #expect(harness.polls == 1 && harness.startBytes.count == 1 && harness.launches == 1)
        #expect(harness.resultBytes.count == 1)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("Rolling back the wall clock after start cannot change the boot deadline", arguments: [false, true])
    func clockReset(expired: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2, issued: now - 60)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.elapsedOnRewind = expired ? 1_000_000_000 : 0
        try await harness.run(store)
        #expect(harness.started)
        #expect(harness.launches == (expired ? 0 : 1))
        #expect(harness.outcomes == [expired ? .containmentUnknown : .executedContained])
        #expect(try store.recover()?.pending == nil)
    }

    @Test("A fresh offer survives an independent device clock", arguments: [-300, -1, 1, 300])
    func independentClock(_ offset: Int) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2, issued: now - 600)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.clock = UInt64(Int(now) + offset)
        harness.serverClock = now
        try await harness.run(store)
        #expect(harness.started && harness.launches == 1 && harness.refusals == 0)
        #expect(harness.outcomes == [.executedContained])
        #expect(try host.open().recover()?.pending == nil)
    }

    @Test("The acknowledgement shortens the launch deadline and suspend consumes it", arguments: [FormulaExecutor.Step.acknowledged, .startAccepted, .launched])
    func suspended(_ step: FormulaExecutor.Step) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true, lease: 10), policy: policy)
        harness.clock = now + 9
        if step == .launched {
            harness.expireInWorker = true
        } else {
            harness.suspendAt = step
        }
        try await harness.run(store)
        #expect(harness.launches == 0)
        #expect(harness.started == (step != .acknowledged))
        #expect(harness.launchedArguments.isEmpty == (step != .launched))
        #expect(harness.refusals == (step == .acknowledged ? 1 : 0))
        #expect(harness.outcomes == (step == .acknowledged ? [] : [.containmentUnknown]))
        #expect(try host.open().recover()?.pending == nil)
    }

    @Test("A full long poll leaves only the unused part of the offer lease", arguments: [false, true])
    func longPoll(atExpiry: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let lease = OperationTransportLimitsV1.offerLeaseSeconds
        let hold = OperationTransportLimitsV1.longPollWaitSeconds
        try #require(lease > hold)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true, lease: lease), policy: policy)
        harness.pollDelay = hold * 1_000_000_000
        harness.startDelay = (lease - hold) * 1_000_000_000 - (atExpiry ? 0 : 1)
        try await harness.run(store)
        #expect(harness.started)
        #expect(harness.launches == (atExpiry ? 0 : 1))
        #expect(harness.outcomes == (atExpiry ? [.containmentUnknown] : [.executedContained]))
        #expect(try store.recover()?.pending == nil)
    }

    @Test("Delayed replies spend the lease even when the server accepted the start")
    func delayedReplies() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true, lease: 10), policy: policy)
        // Offer at +0, received at +4. Acknowledged at +5, received at +6. Start reply at +10.5.
        harness.pollDelay = 4_000_000_000
        harness.serverClock = now + 5
        harness.acknowledgementDelay = 2_000_000_000
        harness.startDelay = 4_500_000_000
        try await harness.run(store)
        #expect(harness.started && harness.launchedArguments.isEmpty && harness.launches == 0)
        #expect(harness.outcomes == [.containmentUnknown])
        #expect(try store.recover()?.pending == nil)
    }

    @Test("Suspend during a poll or acknowledgement expires the lease before start", arguments: [false, true])
    func suspendedInFlight(duringPoll: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true, lease: 10), policy: policy)
        if duringPoll {
            harness.pollDelay = 11_000_000_000
            await #expect(throws: FormulaJob.Refusal.changed) { try await harness.run(store) }
            #expect(harness.refusals == 0)
        } else {
            // Only the acknowledgement budget has elapsed. The original poll deadline is still live.
            harness.serverClock = now + 5
            harness.acknowledgementDelay = 6_000_000_000
            try await harness.run(store)
            #expect(harness.refusals == 1)
        }
        #expect(!harness.started && harness.launchedArguments.isEmpty && harness.launches == 0)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("The kernel clock for a launch lease includes time spent suspended")
    func suspendClock() throws {
        let elapsed = try FormulaDeadline.now { clock, value in
            #expect(clock == CLOCK_BOOTTIME)
            value.pointee = timespec(tv_sec: 12, tv_nsec: 345)
            return 0
        }
        #expect(elapsed == 12_000_000_345)
        #expect(throws: FormulaJob.Refusal.unavailable) { try FormulaDeadline.now { _, _ in -1 } }
    }

    @Test("A delayed reply cannot renew or overflow the original boot deadline")
    func deadlineBounds() throws {
        let boot = try FormulaDeadline.now()
        let original = try FormulaDeadline(expires: 101, serverTime: 100, sentAt: boot)
        let late = try FormulaDeadline(expires: 101, serverTime: 100, sentAt: boot + 500_000_000)
        #expect(original.shortened(by: late).bootNanoseconds == boot + 1_000_000_000)
        #expect(throws: FormulaJob.Refusal.invalid) { try FormulaDeadline(expires: 101, serverTime: 101, sentAt: boot) }
        #expect(throws: FormulaJob.Refusal.invalid) { try FormulaDeadline(expires: 101, serverTime: 102, sentAt: boot) }
        #expect(throws: FormulaJob.Refusal.invalid) { try FormulaDeadline(expires: UInt64.max, serverTime: 0, sentAt: boot) }
        #expect(throws: FormulaJob.Refusal.invalid) { try FormulaDeadline(expires: 101, serverTime: 100, sentAt: UInt64.max) }
    }

    @Test("A lease that expires during a Homebrew query produces a prelaunch failure on this report")
    func slowResolution() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.expireDuringResolution = true
        try await harness.run(store)
        #expect(harness.refusals == 1)
        #expect(!harness.started && harness.launches == 0)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("Removal of retained versions refuses dependencies, changed identity and new pins")
    func removalChecks() throws {
        let job = try FormulaJob(operation: .uninstall, target: .init(kind: .formula, identity: "homebrew/core/tree"), removeAllVersions: true)
        for (users, metadata) in [
            ("other", Self.metadata),
            ("", Self.metadata.replacingOccurrences(of: "tree", with: "other")),
            ("", Self.metadata.replacingOccurrences(of: #""pinned":false"#, with: #""pinned":true"#)),
        ] {
            #expect(throws: FormulaJob.Refusal.self) {
                try FormulaBrew.resolve(job) { arguments in
                    Data((arguments.first == "uses" ? users : metadata).utf8)
                }
            }
        }
    }

    @Test("A refused server start never releases the worker or polls past an unfinished refusal")
    func refusedStart() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.rejectStart = true
        try await harness.run(store)
        #expect(harness.launches == 0 && harness.polls == 1 && harness.refusals == 1)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("A local stop refuses a resumed offer or a new start after acknowledgement", arguments: [false, true])
    func refuseStopped(_ resume: Bool) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        if resume {
            harness.stop = .received
            await #expect(throws: Crash.self) { try await harness.run(store) }
            harness.stop = nil
            harness.enabled = false
        } else {
            harness.disableAfterAck = true
        }
        try await harness.run(host.open())
        #expect(!harness.started && harness.launches == 0 && harness.refusals == 1)
        #expect(harness.polls == 1)
        #expect(try store.recover()?.pending == nil)
    }

    @Test("The packaged reader is gated and the local stop still allows reconciliation")
    func stopped() async throws {
        #expect(FormulaRuntime.released)
        let machine = try Machine()
        defer { machine.remove() }
        let marker = machine.root + "/enable-formula-operations"
        func allowed() -> Bool { FormulaRuntime.enabled(in: machine.root, owner: geteuid()) }
        #expect(!allowed())
        try Data().write(to: URL(fileURLWithPath: marker))
        try #require(chmod(marker, 0o644) == 0)
        #expect(allowed())
        #expect(!FormulaRuntime.enabled(in: machine.root, owner: uid_t.max))
        try #require(chmod(marker, 0o666) == 0)
        #expect(!allowed())
        try #require(chmod(marker, 0o644) == 0)
        try Data().write(to: URL(fileURLWithPath: machine.root + "/disable-formula-operations"))
        #expect(!allowed())
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.enabled = false
        try await harness.run(store)
        #expect(harness.polls == 0)
        harness.enabled = true
        harness.stop = .startRequested
        await #expect(throws: Crash.self) { try await harness.run(store) }
        harness.enabled = false
        harness.stop = nil
        try await harness.run(host.open())
        #expect(harness.launches == 0 && harness.polls == 1)
        #expect(harness.outcomes == [.containmentUnknown])
        #expect(try host.open().recover()?.pending == nil)
    }

    @Test("A restart at every durable phase never launches twice", arguments: FormulaExecutor.Step.allCases)
    func restart(_ step: FormulaExecutor.Step) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.stop = step
        await #expect(throws: Crash.self) { try await harness.run(store) }
        harness.stop = nil
        try await harness.run(host.open())
        #expect(harness.polls == 1)
        #expect(try host.open().recover()?.pending == nil)
        switch step {
        case .received, .prepared, .acknowledged:
            #expect(harness.launches == 0 && !harness.started && harness.refusals == 1)
            #expect(harness.outcomes.isEmpty)
        case .startRequested, .startAccepted:
            #expect(harness.started && harness.launches == 0)
            #expect(harness.outcomes == [.containmentUnknown])
        case .launched, .awaitingInventory, .observed:
            #expect(harness.launches == 1 && harness.outcomes == [.containmentUnknown])
        case .resultPending:
            #expect(harness.launches == 1 && harness.outcomes == [.executedContained])
        }
    }

    @Test("A lost start reply is replayed for reconciliation only, even after a reboot")
    func lostStartReply() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.loseStartReply = true
        await #expect(throws: Crash.self) { try await harness.run(store) }
        harness.bootNanoseconds = 0
        try await harness.run(host.open())
        #expect(harness.startBytes.count == 2 && Set(harness.startBytes).count == 1)
        #expect(harness.polls == 1 && harness.launches == 0)
        #expect(harness.outcomes == [.containmentUnknown])
        #expect(try host.open().recover()?.pending == nil)
    }

    @Test("A lost result receipt retries exactly the same bytes without another install")
    func install() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        let store = try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        harness.losesReply = true
        await #expect(throws: Crash.self) { try await harness.run(store) }
        harness.clock += 100
        try await harness.run(host.open())
        #expect(harness.polls == 1 && harness.launches == 1)
        #expect(harness.resultBytes.count == 2 && Set(harness.resultBytes).count == 1)
        #expect(harness.outcomes == [.executedContained, .executedContained])
        #expect(try host.open().recover()?.pending == nil)
    }
}

extension FormulaExecutorTests {
    @Test("A peer needs both the expected account and the exact packaged service, without privileges")
    func isolation() {
        let unit = "0::/system.slice/brewmdm-formula.service\n"
        let status = "CapInh: 0\nCapPrm: 0\nCapEff: 0\nCapBnd: 0\nCapAmb: 0\nNoNewPrivs: 1\n"
        func admits(_ user: uid_t, _ group: String, _ privileges: String) -> Bool {
            FormulaRole.worker.admits(SignerPeerFacts(user: user, controlGroup: group, status: privileges, startedAtTick: 1), expected: 125)
        }
        #expect(admits(125, unit, status))
        #expect(!admits(0, unit, status))
        #expect(!admits(126, unit, status))
        #expect(!admits(125, "0::/system.slice/brewmdm-agent.service\n", status))
        #expect(!admits(125, unit, status.replacingOccurrences(of: "CapBnd: 0", with: "CapBnd: 1")))
    }

    @Test("Preflight queries Linux dependencies even when the metadata lists none", arguments: [HomebrewPolicyOperationV1.install, .upgrade])
    func dependencyQuery(_ operation: HomebrewPolicyOperationV1) throws {
        let job = try FormulaJob(operation: operation, target: .init(kind: .formula, identity: "homebrew/core/tree"))
        let dependencies = ["deps", "--full-name", "--formula", "--include-implicit", "--", job.target.identity]
        let metadata = ["info", "--json=v2", "--formula", "--", job.target.identity]
        var queries: [[String]] = []
        #expect(throws: FormulaJob.Refusal.invalid) {
            try FormulaBrew.resolve(job) { arguments in
                queries.append(arguments)
                return arguments == dependencies ? Data("gdbm\n".utf8) : Data(Self.metadata.utf8)
            }
        }
        #expect(queries == [dependencies, metadata])
    }

    @Test("Implicit dependencies prevent an install or upgrade even with empty metadata")
    func implicitDependency() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        authority.allowsTree = true
        let host = try LinuxPolicyStoreTests.Host(machine, authority)
        let policy = try authority.policy(version: 2)
        try host.accept(policy)
        let harness = try Harness(root: machine.root, offer: host.offer(formulaReader: true), policy: policy)
        try Data().write(to: URL(fileURLWithPath: machine.root + "/implicit"))
        for operation in [HomebrewPolicyOperationV1.install, .upgrade] {
            let job = try FormulaJob(operation: operation, target: .init(kind: .formula, identity: "homebrew/core/tree"))
            #expect(throws: FormulaJob.Refusal.invalid) {
                try job.candidate(Data(Self.metadata.utf8), dependencies: Data("gdbm\nperl\n".utf8))
            }
            let refusal: FormulaJob.Refusal = geteuid() == 0 ? .unavailable : .invalid
            #expect(throws: refusal) { try harness.brew.resolve(job) }
        }
        #expect(harness.launches == 0)
    }

    @Test("A process outside the packaged services cannot open the channel")
    func untrustedProcess() {
        for role in [FormulaRole.worker, .observer, .daemon] { #expect(!role.ready()) }
        #expect(throws: FormulaJob.Refusal.unavailable) { try FormulaChannel() }
    }

    @Test("No second locker while the worker holds the prefix")
    func exclusion() throws {
        let machine = try Machine()
        defer { machine.remove() }
        let file = machine.root + "/lock"
        try Data().write(to: URL(fileURLWithPath: file))
        try #require(chmod(file, 0o444) == 0)
        #expect(throws: (any Error).self) { try FormulaLock(path: file, owner: geteuid(), exclusive: true) }
        try #require(chmod(file, 0o440) == 0)
        let held = try FormulaLock(path: file, owner: geteuid(), exclusive: true)
        withExtendedLifetime(held) {
            let started = ContinuousClock.now
            #expect(throws: FormulaJob.Refusal.unavailable) {
                try FormulaLock(path: file, owner: geteuid(), exclusive: false, wait: .milliseconds(40))
            }
            #expect(ContinuousClock.now - started >= .milliseconds(40))
            #expect(throws: (any Error).self) { try FormulaLock(path: file, owner: geteuid(), exclusive: true) }
            #expect(throws: (any Error).self) { try FormulaLock(path: file, owner: geteuid(), exclusive: false) }
        }
    }
}
#endif
