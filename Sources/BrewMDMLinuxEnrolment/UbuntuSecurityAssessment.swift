#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

/// The collector writes its local preview through a file opened by systemd.
/// Only the fields needed for a read-only assessment or updater status cross the network.
struct UbuntuSecurityAssessment: Decodable {
    private struct RequiredRef: Decodable {
        let name: String
        let architecture: String
    }

    private struct Package: Decodable {
        let name, architecture, installed, candidate, origin, suite, eligibility: String
        let component: String?
        let sha256: String?
        let planStatus: String?
        let requiredUpgrades: [RequiredRef]?
        let blockReason: String?
    }

    private let schemaRevision, distribution, release, architecture, ecosystem, state, observedAt: String
    private let observationId: String?
    private let localPreview: Bool
    private let indexDate, indexExpiresAt: String?
    private let updates: [Package]?

    static let name = "ubuntu-updates.json"
    private static let previewLimit = 4 * 1024 * 1024
    private static let unavailable = UbuntuSecurityUpdatesV5(state: "unavailable")
    private static let updaterUnavailable = UbuntuSecurityUpdateAssessmentV1(
        state: UbuntuSecurityUpdateVocabularyV1.assessmentStateUnavailable)

    static func read(in directory: String, owner: uid_t, architecture: DeviceArchitectureV1) -> UbuntuSecurityUpdatesV5? {
        let folder = AgentFiles.openDirectory(directory)
        guard folder >= 0 else { return unavailable }
        defer { close(folder) }
        do {
            // Older packages and systems without a collector still report v3.
            guard let data = try AgentFiles.read(name, in: folder, owner: owner, forbidden: 0o7027, limit: previewLimit) else { return nil }
            let preview = try JSONDecoder().decode(Self.self, from: data)
            return preview.project(architecture: architecture)
        } catch {
            return unavailable
        }
    }

    static func readForUpdater(
        in directory: String, owner: uid_t, architecture: DeviceArchitectureV1
    ) -> UbuntuSecurityUpdateAssessmentV1 {
        let folder = AgentFiles.openDirectory(directory)
        guard folder >= 0 else { return updaterUnavailable }
        defer { close(folder) }
        do {
            guard let data = try AgentFiles.read(name, in: folder, owner: owner, forbidden: 0o7027, limit: previewLimit) else {
                return updaterUnavailable
            }
            let preview = try JSONDecoder().decode(Self.self, from: data)
            return preview.projectForUpdater(architecture: architecture)
        } catch {
            return updaterUnavailable
        }
    }

    private func project(architecture host: DeviceArchitectureV1) -> UbuntuSecurityUpdatesV5 {
        guard localPreview, schemaRevision == "brewmdm.native-updates/v1", distribution == "ubuntu", release == "24.04",
            ecosystem == "deb", architecture == (host == .arm64 ? "arm64" : "amd64")
        else { return Self.unavailable }
        if state == "stale" { return .init(state: "stale") }
        let formatter = ISO8601DateFormatter()
        guard state == "complete", let indexDate, let indexExpiresAt, let updates,
            let signed = formatter.date(from: indexDate), formatter.string(from: signed) == indexDate,
            let observed = formatter.date(from: observedAt), signed <= observed,
            let expires = formatter.date(from: indexExpiresAt), expires.timeIntervalSince(signed) <= TimeInterval(DeviceFactsLimitsV5.maximumIndexLifetimeSeconds),
            UInt64(updates.count) <= DeviceFactsLimitsV5.maximumUpdates,
            updates.allSatisfy({ $0.origin == "Ubuntu" && $0.suite == "noble-security" })
        else { return Self.unavailable }
        let rows = updates.map {
            UbuntuPackageUpdateV5(name: $0.name, architecture: $0.architecture, installed: $0.installed, candidate: $0.candidate, eligibility: $0.eligibility)
        }
        return .init(state: "complete", observedAt: observedAt, indexExpiresAt: indexExpiresAt, updates: rows)
    }

    private func projectForUpdater(architecture host: DeviceArchitectureV1) -> UbuntuSecurityUpdateAssessmentV1 {
        guard localPreview, schemaRevision == "brewmdm.native-updates/v1", distribution == "ubuntu", release == "24.04",
            ecosystem == "deb", architecture == (host == .arm64 ? "arm64" : "amd64")
        else { return Self.updaterUnavailable }
        if state == "stale" {
            return UbuntuSecurityUpdateAssessmentV1(state: UbuntuSecurityUpdateVocabularyV1.assessmentStateStale)
        }
        guard state == "complete",
            let observationId,
            let indexDate,
            let indexExpiresAt,
            let updates,
            UInt64(updates.count) <= UbuntuSecurityUpdateLimitsV1.maximumUpdatesInStatus
        else { return Self.updaterUnavailable }

        var candidates: [UbuntuSecurityUpdateCandidateV1] = []
        candidates.reserveCapacity(updates.count)
        for row in updates {
            guard row.origin == UbuntuSecurityUpdateVocabularyV1.origin,
                row.suite == UbuntuSecurityUpdateVocabularyV1.suite,
                let component = row.component,
                let sha256 = row.sha256,
                let planStatus = row.planStatus,
                let required = row.requiredUpgrades
            else { return Self.updaterUnavailable }
            let refs = required.map {
                UbuntuSecurityUpdatePackageRefV1(name: $0.name, architecture: $0.architecture)
            }
            candidates.append(
                UbuntuSecurityUpdateCandidateV1(
                    name: row.name,
                    architecture: row.architecture,
                    installed: row.installed,
                    candidate: row.candidate,
                    component: component,
                    sha256: sha256,
                    eligibility: row.eligibility,
                    planStatus: planStatus,
                    requiredUpgrades: refs,
                    blockReason: row.blockReason
                )
            )
        }

        let candidateAssessment = UbuntuSecurityUpdateAssessmentV1(
            state: UbuntuSecurityUpdateVocabularyV1.assessmentStateComplete,
            observationId: observationId,
            observedAt: observedAt,
            indexDate: indexDate,
            indexExpiresAt: indexExpiresAt,
            updates: candidates
        )
        let probe = UbuntuSecurityUpdateStatusV1(
            runnerVersion: "0.0.0",
            switchState: UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted,
            trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyMissing,
            rebootRequired: nil,
            assessment: candidateAssessment
        )
        guard (try? UbuntuSecurityUpdateProtocolV1.encodeStatus(probe)) != nil else {
            return Self.updaterUnavailable
        }
        return candidateAssessment
    }
}
#endif
