#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc

/// Peer authentication rule for `brewmdm-ubuntu-updater.service`: admits only the unprivileged
/// `brewmdm-agent.service` running as the `brewmdm` user with `NoNewPrivs == 1`.
package struct UbuntuUpdaterPeerRule: Equatable, Sendable {
    package static let daemonService = "brewmdm-agent.service"

    package let user: uid_t
    package let service: String

    package init(user: uid_t, service: String = Self.daemonService) {
        self.user = user
        self.service = service
    }

    package func admits(_ facts: SignerPeerFacts) -> Bool {
        user != 0
            && facts.user == user
            && facts.controlGroup == "0::/system.slice/\(service)\n"
            && SignerHost.hasNoPrivileges(status: facts.status)
    }
}

/// Core state machine for the root Ubuntu security updater.
package struct UbuntuUpdaterEngine: Sendable {
    package var trustLoader: UbuntuUpdaterTrustLoader
    package var store: UbuntuUpdaterStore
    package var applier: any UbuntuUpdateApplying
    package var runnerVersion: @Sendable () -> String
    package var rebootRequired: @Sendable () -> Bool?
    package var nowMilliseconds: @Sendable () -> UInt64

    package init(
        trustLoader: UbuntuUpdaterTrustLoader = UbuntuUpdaterTrustLoader(),
        store: UbuntuUpdaterStore = UbuntuUpdaterStore(),
        applier: any UbuntuUpdateApplying = PythonUbuntuUpdateApplier(),
        runnerVersion: @escaping @Sendable () -> String = { UbuntuUpdaterFiles.readRunnerVersion() },
        rebootRequired: @escaping @Sendable () -> Bool? = { UbuntuUpdaterFiles.readRebootRequired() },
        nowMilliseconds: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000.0)) }
    ) {
        self.trustLoader = trustLoader
        self.store = store
        self.applier = applier
        self.runnerVersion = runnerVersion
        self.rebootRequired = rebootRequired
        self.nowMilliseconds = nowMilliseconds
    }

    package func status() -> UbuntuUpdaterSnapshot {
        let switchState = UbuntuUpdaterSwitch.evaluate(
            settingsDirectory: trustLoader.settingsDirectory,
            rootOwner: trustLoader.rootOwner
        )
        let trustSnapshot = trustLoader.load()
        let reboot = rebootRequired()
        let version = runnerVersion()

        do {
            return try store.withLock { locked in
                var history = try locked.loadHistory()
                // Any entry still marked in-flight when we hold the exclusive lock belongs to a
                // crashed or killed prior invocation: finalize it to outcome-unknown without retry.
                let crashedEntries = history.entries.values.filter { $0.phase == .inFlight }
                for crashed in crashedEntries {
                    let recovered = buildOutcomeUnknown(
                        UnknownContext(
                            runId: crashed.runId,
                            instanceId: crashed.instanceId,
                            deviceId: crashed.deviceId,
                            deviceKeySha256: crashed.deviceKeySha256,
                            requestDigest: crashed.requestDigest,
                            packages: crashed.packages,
                            startedAt: crashed.startedAt ?? nowMilliseconds(),
                            rebootRequiredBefore: crashed.rebootRequiredBefore
                        )
                    )
                    try locked.recordResult(recovered, packages: crashed.packages, recordAsLastRefusal: false)
                }
                if !crashedEntries.isEmpty {
                    history = try locked.loadHistory()
                }
                let undelivered = try locked.undeliveredResults(history: history, matching: trustSnapshot.identity)
                return UbuntuUpdaterSnapshot(
                    runnerVersion: version,
                    switchState: switchState,
                    trustState: trustSnapshot.trustState,
                    keyEpoch: trustSnapshot.trust?.signingKeyEpoch,
                    keyFingerprint: trustSnapshot.keyFingerprint,
                    lastRefusal: history.lastRefusal,
                    rebootRequired: reboot,
                    undeliveredResults: undelivered
                )
            }
        } catch {
            return UbuntuUpdaterSnapshot(
                runnerVersion: version,
                switchState: switchState,
                trustState: UbuntuSecurityUpdateVocabularyV1.trustStateStateDamaged,
                keyEpoch: nil,
                keyFingerprint: nil,
                lastRefusal: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged,
                rebootRequired: reboot,
                undeliveredResults: []
            )
        }
    }

    package func acknowledge(runId: String) throws {
        try store.withLock { locked in
            try locked.acknowledge(runId: runId, nowMilliseconds: nowMilliseconds())
        }
    }

    package func execute(_ envelope: Data) -> UbuntuUpdateExecuteReply {
        do {
            return try store.withLock { locked in
                let history = try locked.loadHistory()
                return executeLocked(envelope, history: history, locked: locked)
            }
        } catch {
            return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }
    }

    private func executeLocked(
        _ envelope: Data,
        history: UbuntuUpdaterStore.HistoryState,
        locked: UbuntuUpdaterStore.LockedStore
    ) -> UbuntuUpdateExecuteReply {
        let trustSnapshot = trustLoader.load()
        guard trustSnapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady,
            let trust = trustSnapshot.trust
        else {
            let reason = refusalReason(forTrustState: trustSnapshot.trustState)
            try? locked.recordLastRefusal(reason)
            return .refusedWithoutResult(reason: reason)
        }

        let currentMs = nowMilliseconds()
        let authenticated: AuthenticatedUbuntuSecurityUpdateV1
        do {
            // Cryptographic signature verification happens BEFORE JSON parsing of payload.
            authenticated = try UbuntuSecurityUpdateProtocolV1.authenticate(
                envelope, trust: trust, nowMilliseconds: currentMs)
        } catch let refusal as UbuntuSecurityUpdateRefusalV1 {
            return handleAuthenticationRefusal(refusal.code, envelope: envelope, history: history, locked: locked)
        } catch {
            try? locked.recordLastRefusal(UbuntuSecurityUpdateVocabularyV1.refusalReasonMalformed)
            return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonMalformed)
        }

        let payload = authenticated.payload
        let digest = authenticated.requestDigest

        // 1. Replay lookup FIRST so lost replies reconcile even if the stop file was added later.
        do {
            switch try locked.lookup(runId: payload.runId, expectedDigest: digest, history: history) {
            case .completed(let saved):
                return .result(saved)
            case .inFlight(let entry):
                let unknown = buildOutcomeUnknown(
                    UnknownContext(
                        runId: payload.runId,
                        instanceId: payload.instanceId,
                        deviceId: payload.deviceId,
                        deviceKeySha256: payload.deviceKeySha256,
                        requestDigest: digest,
                        packages: payload.packages,
                        startedAt: entry?.startedAt ?? currentMs,
                        rebootRequiredBefore: entry?.rebootRequiredBefore
                    )
                )
                try locked.recordResult(unknown, packages: payload.packages, recordAsLastRefusal: false)
                return .result(unknown)
            case .absent:
                break
            }
        } catch {
            return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }

        // 2. Host switch and stop file checks for any new run.
        let switchState = UbuntuUpdaterSwitch.evaluate(
            settingsDirectory: trustLoader.settingsDirectory,
            rootOwner: trustLoader.rootOwner
        )
        if switchState == UbuntuSecurityUpdateVocabularyV1.switchStateDisabledStopFile {
            return persistPreCommitRefusal(
                payload: payload, requestDigest: digest,
                reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonHostStopped, locked: locked)
        }
        if switchState != UbuntuSecurityUpdateVocabularyV1.switchStateEnabled {
            return persistPreCommitRefusal(
                payload: payload, requestDigest: digest,
                reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonHostNotEnabled, locked: locked)
        }

        // 3. Apply under locks with durable start persistence right before dpkg commit.
        var recordedStartMs: UInt64?
        var recordedRebootBefore: Bool?
        let applyOutcome = applier.apply(plan: payload) { rebootBefore in
            let startMs = nowMilliseconds()
            try locked.recordStart(
                payload: payload,
                requestDigest: digest,
                startedAt: startMs,
                rebootRequiredBefore: rebootBefore
            )
            recordedStartMs = startMs
            recordedRebootBefore = rebootBefore
        }

        return finalizeApplyOutcome(
            applyOutcome,
            context: ExecutionContext(
                payload: payload,
                requestDigest: digest,
                startedAt: recordedStartMs,
                recordedRebootBefore: recordedRebootBefore
            ),
            locked: locked
        )
    }

    private func handleAuthenticationRefusal(
        _ code: String,
        envelope: Data,
        history: UbuntuUpdaterStore.HistoryState,
        locked: UbuntuUpdaterStore.LockedStore
    ) -> UbuntuUpdateExecuteReply {
        // For expired / issued-in-future, signature + server + host already verified cleanly.
        if code == UbuntuSecurityUpdateVocabularyV1.refusalReasonExpired
            || code == UbuntuSecurityUpdateVocabularyV1.refusalReasonIssuedInFuture,
            let verified = extractVerifiedPayload(from: envelope)
        {
            do {
                switch try locked.lookup(
                    runId: verified.payload.runId, expectedDigest: verified.digest, history: history)
                {
                case .completed(let saved):
                    return .result(saved)
                case .inFlight(let entry):
                    let unknown = buildOutcomeUnknown(
                        UnknownContext(
                            runId: verified.payload.runId,
                            instanceId: verified.payload.instanceId,
                            deviceId: verified.payload.deviceId,
                            deviceKeySha256: verified.payload.deviceKeySha256,
                            requestDigest: verified.digest,
                            packages: verified.payload.packages,
                            startedAt: entry?.startedAt ?? nowMilliseconds(),
                            rebootRequiredBefore: entry?.rebootRequiredBefore
                        )
                    )
                    try locked.recordResult(unknown, packages: verified.payload.packages, recordAsLastRefusal: false)
                    return .result(unknown)
                case .absent:
                    return persistPreCommitRefusal(
                        payload: verified.payload, requestDigest: verified.digest, reason: code, locked: locked)
                }
            } catch {
                return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }
        }
        try? locked.recordLastRefusal(code)
        return .refusedWithoutResult(reason: code)
    }

    private func extractVerifiedPayload(from envelope: Data) -> (payload: UbuntuSecurityUpdatePayloadV1, digest: String)? {
        guard let outer = try? JSONDecoder().decode(UbuntuSecurityUpdateEnvelopeV1.self, from: envelope),
            let rawPayload = try? DeviceAuthenticationProtocolV1.decodeCanonicalBase64URL(
                outer.payload, expectedByteCount: outer.payload.utf8.count * 3 / 4),
            let decoded = try? UbuntuSecurityUpdateProtocolV1.decodePayload(rawPayload)
        else { return nil }
        let digest = DeviceAuthenticationProtocolV1.encodeCanonicalBase64URL(Data(SHA256.hash(data: rawPayload)))
        return (decoded, digest)
    }

    private struct ExecutionContext {
        let payload: UbuntuSecurityUpdatePayloadV1
        let requestDigest: String
        let startedAt: UInt64?
        let recordedRebootBefore: Bool?
    }

    private struct UnknownContext {
        let runId: String
        let instanceId: String
        let deviceId: String
        let deviceKeySha256: String
        let requestDigest: String
        let packages: [UbuntuSecurityUpdatePlanPackageV1]
        let startedAt: UInt64
        let rebootRequiredBefore: Bool?
    }

    private func finalizeApplyOutcome(
        _ outcome: UbuntuUpdateApplyOutcome,
        context: ExecutionContext,
        locked: UbuntuUpdaterStore.LockedStore
    ) -> UbuntuUpdateExecuteReply {
        let payload = context.payload
        let requestDigest = context.requestDigest
        let startedAt = context.startedAt
        let recordedRebootBefore = context.recordedRebootBefore
        let finished = nowMilliseconds()
        switch outcome {
        case .finished(let report):
            let didStart =
                report.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded
                || report.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeFailed
                || report.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeOutcomeUnknown
            let effectiveStart = didStart ? (startedAt ?? finished) : nil
            let effectiveFinish = effectiveStart.map { max(finished, $0) } ?? finished
            let result = UbuntuSecurityUpdateResultV1(
                runId: payload.runId,
                instanceId: payload.instanceId,
                deviceId: payload.deviceId,
                deviceKeySha256: payload.deviceKeySha256,
                requestDigest: requestDigest,
                outcome: report.outcome,
                refusalReason: report.refusalReason,
                startedAt: effectiveStart,
                finishedAt: effectiveFinish,
                rebootRequiredBefore: report.rebootRequiredBefore,
                rebootRequiredAfter: report.rebootRequiredAfter,
                dpkgExitCode: didStart ? report.dpkgExitCode : nil,
                packages: report.packages
            )
            do {
                let recordRefusal =
                    report.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeRefused
                    || report.outcome == UbuntuSecurityUpdateVocabularyV1.outcomeUnavailable
                try locked.recordResult(result, packages: payload.packages, recordAsLastRefusal: recordRefusal)
                return .result(result)
            } catch {
                return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }

        case .abortedBeforeCommit(let reason):
            if reason == UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged {
                return .refusedWithoutResult(reason: reason)
            }
            return persistPreCommitRefusal(payload: payload, requestDigest: requestDigest, reason: reason, locked: locked)

        case .crashedAfterCommit(let rebootBefore):
            let effectiveStart = startedAt ?? finished
            let unknown = buildOutcomeUnknown(
                UnknownContext(
                    runId: payload.runId,
                    instanceId: payload.instanceId,
                    deviceId: payload.deviceId,
                    deviceKeySha256: payload.deviceKeySha256,
                    requestDigest: requestDigest,
                    packages: payload.packages,
                    startedAt: effectiveStart,
                    rebootRequiredBefore: recordedRebootBefore ?? rebootBefore
                )
            )
            do {
                try locked.recordResult(unknown, packages: payload.packages, recordAsLastRefusal: false)
                return .result(unknown)
            } catch {
                return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
            }
        }
    }

    private func persistPreCommitRefusal(
        payload: UbuntuSecurityUpdatePayloadV1,
        requestDigest: String,
        reason: String,
        locked: UbuntuUpdaterStore.LockedStore
    ) -> UbuntuUpdateExecuteReply {
        let reboot = rebootRequired()
        let packages = payload.packages.map { pkg in
            UbuntuSecurityUpdatePackageOutcomeV1(
                name: pkg.name,
                architecture: pkg.architecture,
                expectedInstalled: pkg.installed,
                expectedCandidate: pkg.candidate,
                observedBefore: nil,
                observedAfter: nil,
                status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUnchanged
            )
        }
        let result = UbuntuSecurityUpdateResultV1(
            runId: payload.runId,
            instanceId: payload.instanceId,
            deviceId: payload.deviceId,
            deviceKeySha256: payload.deviceKeySha256,
            requestDigest: requestDigest,
            outcome: UbuntuSecurityUpdateVocabularyV1.outcomeRefused,
            refusalReason: reason,
            startedAt: nil,
            finishedAt: nowMilliseconds(),
            rebootRequiredBefore: reboot,
            rebootRequiredAfter: reboot,
            dpkgExitCode: nil,
            packages: packages
        )
        do {
            try locked.recordResult(result, packages: payload.packages, recordAsLastRefusal: true)
            return .result(result)
        } catch {
            return .refusedWithoutResult(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }
    }

    private func buildOutcomeUnknown(_ context: UnknownContext) -> UbuntuSecurityUpdateResultV1 {
        let inspected = applier.inspect(packages: context.packages)
        let outcomes = context.packages.map { pkg -> UbuntuSecurityUpdatePackageOutcomeV1 in
            let key = "\(pkg.name):\(pkg.architecture)"
            let observed = inspected.observed[key]
            let status: String
            if let observed, observed.installed, observed.version == pkg.candidate {
                status = UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUpgraded
            } else if let observed, observed.installed, observed.version == pkg.installed {
                status = UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUnchanged
            } else {
                status = UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUnknown
            }
            return UbuntuSecurityUpdatePackageOutcomeV1(
                name: pkg.name,
                architecture: pkg.architecture,
                expectedInstalled: pkg.installed,
                expectedCandidate: pkg.candidate,
                observedBefore: nil,
                observedAfter: observed?.version,
                status: status
            )
        }
        return UbuntuSecurityUpdateResultV1(
            runId: context.runId,
            instanceId: context.instanceId,
            deviceId: context.deviceId,
            deviceKeySha256: context.deviceKeySha256,
            requestDigest: context.requestDigest,
            outcome: UbuntuSecurityUpdateVocabularyV1.outcomeOutcomeUnknown,
            refusalReason: nil,
            startedAt: context.startedAt,
            finishedAt: max(nowMilliseconds(), context.startedAt),
            rebootRequiredBefore: context.rebootRequiredBefore,
            rebootRequiredAfter: inspected.rebootRequired,
            dpkgExitCode: nil,
            packages: outcomes
        )
    }

    private func refusalReason(forTrustState trustState: String) -> String {
        switch trustState {
        case UbuntuSecurityUpdateVocabularyV1.trustStateUnsupportedHost:
            UbuntuSecurityUpdateVocabularyV1.refusalReasonUnsupportedHost
        case UbuntuSecurityUpdateVocabularyV1.trustStateStateDamaged:
            UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged
        default:
            UbuntuSecurityUpdateVocabularyV1.refusalReasonTrustUnavailable
        }
    }
}

/// Socket-activated root service entry point.
package enum LinuxUbuntuUpdater {
    package enum Failure: String, Error, Equatable {
        case usage = "it takes no arguments"
        case notRoot = "it must run as root"
        case account = "the brewmdm account is missing or ambiguous"
        case hostView = "it cannot see the host's processes and control groups"
        case socketActivation = "the control socket was not passed by systemd"
        case accept = "the control socket could not accept a connection"
    }

    private static let idleTimeoutMilliseconds: Int32 = 15_000
    private static let requestTimeoutMilliseconds: Int32 = 30_000

    package static func run(arguments: [String]) throws {
        guard arguments.isEmpty else { throw Failure.usage }
        guard geteuid() == 0 else { throw Failure.notRoot }
        umask(0o022)
        guard SignerHost.hasHostView() else { throw Failure.hostView }
        guard let accounts = SignerFiles.text("/etc/passwd"),
            let daemon = SignerHost.account("brewmdm", in: accounts)
        else { throw Failure.account }

        let listener = try activatedSocket()
        defer { close(listener) }

        let rule = UbuntuUpdaterPeerRule(user: daemon.user)
        let engine = UbuntuUpdaterEngine(trustLoader: UbuntuUpdaterTrustLoader(daemonOwner: daemon.user))
        try serveLoop(on: listener, engine: engine, idleTimeoutMilliseconds: idleTimeoutMilliseconds) { connection in
            guard let facts = SignerPeerFacts(connection: connection) else { return false }
            return rule.admits(facts)
        }
    }

    package static func serveLoop(
        on listener: Int32,
        engine: UbuntuUpdaterEngine,
        idleTimeoutMilliseconds: Int32,
        admits: (Int32) -> Bool
    ) throws {
        while true {
            var entry = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let ready = poll(&entry, 1, idleTimeoutMilliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                throw Failure.accept
            }
            if ready == 0 { return }
            let connection = brewmdm_accept(listener)
            guard connection >= 0 else {
                if errno == EINTR || errno == ECONNABORTED { continue }
                throw Failure.accept
            }
            defer { close(connection) }
            serveConnection(connection, engine: engine, admits: admits)
        }
    }

    package static func serveConnection(
        _ connection: Int32,
        engine: UbuntuUpdaterEngine,
        admits: (Int32) -> Bool
    ) {
        withoutActuallyEscaping(admits) { checkConnection in
            let verifyPeer = { checkConnection(connection) }
            guard verifyPeer() else { return }
            // Announce readiness first so the client authenticates this serving process via
            // SCM_CREDENTIALS + SCM_PIDFD before sending any request on a socket-activated listener.
            guard (try? UbuntuUpdateFraming.sendReady(on: connection, verify: .peer(verifyPeer))) != nil else {
                return
            }
            while true {
                guard
                    let rawRequest = try? UbuntuUpdateFraming.receiveMessage(
                        on: connection,
                        limit: UbuntuUpdateFraming.maxRequestBytes,
                        timeoutMilliseconds: requestTimeoutMilliseconds,
                        verify: .peer(verifyPeer)
                    ),
                    let request = try? JSONDecoder().decode(UbuntuUpdateIPCRequest.self, from: rawRequest)
                else { return }

                let response: UbuntuUpdateIPCResponse
                switch request {
                case .status:
                    response = .status(engine.status())
                case .execute(let envelope):
                    response = .executed(engine.execute(envelope))
                case .ack(let runId):
                    do {
                        try engine.acknowledge(runId: runId)
                        response = .acked
                    } catch {
                        response = .error(UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
                    }
                }

                guard let encoded = try? UbuntuUpdaterFiles.canonicalEncode(response),
                    (try? UbuntuUpdateFraming.sendMessage(
                        encoded, on: connection, limit: UbuntuUpdateFraming.maxResponseBytes, verify: .peer(verifyPeer))) != nil
                else { return }
            }
        }
    }

    private static func activatedSocket() throws -> Int32 {
        guard let pidText = ProcessInfo.processInfo.environment["LISTEN_PID"],
            let fdsText = ProcessInfo.processInfo.environment["LISTEN_FDS"],
            Int32(pidText) == getpid(),
            Int(fdsText) == 1
        else { throw Failure.socketActivation }
        let descriptor: Int32 = 3
        let flags = fcntl(descriptor, F_GETFD)
        guard flags >= 0, fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            throw Failure.socketActivation
        }
        var socketType: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &socketType, &length) == 0,
            socketType == Int32(SOCK_SEQPACKET.rawValue)
        else { throw Failure.socketActivation }
        return descriptor
    }
}
#endif
