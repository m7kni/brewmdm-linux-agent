import BrewMDMBuild
import BrewMDMInventoryCore
import BrewMDMProtocol
import Foundation

/// Projects the fixed local Homebrew captures into the existing inventory upload format.
/// The server obtains the platform and prefix from enrolment, not from this body.
package enum LinuxInventorySnapshot {
    package static func encode(
        installedJSON: Data,
        outdatedJSON: Data,
        versionOutput: Data,
        collectedAt: String,
        agentVersion: String
    ) throws -> Data {
        let installed = try HomebrewInventorySourceV2.decodeAndProject(installedJSON)
        let outdated = try HomebrewInventorySourceV2.decodeOutdatedAndProject(
            outdatedJSON, installed: installed
        )
        let content = HomebrewInventoryContentV2(
            hashRevision: HomebrewInventoryProtocolV2.contentHashRevision,
            installed: installed,
            outdated: outdated,
            catalogueMetadata: []
        )
        let snapshot = HomebrewInventorySnapshotV2(
            collectedAt: "2026-01-01T00:01:00.000Z",
            agentVersion: agentVersion,
            endpointUpdateVariant: BrewMDMAgentBuild.variant.endpointUpdateVariant,
            sourceVersions: try HomebrewInventorySourceV2.parseVersions(versionOutput),
            content: content,
            contentHash: try HomebrewInventoryConformance.contentHash(for: content)
        )
        let bytes = try JSONEncoder().encode(snapshot)
        _ = try HomebrewInventoryConformance.decodeSnapshotV2(from: bytes)
        return bytes
    }
}

/// Retains one observation across an interrupted send within the current process.
/// This adapter does not enrol a device, acquire a session or open a connection.
package actor LinuxInventoryReporter {
    package enum Delivery: Equatable, Sendable {
        case committed
        case replayed
        case refused
    }

    package enum SubmissionError: Error, Equatable {
        case observationPending
        case uploadInProgress
    }

    /// The caller supplies the upload using the established session for this enrolled device.
    /// It must bind any refreshed session to the same control plane and device, validate the
    /// receipt for this observation, and throw for any unconfirmed outcome. Return `refused`
    /// only for a definitive refusal, not a lost reply or a recoverable session failure.
    package typealias Send = @Sendable (_ enrolledDeviceID: UUID, _ body: Data) async throws -> Delivery

    private enum State {
        case idle
        case pending(Data)
        case sending
    }

    private let enrolledDeviceID: UUID
    private let send: Send
    private var state: State = .idle

    package init(enrolledDeviceID: UUID, send: @escaping Send) {
        self.enrolledDeviceID = enrolledDeviceID
        self.send = send
    }

    /// Accepts only conformant v2 wire bytes. A fresh snapshot cannot replace a pending one.
    package func submit(_ body: Data) async throws -> Delivery {
        switch state {
        case .idle: break
        case .pending: throw SubmissionError.observationPending
        case .sending: throw SubmissionError.uploadInProgress
        }
        _ = try HomebrewInventoryConformance.decodeSnapshotV2(from: body)
        state = .sending
        return try await deliver(body)
    }

    /// Called after connectivity returns. No new snapshot or enrolment is needed for a replay.
    package func retryPending() async throws -> Delivery? {
        switch state {
        case .idle: return nil
        case .sending: throw SubmissionError.uploadInProgress
        case .pending(let body):
            state = .sending
            return try await deliver(body)
        }
    }

    private func deliver(_ body: Data) async throws -> Delivery {
        do {
            try Task.checkCancellation()
            let result = try await send(enrolledDeviceID, body)
            state = .idle
            return result
        } catch {
            state = .pending(body)
            throw error
        }
    }
}
