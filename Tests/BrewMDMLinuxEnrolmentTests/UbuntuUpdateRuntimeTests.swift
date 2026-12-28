#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
@testable import BrewMDMLinuxEnrolment
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc
import Synchronization
import Testing

private actor StubSessionAcquirer: DeviceSessionAcquiring {
    let credential: DeviceSessionCredential

    init() throws {
        credential = try DeviceSessionCredential(
            bytes: Data(repeating: 7, count: DeviceAuthenticationV2Limits.credentialBytes))
    }

    func acquireSession() async throws -> DeviceSessionCredential { credential }
    func invalidateSession(rejectedCredential _: DeviceSessionCredential) {}
}

private actor StubUbuntuTransport: UbuntuSecurityUpdateHTTPTransport {
    var uploadedStatuses: [UbuntuSecurityUpdateStatusV1] = []
    var uploadedResults: [UbuntuSecurityUpdateResultV1] = []
    var workFetchCount = 0
    var nextWork: Data?
    var failNextResultUpload = false

    func setNextWork(_ data: Data?) { nextWork = data }
    func setFailNextResultUpload(_ fail: Bool) { failNextResultUpload = fail }

    func send(
        _ request: UbuntuSecurityUpdateHTTPRequest,
        credential _: DeviceSessionCredential
    ) async throws -> DeviceHTTPResponse {
        switch request.endpoint {
        case .status:
            let decoded = try UbuntuSecurityUpdateProtocolV1.decodeStatus(request.body ?? Data())
            uploadedStatuses.append(decoded)
            return DeviceHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
        case .work:
            workFetchCount += 1
            if let work = nextWork {
                return DeviceHTTPResponse(statusCode: 200, retryAfter: nil, body: work)
            }
            return DeviceHTTPResponse(statusCode: 204, retryAfter: nil, body: Data())
        case .results:
            if failNextResultUpload {
                failNextResultUpload = false
                return DeviceHTTPResponse(statusCode: 500, retryAfter: nil, body: Data())
            }
            let decoded = try UbuntuSecurityUpdateProtocolV1.decodeResult(request.body ?? Data())
            uploadedResults.append(decoded)
            let ack = Data("{\"status\":\"committed\",\"runId\":\"\(decoded.runId)\"}".utf8)
            return DeviceHTTPResponse(statusCode: 200, retryAfter: nil, body: ack)
        }
    }
}

private final class StubUpdaterChannel: UbuntuUpdateChannelProtocol, Sendable {
    struct State: Sendable {
        var snapshot: UbuntuUpdaterSnapshot
        var executeReply: UbuntuUpdateExecuteReply
        var executedEnvelopes: [Data] = []
        var ackedRunIds: [String] = []
    }

    let state: Mutex<State>

    init(snapshot: UbuntuUpdaterSnapshot, executeReply: UbuntuUpdateExecuteReply) {
        state = Mutex(State(snapshot: snapshot, executeReply: executeReply))
    }

    func status() throws -> UbuntuUpdaterSnapshot { state.withLock { $0.snapshot } }

    func execute(_ envelope: Data) throws -> UbuntuUpdateExecuteReply {
        state.withLock { current in
            current.executedEnvelopes.append(envelope)
            return current.executeReply
        }
    }

    func acknowledge(runId: String) throws {
        state.withLock { current in
            current.ackedRunIds.append(runId)
            current.snapshot.undeliveredResults.removeAll { $0.runId == runId }
        }
    }
}

@Suite("Ubuntu security update daemon relay and assessment projection")
struct UbuntuUpdateRuntimeTests {
    private static let sampleDigest = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: 3, count: 32))
    private static let sampleKeyFingerprint = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(
        Data(repeating: 5, count: 32))

    private static let activeEnrolment = UbuntuUpdaterEnrolmentIdentity(
        instanceId: "11111111-1111-4111-8111-111111111111",
        deviceId: "22222222-2222-4222-8222-222222222222",
        deviceKeySha256: sampleDigest
    )

    private static func sampleResult(
        runId: String = "55555555-5555-4555-8555-555555555555",
        enrolment: UbuntuUpdaterEnrolmentIdentity = activeEnrolment
    ) -> UbuntuSecurityUpdateResultV1 {
        UbuntuSecurityUpdateResultV1(
            runId: runId,
            instanceId: enrolment.instanceId,
            deviceId: enrolment.deviceId,
            deviceKeySha256: enrolment.deviceKeySha256,
            requestDigest: sampleDigest,
            outcome: UbuntuSecurityUpdateVocabularyV1.outcomeSucceeded,
            startedAt: 1_785_751_200_000,
            finishedAt: 1_785_751_210_000,
            rebootRequiredBefore: false,
            rebootRequiredAfter: false,
            dpkgExitCode: 0,
            packages: [
                UbuntuSecurityUpdatePackageOutcomeV1(
                    name: "jq",
                    architecture: "amd64",
                    expectedInstalled: "1.7.1-3build1",
                    expectedCandidate: "1.7.1-3ubuntu0.24.04.1",
                    observedBefore: "1.7.1-3build1",
                    observedAfter: "1.7.1-3ubuntu0.24.04.1",
                    status: UbuntuSecurityUpdateVocabularyV1.packageOutcomeStatusUpgraded
                )
            ]
        )
    }

    @Test("Relay uploads status, drains undelivered results, forwards opaque work bytes, and acks")
    func fullRelayLifecycle() async throws {
        let pending = Self.sampleResult(runId: "55555555-5555-4555-8555-555555555501")
        let executed = Self.sampleResult(runId: "55555555-5555-4555-8555-555555555502")
        let snapshot = UbuntuUpdaterSnapshot(
            runnerVersion: "0.1.6",
            switchState: UbuntuSecurityUpdateVocabularyV1.switchStateEnabled,
            trustState: UbuntuSecurityUpdateVocabularyV1.trustStateReady,
            keyEpoch: 1,
            keyFingerprint: Self.sampleKeyFingerprint,
            lastRefusal: nil,
            rebootRequired: false,
            undeliveredResults: [pending]
        )
        let channel = StubUpdaterChannel(snapshot: snapshot, executeReply: .result(executed))
        let transport = StubUbuntuTransport()
        let opaqueWork = Data("opaque-signed-envelope-bytes-not-parsed-by-daemon".utf8)
        await transport.setNextWork(opaqueWork)
        let session = try StubSessionAcquirer()
        let client = UbuntuSecurityUpdateClient(sessionAcquirer: session, transport: transport, sleep: { _ in })
        let runtime = UbuntuUpdateRuntime(
            client: client,
            channel: channel,
            enrolment: Self.activeEnrolment,
            assessment: { UbuntuSecurityUpdateAssessmentV1(state: UbuntuSecurityUpdateVocabularyV1.assessmentStateStale) }
        )

        try await runtime.run()

        let statuses = await transport.uploadedStatuses
        #expect(statuses.count == 1)
        #expect(statuses[0].switchState == UbuntuSecurityUpdateVocabularyV1.switchStateEnabled)
        #expect(statuses[0].trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady)
        #expect(statuses[0].assessment.state == UbuntuSecurityUpdateVocabularyV1.assessmentStateStale)
        #expect(await transport.workFetchCount == 1)
        #expect(channel.state.withLock { $0.executedEnvelopes } == [opaqueWork])
        let uploaded = await transport.uploadedResults
        #expect(uploaded == [pending, executed])
        #expect(channel.state.withLock { $0.ackedRunIds } == [pending.runId, executed.runId])
    }

    @Test("Relay skips work polling when switch is disabled but still drains undelivered results")
    func disabledHostSkipsWorkPollButDrainsPending() async throws {
        let pending = Self.sampleResult(runId: "55555555-5555-4555-8555-555555555509")
        let snapshot = UbuntuUpdaterSnapshot(
            runnerVersion: "0.1.6",
            switchState: UbuntuSecurityUpdateVocabularyV1.switchStateDisabledStopFile,
            trustState: UbuntuSecurityUpdateVocabularyV1.trustStateReady,
            keyEpoch: 1,
            keyFingerprint: Self.sampleKeyFingerprint,
            lastRefusal: nil,
            rebootRequired: false,
            undeliveredResults: [pending]
        )
        let channel = StubUpdaterChannel(snapshot: snapshot, executeReply: .refusedWithoutResult(reason: "host-stopped"))
        let transport = StubUbuntuTransport()
        await transport.setNextWork(Data("unused".utf8))
        let session = try StubSessionAcquirer()
        let client = UbuntuSecurityUpdateClient(sessionAcquirer: session, transport: transport, sleep: { _ in })
        let runtime = UbuntuUpdateRuntime(
            client: client,
            channel: channel,
            enrolment: Self.activeEnrolment,
            assessment: {
                UbuntuSecurityUpdateAssessmentV1(state: UbuntuSecurityUpdateVocabularyV1.assessmentStateUnavailable)
            }
        )

        try await runtime.run()

        #expect(await transport.workFetchCount == 0)
        #expect(channel.state.withLock { $0.executedEnvelopes.isEmpty })
        #expect(await transport.uploadedResults == [pending])
        #expect(channel.state.withLock { $0.ackedRunIds } == [pending.runId])
    }

    @Test("Assessment projection parses solver fields and degrades invalid JSON cleanly")
    func assessmentProjection() throws {
        let root = NSTemporaryDirectory() + "/brewmdm-assessment-\(UUID().uuidString)"
        try #require(mkdir(root, 0o700) == 0)
        defer { try? FileManager.default.removeItem(atPath: root) }

        let shaJq = String(repeating: "a", count: 64)
        let shaLib = String(repeating: "b", count: 64)
        let completeJSON = """
            {
              "localPreview": true,
              "schemaRevision": "brewmdm.native-updates/v1",
              "observationId": "66666666-6666-4666-8666-666666666666",
              "observedAt": "2026-12-28T12:00:00Z",
              "distribution": "ubuntu",
              "release": "24.04",
              "architecture": "amd64",
              "ecosystem": "deb",
              "indexDate": "2026-12-28T10:00:00Z",
              "indexExpiresAt": "2026-12-30T10:00:00Z",
              "state": "complete",
              "updates": [
                {
                  "name": "jq",
                  "architecture": "amd64",
                  "installed": "1.7.1-3build1",
                  "candidate": "1.7.1-3ubuntu0.24.04.1",
                  "origin": "Ubuntu",
                  "suite": "noble-security",
                  "component": "main",
                  "sha256": "\(shaJq)",
                  "eligibility": "eligible",
                  "planStatus": "ready",
                  "requiredUpgrades": [{"name": "libjq1", "architecture": "amd64"}]
                },
                {
                  "name": "libjq1",
                  "architecture": "amd64",
                  "installed": "1.7.1-3build1",
                  "candidate": "1.7.1-3ubuntu0.24.04.1",
                  "origin": "Ubuntu",
                  "suite": "noble-security",
                  "component": "main",
                  "sha256": "\(shaLib)",
                  "eligibility": "eligible",
                  "planStatus": "ready",
                  "requiredUpgrades": []
                }
              ]
            }
            """
        let file = root + "/" + UbuntuSecurityAssessment.name
        try Data(completeJSON.utf8).write(to: URL(fileURLWithPath: file))
        try #require(chmod(file, 0o640) == 0)

        let projected = UbuntuSecurityAssessment.readForUpdater(
            in: root, owner: geteuid(), architecture: .x86_64)
        #expect(projected.state == UbuntuSecurityUpdateVocabularyV1.assessmentStateComplete)
        #expect(projected.observationId == "66666666-6666-4666-8666-666666666666")
        #expect(projected.updates?.count == 2)
        #expect(
            projected.updates?.first?.requiredUpgrades == [
                UbuntuSecurityUpdatePackageRefV1(name: "libjq1", architecture: "amd64")
            ])

        // Corrupted file degrades cleanly to unavailable instead of throwing.
        try Data("{corrupt".utf8).write(to: URL(fileURLWithPath: file))
        let degraded = UbuntuSecurityAssessment.readForUpdater(
            in: root, owner: geteuid(), architecture: .x86_64)
        #expect(degraded.state == UbuntuSecurityUpdateVocabularyV1.assessmentStateUnavailable)
    }

    @Test("Channel sender rule admits only root brewmdm-ubuntu-updater.service and rejects impostors before sending")
    func channelSenderAuthentication() throws {
        #expect(
            UbuntuUpdateChannel.isUpdater(
                UbuntuSenderFacts(
                    user: 0, process: 42, controlGroup: UbuntuUpdateChannel.updaterServiceCgroup)))
        #expect(
            !UbuntuUpdateChannel.isUpdater(
                UbuntuSenderFacts(
                    user: 1000, process: 42, controlGroup: UbuntuUpdateChannel.updaterServiceCgroup)))
        #expect(
            !UbuntuUpdateChannel.isUpdater(
                UbuntuSenderFacts(user: 0, process: 1, controlGroup: "0::/init.scope\n")))
        #expect(
            !UbuntuUpdateChannel.isUpdater(
                UbuntuSenderFacts(
                    user: 0, process: 42, controlGroup: "0::/system.slice/brewmdm-formula.service\n")))

        let root = NSTemporaryDirectory() + "/brewmdm-channel-\(UUID().uuidString)"
        try #require(mkdir(root, 0o700) == 0)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let socketPath = root + "/control.sock"
        let listener = brewmdm_listen(socketPath)
        try #require(listener >= 0)
        defer {
            close(listener)
            _ = unlink(socketPath)
        }

        let receivedRequest = Mutex(false)
        let serverDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let connection = brewmdm_accept(listener)
            if connection >= 0 {
                defer { close(connection) }
                try? UbuntuUpdateFraming.sendReady(on: connection)
                var probe = [UInt8](repeating: 0, count: 16)
                if brewmdm_receive(connection, &probe, probe.count, 500) > 0 {
                    receivedRequest.withLock { $0 = true }
                }
            }
            serverDone.signal()
        }

        let channel = UbuntuUpdateChannel(
            socketPath: socketPath,
            trustsSender: { _ in false },
            statusTimeoutMilliseconds: 5_000
        )
        #expect(throws: UbuntuUpdateChannel.ChannelError.peerRejected) {
            _ = try channel.status()
        }
        _ = serverDone.wait(timeout: .now() + 5)
        #expect(!receivedRequest.withLock { $0 })
    }

    @Test("Relay ignores undelivered results from a previous enrolment and still fetches new work")
    func relayIgnoresPreviousEnrolmentPendingResultsAndFetchesWork() async throws {
        let previousEnrolment = UbuntuUpdaterEnrolmentIdentity(
            instanceId: "99999999-9999-4999-8999-999999999999",
            deviceId: "88888888-8888-4888-8888-888888888888",
            deviceKeySha256: Self.sampleKeyFingerprint
        )
        let staleResult = Self.sampleResult(
            runId: "55555555-5555-4555-8555-555555555570",
            enrolment: previousEnrolment
        )
        let currentResult = Self.sampleResult(
            runId: "55555555-5555-4555-8555-555555555571",
            enrolment: Self.activeEnrolment
        )
        let newWorkResult = Self.sampleResult(
            runId: "55555555-5555-4555-8555-555555555572",
            enrolment: Self.activeEnrolment
        )
        let snapshot = UbuntuUpdaterSnapshot(
            runnerVersion: "0.1.6",
            switchState: UbuntuSecurityUpdateVocabularyV1.switchStateEnabled,
            trustState: UbuntuSecurityUpdateVocabularyV1.trustStateReady,
            keyEpoch: 1,
            keyFingerprint: Self.sampleKeyFingerprint,
            lastRefusal: nil,
            rebootRequired: false,
            undeliveredResults: [staleResult, currentResult]
        )
        let channel = StubUpdaterChannel(snapshot: snapshot, executeReply: .result(newWorkResult))
        let transport = StubUbuntuTransport()
        let opaqueWork = Data("opaque-envelope-for-new-enrolment".utf8)
        await transport.setNextWork(opaqueWork)
        let session = try StubSessionAcquirer()
        let client = UbuntuSecurityUpdateClient(sessionAcquirer: session, transport: transport, sleep: { _ in })
        let runtime = UbuntuUpdateRuntime(
            client: client,
            channel: channel,
            enrolment: Self.activeEnrolment,
            assessment: { UbuntuSecurityUpdateAssessmentV1(state: UbuntuSecurityUpdateVocabularyV1.assessmentStateStale) }
        )

        try await runtime.run()

        let uploaded = await transport.uploadedResults
        #expect(uploaded == [currentResult, newWorkResult])
        #expect(!uploaded.contains(where: { $0.runId == staleResult.runId }))
        #expect(await transport.workFetchCount == 1)
        #expect(channel.state.withLock { $0.executedEnvelopes } == [opaqueWork])
        #expect(channel.state.withLock { $0.ackedRunIds } == [currentResult.runId, newWorkResult.runId])
    }
}
#endif
