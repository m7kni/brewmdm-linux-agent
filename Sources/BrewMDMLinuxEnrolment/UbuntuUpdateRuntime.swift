#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import Foundation

/// Unprivileged daemon relay between the control plane's Ubuntu security update endpoints and
/// the separate root updater (`brewmdm-ubuntu-updater.service`). Never parses signed work payloads.
struct UbuntuUpdateRuntime: Sendable {
    let client: UbuntuSecurityUpdateClient
    let channel: any UbuntuUpdateChannelProtocol
    let enrolment: UbuntuUpdaterEnrolmentIdentity
    let assessment: @Sendable () -> UbuntuSecurityUpdateAssessmentV1

    func run() async throws {
        let snapshot = try channel.status()
        let currentAssessment = assessment()
        try await client.uploadStatus(Self.statusReport(from: snapshot, assessment: currentAssessment))

        for pending in snapshot.undeliveredResults where enrolment.matches(pending) {
            _ = try await client.uploadResult(pending)
            try channel.acknowledge(runId: pending.runId)
        }

        guard snapshot.switchState == UbuntuSecurityUpdateVocabularyV1.switchStateEnabled,
            snapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady
        else { return }

        guard let opaqueEnvelope = try await client.fetchWork() else { return }
        let reply = try channel.execute(opaqueEnvelope)
        switch reply {
        case .result(let result):
            if enrolment.matches(result) {
                _ = try await client.uploadResult(result)
                try channel.acknowledge(runId: result.runId)
            }
        case .refusedWithoutResult:
            if let refreshed = try? channel.status() {
                try? await client.uploadStatus(Self.statusReport(from: refreshed, assessment: currentAssessment))
            }
        }
    }

    static func statusReport(
        from snapshot: UbuntuUpdaterSnapshot,
        assessment: UbuntuSecurityUpdateAssessmentV1
    ) -> UbuntuSecurityUpdateStatusV1 {
        let isReady = snapshot.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady
        return UbuntuSecurityUpdateStatusV1(
            runnerVersion: snapshot.runnerVersion,
            switchState: snapshot.switchState,
            trustState: snapshot.trustState,
            keyEpoch: isReady ? snapshot.keyEpoch : nil,
            keyFingerprint: isReady ? snapshot.keyFingerprint : nil,
            lastRefusal: snapshot.lastRefusal,
            rebootRequired: snapshot.rebootRequired,
            assessment: assessment
        )
    }
}
#endif
