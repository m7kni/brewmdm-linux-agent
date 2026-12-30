#if os(Linux)
import BrewMDMEnrollmentCore
import BrewMDMLinuxSigner
@testable import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc
import Synchronization
import Testing

private final class TestApplier: UbuntuUpdateApplying, Sendable {
    enum Mode: Sendable {
        case succeed(rebootAfter: Bool)
        case fail(exitCode: UInt64)
        case preCommitRefusal(outcome: String, reason: String)
        case alreadyInstalled
        case crashAfterStart(observedAfterVersion: String?)
    }

    let mode: Mode
    let calls: Mutex<Int>
    let inspectCalls: Mutex<Int>

    init(mode: Mode) {
        self.mode = mode
        calls = Mutex(0)
        inspectCalls = Mutex(0)
    }

    var applyCallCount: Int { calls.withLock { $0 } }
    var inspectCallCount: Int { inspectCalls.withLock { $0 } }

    func apply(
        plan: UbuntuSecurityUpdatePayloadV1,
        onReadyToCommit: (_ rebootRequiredBefore: Bool?) throws -> Void
    ) -> UbuntuUpdateApplyOutcome {
        calls.withLock { $0 += 1 }
        switch mode {
        case .succeed(let rebootAfter):
            do {
                try onReadyToCommit(false)
            } catch {
                return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }
            let outcomes = plan.packages.map { pkg in
                UbuntuSecurityUpdatePackageOutcomeV1(
                    name: pkg.name,
                    architecture: pkg.architecture,
                    expectedInstalled: pkg.installed,
                    expectedCandidate: pkg.candidate,
                    observedBefore: pkg.installed,
                    observedAfter: pkg.candidate,
                    status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUpgraded
                )
            }
            return .finished(
                UbuntuUpdateApplyReport(
                    outcome: UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded,
                    rebootRequiredBefore: false,
                    rebootRequiredAfter: rebootAfter,
                    dpkgExitCode: 0,
                    packages: outcomes
                )
            )

        case .fail(let exitCode):
            do {
                try onReadyToCommit(false)
            } catch {
                return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }
            let outcomes = plan.packages.map { pkg in
                UbuntuSecurityUpdatePackageOutcomeV1(
                    name: pkg.name,
                    architecture: pkg.architecture,
                    expectedInstalled: pkg.installed,
                    expectedCandidate: pkg.candidate,
                    observedBefore: pkg.installed,
                    observedAfter: pkg.installed,
                    status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUnchanged
                )
            }
            return .finished(
                UbuntuUpdateApplyReport(
                    outcome: UbuntuSecurityUpdateVocabularyV1.outcomeFailed,
                    rebootRequiredBefore: false,
                    rebootRequiredAfter: false,
                    dpkgExitCode: exitCode,
                    packages: outcomes
                )
            )

        case .preCommitRefusal(let outcome, let reason):
            let outcomes = plan.packages.map { pkg in
                UbuntuSecurityUpdatePackageOutcomeV1(
                    name: pkg.name,
                    architecture: pkg.architecture,
                    expectedInstalled: pkg.installed,
                    expectedCandidate: pkg.candidate,
                    observedBefore: pkg.installed,
                    observedAfter: pkg.installed,
                    status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUnchanged
                )
            }
            return .finished(
                UbuntuUpdateApplyReport(
                    outcome: outcome,
                    refusalReason: reason,
                    rebootRequiredBefore: false,
                    rebootRequiredAfter: false,
                    dpkgExitCode: nil,
                    packages: outcomes
                )
            )

        case .alreadyInstalled:
            let outcomes = plan.packages.map { pkg in
                UbuntuSecurityUpdatePackageOutcomeV1(
                    name: pkg.name,
                    architecture: pkg.architecture,
                    expectedInstalled: pkg.installed,
                    expectedCandidate: pkg.candidate,
                    observedBefore: pkg.candidate,
                    observedAfter: pkg.candidate,
                    status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusAlreadyInstalled
                )
            }
            return .finished(
                UbuntuUpdateApplyReport(
                    outcome: UbuntuSecurityUpdateVocabularyV1.outcomeAlreadyInstalled,
                    rebootRequiredBefore: false,
                    rebootRequiredAfter: false,
                    dpkgExitCode: nil,
                    packages: outcomes
                )
            )

        case .crashAfterStart:
            do {
                try onReadyToCommit(false)
            } catch {
                return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }
            return .crashedAfterCommit(rebootRequiredBefore: false)
        }
    }

    func inspect(packages: [UbuntuSecurityUpdatePlanPackageV1]) -> UbuntuUpdateInspectOutcome {
        inspectCalls.withLock { $0 += 1 }
        let version: String?
        if case .crashAfterStart(let observedAfterVersion) = mode {
            version = observedAfterVersion
        } else {
            version = nil
        }
        var map: [String: UbuntuUpdateInspectOutcome.ObservedPackage] = [:]
        for pkg in packages {
            map["\(pkg.name):\(pkg.architecture)"] = UbuntuUpdateInspectOutcome.ObservedPackage(
                version: version, installed: version != nil)
        }
        return UbuntuUpdateInspectOutcome(rebootRequired: false, observed: map)
    }
}

private struct UpdaterFixture {
    let root: String
    let settingsDir: String
    let identityDir: String
    let enrolmentDir: String
    let stateDir: String
    let osReleasePath: String
    let serverKey = P256.Signing.PrivateKey()
    let deviceKey = P256.Signing.PrivateKey()
    let instanceId = "11111111-1111-4111-8111-111111111111"
    let deviceId = "22222222-2222-4222-8222-222222222222"
    let claimId = "33333333-3333-4333-8333-333333333333"
    let keyId = "44444444-4444-4444-8444-444444444444"
    let origin = "https://mdm.example.com"
    let epoch: UInt64 = 1
    let owner: uid_t = geteuid()

    var devicePublicKeyB64: String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(deviceKey.publicKey.x963Representation)
    }

    var serverPublicKeyB64: String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(serverKey.publicKey.x963Representation)
    }

    var deviceKeySha256: String {
        (try? UbuntuSecurityUpdateProtocolV1.deviceKeySHA256(publicKey: devicePublicKeyB64)) ?? ""
    }

    init(usePolicyRoot: Bool = true, enabled: Bool = true) throws {
        root = NSTemporaryDirectory() + "/brewmdm-ubuntu-updater-\(UUID().uuidString)"
        settingsDir = root + "/etc-brewmdm"
        identityDir = root + "/identity"
        enrolmentDir = root + "/enrolment"
        stateDir = root + "/state"
        osReleasePath = root + "/os-release"

        try #require(mkdir(root, 0o700) == 0)
        try #require(mkdir(settingsDir, 0o755) == 0)
        try #require(mkdir(identityDir, 0o700) == 0)
        try #require(mkdir(enrolmentDir, 0o700) == 0)
        try #require(mkdir(stateDir, 0o700) == 0)

        try Data("ID=ubuntu\nVERSION_ID=\"24.04\"\n".utf8).write(to: URL(fileURLWithPath: osReleasePath))
        try writeFile("{\"server\":\"\(origin)\"}", to: settingsDir + "/agent.json", mode: 0o644)
        try writeBytes(deviceKey.publicKey.x963Representation, to: identityDir + "/device-key.public.v1", mode: 0o600)
        try writeBinding()

        if usePolicyRoot {
            try writePolicyRoot()
        }
        if enabled {
            try enableHost()
        }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    func enableHost() throws {
        try writeBytes(Data(), to: settingsDir + "/enable-ubuntu-security-updates", mode: 0o644)
    }

    func disableHost() {
        _ = unlink(settingsDir + "/enable-ubuntu-security-updates")
    }

    func writeStopFile() throws {
        try writeBytes(Data(), to: settingsDir + "/disable-ubuntu-security-updates", mode: 0o644)
    }

    func writePolicyRoot(origin overrideOrigin: String? = nil, epoch overrideEpoch: UInt64? = nil) throws {
        let policyRoot = PolicyRootV1(
            instanceId: instanceId,
            origin: overrideOrigin ?? origin,
            signingKeyEpoch: overrideEpoch ?? epoch,
            publicKey: serverPublicKeyB64
        )
        let bytes = try UbuntuUpdaterFiles.canonicalEncode(policyRoot)
        try writeBytes(bytes, to: settingsDir + "/policy-root.json", mode: 0o644)
    }

    func writePolicyBootstrap() throws {
        let fingerprint = try EffectivePolicyProtocolV2.keyFingerprint(serverPublicKeyB64)
        var bootstrap = PolicyTrustBootstrapV2(
            instanceId: instanceId,
            deviceId: deviceId,
            deviceKeyFingerprint: deviceKeySha256,
            deviceAuthorityVersion: 1,
            canonicalOrigin: origin,
            policyKeyEpoch: epoch,
            policyRootPublicKey: serverPublicKeyB64,
            policyRootFingerprint: fingerprint,
            signature: try signLowS(Data(), with: serverKey)
        )
        bootstrap.signature = try signLowS(
            try EffectivePolicyProtocolV2.buildBootstrapBytes(bootstrap), with: serverKey)
        let bytes = try UbuntuUpdaterFiles.canonicalEncode(bootstrap)
        try writeBytes(bytes, to: settingsDir + "/policy-bootstrap.json", mode: 0o644)
    }

    private func writeBinding() throws {
        let bindingJSON = """
            {
              "protocolVersion": \(DeviceEnrollmentBindingV5.currentProtocolVersion),
              "origin": "\(origin)",
              "instanceId": "\(instanceId)",
              "claimId": "\(claimId)",
              "deviceId": "\(deviceId)",
              "keyId": "\(keyId)",
              "deviceKeyFingerprint": "\(deviceKeySha256)",
              "deviceAuthorityVersion": 1,
              "expectedPolicyKeyEpoch": \(epoch),
              "platform": "linux",
              "deviceIdentityCustody": "root-key-file-root-signer/v1",
              "homebrewPrefix": "/home/linuxbrew/.linuxbrew",
              "approvalSource": "\(DeviceEnrollmentApprovalSourceV5.interactive.rawValue)"
            }
            """
        let binding = try JSONDecoder().decode(DeviceEnrollmentBindingV5.self, from: Data(bindingJSON.utf8))
        let signed = try DeviceEnrollmentBindingProtocolV5.buildSignedBytes(binding)
        let sig = try signLowS(signed, with: deviceKey)
        let record = try DeviceEnrollmentBindingProtocolV5.encodeRecord(
            binding, publicKey: devicePublicKeyB64, signature: sig)
        try writeBytes(record, to: enrolmentDir + "/enrolment-binding.v5", mode: 0o600)
    }

    func trustLoader() -> UbuntuUpdaterTrustLoader {
        UbuntuUpdaterTrustLoader(
            settingsDirectory: settingsDir,
            identityDirectory: identityDir,
            enrolmentDirectory: enrolmentDir,
            osReleasePath: osReleasePath,
            rootOwner: owner,
            daemonOwner: owner
        )
    }

    func engine(applier: any UbuntuUpdateApplying, nowMs: @escaping @Sendable () -> UInt64) -> UbuntuUpdaterEngine {
        UbuntuUpdaterEngine(
            trustLoader: trustLoader(),
            store: UbuntuUpdaterStore(directory: stateDir, owner: owner),
            applier: applier,
            runnerVersion: { "0.1.6" },
            rebootRequired: { false },
            nowMilliseconds: nowMs
        )
    }

    struct EnvelopeOptions {
        var runId = "55555555-5555-4555-8555-555555555555"
        var instanceId: String?
        var signingKeyEpoch: UInt64?
        var deviceId: String?
        var deviceKeySha256: String?
        var issuedAt: UInt64 = 1_785_751_200_000
        var expiresAt: UInt64 = 1_785_837_600_000
        var signingKey: P256.Signing.PrivateKey?
        var packages: [UbuntuSecurityUpdatePlanPackageV1]?
    }

    func signedEnvelope(_ options: EnvelopeOptions = EnvelopeOptions()) throws -> Data {
        let payload = UbuntuSecurityUpdatePayloadV1(
            instanceId: options.instanceId ?? instanceId,
            signingKeyEpoch: options.signingKeyEpoch ?? epoch,
            deviceId: options.deviceId ?? deviceId,
            deviceKeySha256: options.deviceKeySha256 ?? deviceKeySha256,
            runId: options.runId,
            observationId: "66666666-6666-4666-8666-666666666666",
            indexExpiresAt: "2026-12-29T12:00:00Z",
            issuedAt: options.issuedAt,
            expiresAt: options.expiresAt,
            packages: options.packages ?? [
                UbuntuSecurityUpdatePlanPackageV1(
                    name: "jq",
                    architecture: "amd64",
                    installed: "1.7.1-3build1",
                    candidate: "1.7.1-3ubuntu0.24.04.1",
                    component: "main",
                    sha256: String(repeating: "a", count: 64),
                    selection: UbuntuSecurityUpdateVocabularyV1.selectionRequested
                )
            ]
        )
        let payloadBytes = try UbuntuSecurityUpdateProtocolV1.encodePayload(payload)
        let framed = try UbuntuSecurityUpdateProtocolV1.signedBytes(payload: payloadBytes)
        let signature = try signLowS(framed, with: options.signingKey ?? serverKey)
        return try UbuntuSecurityUpdateProtocolV1.encodeEnvelope(payload: payloadBytes, signature: signature)
    }

    func signLowS(_ data: Data, with key: P256.Signing.PrivateKey) throws -> String {
        let raw = try key.signature(for: data).rawRepresentation
        return try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(raw))
    }

    private func writeFile(_ text: String, to path: String, mode: mode_t) throws {
        try writeBytes(Data(text.utf8), to: path, mode: mode)
    }

    private func writeBytes(_ data: Data, to path: String, mode: mode_t) throws {
        try data.write(to: URL(fileURLWithPath: path))
        try #require(chmod(path, mode) == 0)
    }
}

@Suite("Ubuntu root updater verification, switch, trust and replay")
struct UbuntuUpdaterTests {
    private static let nowMs: UInt64 = 1_785_751_300_000
    private static let largePlan = (0..<256).map { index in
        UbuntuSecurityUpdatePlanPackageV1(
            name: "fixture-\(1000 + index)" + String(repeating: "a", count: 243),
            architecture: String(repeating: "a", count: 64),
            installed: String(repeating: "1", count: 512),
            candidate: String(repeating: "2", count: 512),
            component: "multiverse",
            sha256: String(repeating: "a", count: 64),
            selection: UbuntuSecurityUpdateVocabularyV1.selectionRequested
        )
    }

    private static func historyRunId(_ index: Int) -> String {
        "55555555-5555-4555-8555-\(555_555_550_000 + index)"
    }

    private static let cleanStatus = """
        NoNewPrivs:\t1
        CapInh:\t0000000000000000
        CapPrm:\t0000000000000000
        CapEff:\t0000000000000000
        CapBnd:\t0000000000000000
        CapAmb:\t0000000000000000
        """

    @Test("Peer authentication admits only unprivileged brewmdm-agent.service")
    func peerAuthentication() {
        let rule = UbuntuUpdaterPeerRule(user: 999)
        let valid = SignerPeerFacts(
            user: 999,
            controlGroup: "0::/system.slice/brewmdm-agent.service\n",
            status: Self.cleanStatus,
            startedAtTick: 10
        )
        #expect(rule.admits(valid))
        #expect(
            !UbuntuUpdaterPeerRule(user: 0).admits(
                SignerPeerFacts(user: 0, controlGroup: valid.controlGroup, status: Self.cleanStatus, startedAtTick: 10)))
        #expect(
            !rule.admits(
                SignerPeerFacts(user: 1000, controlGroup: valid.controlGroup, status: Self.cleanStatus, startedAtTick: 10)))
        #expect(
            !rule.admits(
                SignerPeerFacts(
                    user: 999, controlGroup: "0::/system.slice/brewmdm-formula.service\n",
                    status: Self.cleanStatus, startedAtTick: 10)))
        let withNewPrivs = Self.cleanStatus.replacingOccurrences(of: "NoNewPrivs:\t1", with: "NoNewPrivs:\t0")
        #expect(
            !rule.admits(
                SignerPeerFacts(user: 999, controlGroup: valid.controlGroup, status: withNewPrivs, startedAtTick: 10)))
    }

    @Test("Local switch starts off, requires empty root regular file, and stop file overrides")
    func localSwitchAndStopFile() throws {
        let fixture = try UpdaterFixture(enabled: false)
        defer { fixture.remove() }

        #expect(
            UbuntuUpdaterSwitch.evaluate(settingsDirectory: fixture.settingsDir, rootOwner: fixture.owner)
                == UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted)

        // Non-empty marker is refused.
        try Data("yes".utf8).write(to: URL(fileURLWithPath: fixture.settingsDir + "/enable-ubuntu-security-updates"))
        #expect(
            UbuntuUpdaterSwitch.evaluate(settingsDirectory: fixture.settingsDir, rootOwner: fixture.owner)
                == UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted)

        // Symlink marker is refused.
        _ = unlink(fixture.settingsDir + "/enable-ubuntu-security-updates")
        try Data().write(to: URL(fileURLWithPath: fixture.root + "/target"))
        try #require(symlink(fixture.root + "/target", fixture.settingsDir + "/enable-ubuntu-security-updates") == 0)
        #expect(
            UbuntuUpdaterSwitch.evaluate(settingsDirectory: fixture.settingsDir, rootOwner: fixture.owner)
                == UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted)

        // Valid empty regular file enables updates.
        _ = unlink(fixture.settingsDir + "/enable-ubuntu-security-updates")
        try fixture.enableHost()
        #expect(
            UbuntuUpdaterSwitch.evaluate(settingsDirectory: fixture.settingsDir, rootOwner: fixture.owner)
                == UbuntuSecurityUpdateVocabularyV1.switchStateEnabled)

        // Stop file overrides immediately.
        try fixture.writeStopFile()
        #expect(
            UbuntuUpdaterSwitch.evaluate(settingsDirectory: fixture.settingsDir, rootOwner: fixture.owner)
                == UbuntuSecurityUpdateVocabularyV1.switchStateDisabledStopFile)
    }

    @Test("Root key pinning refuses invalid policy-root without falling back to bootstrap")
    func keyPinningPrimaryAndFallback() throws {
        let fixture = try UpdaterFixture(usePolicyRoot: false, enabled: true)
        defer { fixture.remove() }

        // Neither key file present -> key-missing.
        #expect(fixture.trustLoader().load().trustState == UbuntuSecurityUpdateVocabularyV1.trustStateKeyMissing)

        // Fallback to policy-bootstrap.json ONLY on ENOENT of policy-root.json.
        try fixture.writePolicyBootstrap()
        let fromBootstrap = fixture.trustLoader().load()
        #expect(fromBootstrap.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)
        #expect(fromBootstrap.trust?.signingKeyEpoch == 1)

        // Invalid policy-root.json MUST NOT fall back to the valid policy-bootstrap.json.
        try Data("{not-valid".utf8).write(to: URL(fileURLWithPath: fixture.settingsDir + "/policy-root.json"))
        #expect(fixture.trustLoader().load().trustState == UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid)

        // Valid policy-root.json succeeds.
        try fixture.writePolicyRoot()
        let fromRoot = fixture.trustLoader().load()
        #expect(fromRoot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)

        // Wrong origin in policy-root.json fails closed without fallback.
        try fixture.writePolicyRoot(origin: "https://other.example.com")
        #expect(fixture.trustLoader().load().trustState == UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid)

        // Unsupported OS fails closed.
        try Data("ID=fedora\nVERSION_ID=\"44\"\n".utf8).write(to: URL(fileURLWithPath: fixture.osReleasePath))
        #expect(fixture.trustLoader().load().trustState == UbuntuSecurityUpdateVocabularyV1.trustStateUnsupportedHost)
    }

    @Test("Refuses when host is not switched on or stop file is present")
    func refusesDisabledAndStoppedHost() throws {
        let fixture = try UpdaterFixture(enabled: false)
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })

        let first = try fixture.signedEnvelope(.init(runId: "55555555-5555-4555-8555-555555555501"))
        guard case .result(let disabledResult) = engine.execute(first) else {
            Issue.record("Expected refused result when host is not enabled")
            return
        }
        #expect(disabledResult.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeRefused)
        #expect(disabledResult.refusalReason == UbuntuSecurityUpdateVocabularyV1.refusalReasonHostNotEnabled)
        #expect(applier.applyCallCount == 0)

        try fixture.enableHost()
        try fixture.writeStopFile()
        let second = try fixture.signedEnvelope(.init(runId: "55555555-5555-4555-8555-555555555502"))
        guard case .result(let stoppedResult) = engine.execute(second) else {
            Issue.record("Expected refused result when stop file is present")
            return
        }
        #expect(stoppedResult.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeRefused)
        #expect(stoppedResult.refusalReason == UbuntuSecurityUpdateVocabularyV1.refusalReasonHostStopped)
        #expect(applier.applyCallCount == 0)
    }

    @Test("Refuses wrong host, wrong server, altered payload before JSON parse, and expired request")
    func refusesAuthAndBindingViolations() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })

        // Altered / bad signature over NON-JSON payload proves signature is verified BEFORE JSON parse.
        let nonJsonPayload = Data("<<<not-json-at-all>>>".utf8)
        let bogusKey = P256.Signing.PrivateKey()
        let bogusSig = try fixture.signLowS(
            try UbuntuSecurityUpdateProtocolV1.signedBytes(payload: nonJsonPayload), with: bogusKey)
        let alteredEnvelope = try UbuntuSecurityUpdateProtocolV1.encodeEnvelope(
            payload: nonJsonPayload, signature: bogusSig)
        #expect(
            engine.execute(alteredEnvelope)
                == .refusedWithoutResult(
                    reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonSignatureInvalid))

        // Wrong host (deviceId mismatch).
        let wrongHost = try fixture.signedEnvelope(.init(deviceId: "99999999-9999-4999-8999-999999999999"))
        #expect(
            engine.execute(wrongHost)
                == .refusedWithoutResult(
                    reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonWrongHost))

        // Wrong server (instanceId mismatch).
        let wrongServer = try fixture.signedEnvelope(.init(instanceId: "88888888-8888-4888-8888-888888888888"))
        #expect(
            engine.execute(wrongServer)
                == .refusedWithoutResult(
                    reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonWrongServer))

        // Expired request produces refused/expired result without running APT.
        let expired = try fixture.signedEnvelope(
            .init(
                runId: "55555555-5555-4555-8555-555555555503",
                issuedAt: Self.nowMs - 10_000,
                expiresAt: Self.nowMs - 1_000
            )
        )
        guard case .result(let expiredResult) = engine.execute(expired) else {
            Issue.record("Expected refused result for expired request")
            return
        }
        #expect(expiredResult.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeRefused)
        #expect(expiredResult.refusalReason == UbuntuSecurityUpdateVocabularyV1.refusalReasonExpired)
        #expect(applier.applyCallCount == 0)
    }

    @Test("Repeated delivery of same runId runs once and reconciles even after stop file is added")
    func replayAndLostReplyRecovery() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: true))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })
        let runId = "55555555-5555-4555-8555-555555555510"
        let envelope = try fixture.signedEnvelope(.init(runId: runId))

        guard case .result(let first) = engine.execute(envelope) else {
            Issue.record("Expected succeeded result on first run")
            return
        }
        #expect(first.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded)
        #expect(first.rebootRequiredAfter == true)
        #expect(applier.applyCallCount == 1)

        // Undelivered result appears in status until acknowledged.
        let beforeAck = engine.status()
        #expect(beforeAck.undeliveredResults == [first])

        // Adding stop file afterwards must NOT block returning the exact saved result for a lost reply.
        try fixture.writeStopFile()
        guard case .result(let replayed) = engine.execute(envelope) else {
            Issue.record("Expected exact replayed result")
            return
        }
        #expect(replayed == first)
        #expect(applier.applyCallCount == 1)

        try engine.acknowledge(runId: runId)
        #expect(engine.status().undeliveredResults.isEmpty)

        let conflicting = try fixture.signedEnvelope(.init(runId: runId, issuedAt: Self.nowMs))
        #expect(
            engine.execute(conflicting)
                == .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged))
        #expect(applier.applyCallCount == 1)
    }

    @Test("Starts a signed run with retained history")
    func startsRunWithRetainedHistory() throws {
        let fixture = try UpdaterFixture()
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })
        let finished = Self.nowMs - 29 * 24 * 60 * 60 * 1000
        var legacy = UbuntuUpdaterStore.HistoryState()
        for index in 0...10 {
            let runId = Self.historyRunId(index)
            legacy.entries[runId] = UbuntuUpdaterStore.HistoryEntry(
                runId: runId,
                instanceId: fixture.instanceId,
                deviceId: fixture.deviceId,
                deviceKeySha256: fixture.deviceKeySha256,
                requestDigest: fixture.deviceKeySha256,
                phase: .completed,
                startedAt: finished - 1000,
                finishedAt: finished,
                rebootRequiredBefore: false,
                deliveredToServer: true,
                packages: index < 10 ? Self.largePlan : Array(Self.largePlan.prefix(128))
            )
        }
        let bytes = try UbuntuUpdaterFiles.canonicalEncode(legacy)
        try #require((4_000_000..<4_194_304).contains(bytes.count))
        try engine.store.withLock { try $0.saveHistory(legacy) }

        let runId = Self.historyRunId(11)
        let envelope = try fixture.signedEnvelope(.init(runId: runId, packages: Self.largePlan))
        let reply = engine.execute(envelope)
        guard case .result(let saved) = reply else {
            Issue.record("Expected a saved result for the signed run, got \(reply)")
            return
        }
        #expect(saved.runId == runId)
        #expect(saved.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded)
        let history = try engine.store.withLock { try $0.loadHistory() }
        #expect(Set(history.entries.keys) == Set([runId]))
        #expect(engine.status().undeliveredResults == [saved])
    }

    @Test("Retains completed update history throughout the delivery window")
    func retainsCompletedRuns() throws {
        let fixture = try UpdaterFixture()
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })

        for index in 0..<100 {
            let runId = Self.historyRunId(index)
            let envelope = try fixture.signedEnvelope(.init(runId: runId, packages: Self.largePlan))
            guard case .result(let result) = engine.execute(envelope) else {
                Issue.record("Expected a completed result for run \(index)")
                return
            }
            #expect(result.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded)
            #expect(result.packages.count == 256)
            try engine.acknowledge(runId: runId)
        }

        let snapshot = engine.status()
        #expect(snapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)
        #expect(snapshot.undeliveredResults.isEmpty)
        let history = try engine.store.withLock { try $0.loadHistory() }
        #expect(Set(history.entries.keys) == Set((0..<100).map(Self.historyRunId)))
        #expect(history.entries.values.allSatisfy { $0.packages.isEmpty })
    }

    @Test("Crashed in-flight run returns outcome-unknown and never re-runs APT")
    func crashedInFlightRecovery() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let applier = TestApplier(mode: .crashAfterStart(observedAfterVersion: "1.7.1-3ubuntu0.24.04.1"))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })
        let runId = "55555555-5555-4555-8555-555555555520"
        let envelope = try fixture.signedEnvelope(.init(runId: runId))

        guard case .result(let first) = engine.execute(envelope) else {
            Issue.record("Expected outcome-unknown after crash")
            return
        }
        #expect(first.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeOutcomeUnknown)
        #expect(first.startedAt != nil)
        #expect(first.dpkgExitCode == nil)
        #expect(first.packages.first?.status == UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUpgraded)
        #expect(applier.applyCallCount == 1)
        #expect(applier.inspectCallCount == 1)

        // Re-delivering the same runId returns the exact saved outcome-unknown without re-running APT.
        guard case .result(let second) = engine.execute(envelope) else {
            Issue.record("Expected saved outcome-unknown on replay")
            return
        }
        #expect(second == first)
        #expect(applier.applyCallCount == 1)
    }

    @Test("Pre-existing in-flight state from a killed updater process auto-recovers to outcome-unknown")
    func killedProcessInFlightAutoRecovery() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let store = UbuntuUpdaterStore(directory: fixture.stateDir, owner: fixture.owner)
        let runId = "55555555-5555-4555-8555-555555555521"
        let envelope = try fixture.signedEnvelope(.init(runId: runId))
        let trust = try #require(fixture.trustLoader().load().trust)
        let auth = try UbuntuSecurityUpdateProtocolV1.authenticate(
            envelope, trust: trust, nowMilliseconds: Self.nowMs)

        try store.withLock { locked in
            try locked.recordStart(
                payload: auth.payload,
                requestDigest: auth.requestDigest,
                startedAt: Self.nowMs - 5_000,
                rebootRequiredBefore: false
            )
        }

        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })
        let snapshot = engine.status()
        try #require(snapshot.undeliveredResults.count == 1)
        #expect(snapshot.undeliveredResults[0].runId == runId)
        #expect(snapshot.undeliveredResults[0].outcome == UbuntuSecurityUpdateVocabularyV1.outcomeOutcomeUnknown)
        #expect(snapshot.undeliveredResults[0].packages.first?.expectedCandidate == "1.7.1-3ubuntu0.24.04.1")
        #expect(applier.applyCallCount == 0)
    }

    @Test("Chunked SOCK_SEQPACKET IPC round-trip authenticates sender via SCM_CREDENTIALS")
    func socketIPCRoundTrip() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let engine = fixture.engine(applier: applier, nowMs: { Self.nowMs })
        let socketPath = fixture.root + "/control.sock"
        let listener = brewmdm_listen(socketPath)
        try #require(listener >= 0)
        defer {
            close(listener)
            _ = unlink(socketPath)
        }

        let serverDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let connection = brewmdm_accept(listener)
            if connection >= 0 {
                defer { close(connection) }
                LinuxUbuntuUpdater.serveConnection(connection, engine: engine, admits: { _ in true })
            }
            serverDone.signal()
        }

        let selfPID = getpid()
        let selfUID = geteuid()
        let verifySelf: (UbuntuSenderFacts) -> Bool = { facts in
            facts.process == selfPID && facts.user == selfUID && !facts.controlGroup.isEmpty
        }

        do {
            let clientFD = brewmdm_connect_with_sender_credentials(socketPath)
            try #require(clientFD >= 0)
            defer { close(clientFD) }

            try UbuntuUpdateFraming.receiveReady(on: clientFD, verify: .sender(verifySelf))

            let statusReq = try UbuntuUpdaterFiles.canonicalEncode(UbuntuUpdateIPCRequest.status)
            try UbuntuUpdateFraming.sendMessage(
                statusReq, on: clientFD, limit: UbuntuUpdateFraming.maxRequestBytes, verify: .sender(verifySelf))
            let statusRaw = try UbuntuUpdateFraming.receiveMessage(
                on: clientFD, limit: UbuntuUpdateFraming.maxResponseBytes, verify: .sender(verifySelf))
            let statusReply = try JSONDecoder().decode(UbuntuUpdateIPCResponse.self, from: statusRaw)
            guard case .status(let snapshot) = statusReply else {
                Issue.record("Expected status response")
                return
            }
            #expect(snapshot.switchState == UbuntuSecurityUpdateVocabularyV1.switchStateEnabled)
            #expect(snapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)

            let envelope = try fixture.signedEnvelope(.init(runId: "55555555-5555-4555-8555-555555555530"))
            let execReq = try UbuntuUpdaterFiles.canonicalEncode(UbuntuUpdateIPCRequest.execute(envelope))
            try UbuntuUpdateFraming.sendMessage(
                execReq, on: clientFD, limit: UbuntuUpdateFraming.maxRequestBytes, verify: .sender(verifySelf))
            let execRaw = try UbuntuUpdateFraming.receiveMessage(
                on: clientFD, limit: UbuntuUpdateFraming.maxResponseBytes, verify: .sender(verifySelf))
            let execReply = try JSONDecoder().decode(UbuntuUpdateIPCResponse.self, from: execRaw)
            guard case .executed(.result(let result)) = execReply else {
                Issue.record("Expected executed result response")
                return
            }
            #expect(result.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded)
        }
        _ = serverDone.wait(timeout: .now() + 5)
    }

    @Test("Socket-activated inherited listener authenticates the serving process, not the listener creator")
    func inheritedListenerAuthenticatesServingProcess() throws {
        let fixture = try UpdaterFixture(enabled: true)
        defer { fixture.remove() }
        let socketPath = fixture.root + "/activated.sock"
        let helper = """
            import os, socket, subprocess, sys
            path = sys.argv[1]
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            listener.bind(path)
            listener.listen(4)
            child_code = (
                "import socket, sys\\n"
                "s = socket.socket(fileno=int(sys.argv[1]))\\n"
                "conn, _ = s.accept()\\n"
                "conn.send(bytes([1, 0x52]))\\n"
                "conn.recv(16)\\n"
                "conn.close()\\n"
                "s.close()\\n"
            )
            child = subprocess.Popen(
                [sys.executable, "-I", "-c", child_code, str(listener.fileno())],
                pass_fds=(listener.fileno(),),
            )
            print(f"{os.getpid()} {child.pid}", flush=True)
            child.wait(timeout=10)
            listener.close()
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", helper, socketPath]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        var lineBytes = Data()
        let readerFD = pipe.fileHandleForReading.fileDescriptor
        var byte: UInt8 = 0
        while Glibc.read(readerFD, &byte, 1) == 1 {
            if byte == 0x0A { break }
            lineBytes.append(byte)
        }
        let pids = (String(data: lineBytes, encoding: .utf8) ?? "").split(separator: " ").compactMap { Int32($0) }
        try #require(pids.count == 2)
        let listenerCreatorPID = pids[0]
        let servingChildPID = pids[1]
        #expect(listenerCreatorPID != servingChildPID)

        let clientFD = brewmdm_connect_with_sender_credentials(socketPath)
        try #require(clientFD >= 0)
        defer { close(clientFD) }

        // SO_PEERCRED on the client socket reports the listener creator (simulating systemd PID 1).
        var peerUID: UInt32 = 0
        var peerPID: Int32 = 0
        var peerPidfd: Int32 = -1
        try #require(brewmdm_peer(clientFD, &peerUID, &peerPID, &peerPidfd) == 0)
        close(peerPidfd)
        #expect(peerPID == listenerCreatorPID)

        // SCM_CREDENTIALS + SCM_PIDFD on the ready packet reports the actual serving child process.
        let observedFacts = Mutex<UbuntuSenderFacts?>(nil)
        try UbuntuUpdateFraming.receiveReady(
            on: clientFD,
            timeoutMilliseconds: 5_000,
            verify: .sender { facts in
                observedFacts.withLock { $0 = facts }
                return facts.process == servingChildPID && facts.user == geteuid()
            }
        )
        let verified = try #require(observedFacts.withLock { $0 })
        #expect(verified.process == servingChildPID)
        #expect(verified.process != listenerCreatorPID)
        #expect(!verified.controlGroup.isEmpty)
    }

    @Test("Host inspector renders offline switch, stop file, key, and socket state")
    func hostInspectorOutput() throws {
        let fixture = try UpdaterFixture(enabled: false)
        defer { fixture.remove() }
        let inspector = UbuntuUpdaterHostInspector(
            trustLoader: fixture.trustLoader(),
            socketPath: fixture.root + "/missing.sock",
            rebootRequiredPath: fixture.root + "/no-reboot"
        )
        let disabledText = inspector.render(socketState: "listening")
        #expect(disabledText.contains("Local switch: disabled (not granted)"))
        #expect(disabledText.contains("Server signing key: ready (epoch 1"))
        #expect(disabledText.contains("Updater socket: absent (systemd: listening)"))
        #expect(disabledText.contains("Reboot required: no"))

        try fixture.enableHost()
        #expect(inspector.render().contains("Local switch: enabled"))
        try fixture.writeStopFile()
        #expect(inspector.render().contains("Local switch: disabled by stop file"))
    }

    @Test("Re-enrolling with a new device identity retires results from the previous enrolment")
    func reEnrolmentExcludesPreviousEnrolmentResults() throws {
        let previous = try UpdaterFixture(enabled: true)
        defer { previous.remove() }
        let applier = TestApplier(mode: .succeed(rebootAfter: false))
        let previousEngine = previous.engine(applier: applier, nowMs: { Self.nowMs })
        let envelope = try previous.signedEnvelope(.init(runId: "55555555-5555-4555-8555-555555555560"))

        guard case .result(let saved) = previousEngine.execute(envelope) else {
            Issue.record("Expected succeeded result under previous enrolment")
            return
        }
        #expect(previousEngine.status().undeliveredResults == [saved])

        // Simulate "Start again": new device identity and enrolment sharing the surviving updater state dir.
        let reEnrolled = try UpdaterFixture(enabled: true)
        defer { reEnrolled.remove() }
        #expect(previous.deviceKeySha256 != reEnrolled.deviceKeySha256)
        let newEngine = UbuntuUpdaterEngine(
            trustLoader: reEnrolled.trustLoader(),
            store: UbuntuUpdaterStore(directory: previous.stateDir, owner: previous.owner),
            applier: applier,
            runnerVersion: { "0.1.6" },
            rebootRequired: { false },
            nowMilliseconds: { Self.nowMs }
        )
        let snapshot = newEngine.status()
        #expect(snapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)
        #expect(snapshot.undeliveredResults.isEmpty)
        let retained = try newEngine.store.withLock { try $0.loadHistory() }
        #expect(retained.entries[saved.runId] == nil)
        let runPath = previous.stateDir + "/runs/\(saved.runId)"
        #expect(!FileManager.default.fileExists(atPath: runPath + ".json"))
        #expect(!FileManager.default.fileExists(atPath: runPath + ".started"))
    }
}
#endif
