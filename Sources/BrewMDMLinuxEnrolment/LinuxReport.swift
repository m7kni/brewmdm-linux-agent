#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

/// What the daemon sends as an enrolled device: the shared clients' messages and its facts.
package protocol LinuxReportTransport: DeviceHTTPTransport {
    func deviceFacts(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse
}

/// Sends the observation that the report service left for the daemon, then the facts of the machine.
///
/// The daemon runs no Homebrew itself. It opens a session with the device key, and repeats the same bytes
/// until an answer comes or the shared client gives up. The server keeps one observation for each
/// collection time and one copy of the same facts, so a repeat adds nothing. The next observation replaces
/// one that was never sent.
struct LinuxReport {
    /// Makes the observation. When it succeeds, the service manager starts the daemon.
    static let service = "brewmdm-report.service"
    static let directory = "/run/brewmdm-report"
    static let name = "snapshot.json"

    var directory = Self.directory
    var owner: uid_t = 0
    let key: any DeviceIdentitySigningKey
    let transport: any LinuxReportTransport
    var facts = LinuxDeviceFacts()
    var now: @Sendable () -> Date = { Date() }
    var pause: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    private static let factsAttempts = 3

    /// Returns only when the server has the observation and the facts.
    func send(for device: DeviceEnrollmentBindingV5) async throws(AgentOutcome) {
        let snapshot = try Self.readSnapshot(directory: directory, owner: owner)
        let session = KeptSession(
            client: DeviceSessionClient(
                instanceId: device.instanceId, deviceId: device.deviceId, keyId: device.keyId,
                proofBuilder: DeviceIdentityProofBuilder(signingKey: key), transport: transport,
                idempotencyKey: { UUID().uuidString.lowercased() }))
        let client = HomebrewInventoryReportClient(
            collect: { snapshot }, sessionAcquirer: session, transport: transport, sleep: pause)
        do {
            _ = try await client.report()
        } catch {
            throw Self.outcome(of: error)
        }
        // A machine that the record cannot describe still reports its packages.
        guard let body = facts.encoded(at: now()) else { return }
        try await sendFacts(body, session: session)
    }

    private func sendFacts(_ body: Data, session: KeptSession) async throws(AgentOutcome) {
        var outcome = AgentOutcome.reportNotSent
        for attempt in 1...Self.factsAttempts {
            var retryAfter: String?
            do {
                let credential = try await session.acquireSession()
                let response = try await transport.deviceFacts(body: body, credential: credential)
                switch response.statusCode {
                case 200: return
                case 401:
                    await session.invalidateSession(rejectedCredential: credential)
                    outcome = .reportRefused
                    continue
                case 429, 502, 503, 504: retryAfter = response.retryAfter
                default: throw AgentOutcome.reportRefused
                }
            } catch AgentHTTPTransportError.transportFailed {
                // The server may have the facts. It keeps the same bytes once.
            } catch DeviceSessionAcquisitionError.retryable(let wait) {
                retryAfter = wait.map { String($0.delaySeconds) }
            } catch {
                throw .reportRefused
            }
            outcome = .reportNotSent
            guard attempt < Self.factsAttempts else { break }
            do {
                try await pause(ReportingRetryPolicy().delay(forRetryOrdinal: attempt, retryAfter: retryAfter))
            } catch {
                break
            }
        }
        throw outcome
    }

    static func readSnapshot(directory: String, owner: uid_t) throws(AgentOutcome) -> HomebrewInventorySnapshotV2 {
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

/// One session for everything that a run sends, until the server refuses it.
private actor KeptSession: DeviceSessionAcquiring {
    private let client: DeviceSessionClient
    private var credential: DeviceSessionCredential?

    init(client: DeviceSessionClient) { self.client = client }

    func acquireSession() async throws -> DeviceSessionCredential {
        if let credential { return credential }
        let issued = try await client.acquireSession()
        credential = issued
        return issued
    }

    func invalidateSession(rejectedCredential _: DeviceSessionCredential) { credential = nil }
}
#endif
