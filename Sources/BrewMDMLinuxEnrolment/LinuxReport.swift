#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

/// Sends the observation that the report service left for the daemon.
///
/// The daemon runs no Homebrew itself. It opens a session with the device key, and repeats the same bytes
/// until an answer comes or the shared client gives up. The server keeps one observation for each
/// collection time, so a repeat adds nothing. The next observation replaces one that was never sent.
struct LinuxReport {
    /// The service manager names this unit to the daemon only when its observation started the daemon.
    static let service = "brewmdm-report.service"
    static let directory = "/run/brewmdm-report"
    static let name = "snapshot.json"

    var directory = Self.directory
    var owner: uid_t = 0
    let key: any DeviceIdentitySigningKey
    let transport: any DeviceHTTPTransport
    var pause: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    /// Returns only when the server has the observation.
    func send(for device: DeviceEnrollmentBindingV5) async throws(AgentOutcome) {
        let snapshot = try readSnapshot()
        let session = DeviceSessionClient(
            instanceId: device.instanceId, deviceId: device.deviceId, keyId: device.keyId,
            proofBuilder: DeviceIdentityProofBuilder(signingKey: key), transport: transport,
            idempotencyKey: { UUID().uuidString.lowercased() })
        let client = HomebrewInventoryReportClient(
            collect: { snapshot }, sessionAcquirer: session, transport: transport, sleep: pause)
        do {
            _ = try await client.report()
        } catch {
            throw Self.outcome(of: error)
        }
    }

    private func readSnapshot() throws(AgentOutcome) -> HomebrewInventorySnapshotV2 {
        let descriptor = AgentFiles.openDirectory(directory)
        guard descriptor >= 0 else { throw .unusableObservation }
        defer { close(descriptor) }
        do {
            // Only the service manager writes this file, on behalf of the report service.
            let bytes = try AgentFiles.read(
                Self.name, in: descriptor, owner: owner, forbidden: 0o7027,
                limit: HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes)
            guard let bytes else { throw AgentOutcome.unusableObservation }
            return try HomebrewInventoryConformance.decodeSnapshotV2(from: bytes)
        } catch {
            throw .unusableObservation
        }
    }

    private static func outcome(of error: any Error) -> AgentOutcome {
        switch error as? HomebrewInventoryReportError {
        case .unavailable, .cancelled: .reportNotSent
        case .invalidReport, .requestTooLarge: .unusableObservation
        case .terminal, nil: .reportRefused
        }
    }
}
#endif
