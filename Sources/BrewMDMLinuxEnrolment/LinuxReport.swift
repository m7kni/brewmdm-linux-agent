#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import Foundation
import Glibc

/// What the daemon sends as an enrolled device: the shared clients' messages and its facts.
package protocol LinuxReportTransport: DeviceHTTPTransport {
    func deviceFacts(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse
    func effectivePolicy(credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse
}

package protocol FormulaTransport: LinuxReportTransport {
    func formula(_ route: FormulaRoute, body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse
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
    var reports = LinuxBindingStore(directory: "/var/lib/brewmdm-report")
    var owner: uid_t = 0
    var settings = AgentSettings.directory
    var state = LinuxBindingStore()
    let key: LinuxSignerClient
    let transport: any LinuxReportTransport
    var facts = LinuxDeviceFacts()
    var ubuntuUpdaterSocket = UbuntuUpdateFraming.socketPath
    var ubuntuUpdateChannel: (any UbuntuUpdateChannelProtocol)?
    var readSpace: (Int32, inout statvfs) -> Int32 = { fstatvfs($0, &$1) }
    var now: @Sendable () -> Date = { Date() }
    var pause: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    private static let factsAttempts = 3

    /// Returns only when the server has the observation and the facts.
    func send(for device: DeviceEnrollmentBindingV5) async throws(AgentOutcome) {
        let runtime: FormulaRuntime?
        do {
            runtime = try FormulaRuntime(report: self, device: device)
        } catch is FormulaRuntime.Unreleased {
            runtime = nil
        } catch {
            FileHandle.standardError.write(Data("Formula operations unavailable. Check the local policy, journal and services. Inventory can still report.\n".utf8))
            runtime = nil
        }
        let session = KeptSession(
            client: DeviceSessionClient(
                instanceId: device.instanceId, deviceId: device.deviceId, keyId: device.keyId,
                proofBuilder: DeviceIdentityProofBuilder(signingKey: key), transport: transport,
                reader: runtime == nil ? .inventoryReporting : .linuxFormulaOperations,
                idempotencyKey: { UUID().uuidString.lowercased() }))
        let prepared = try await prepare(device: device, session: session)
        let client = HomebrewInventoryReportClient(
            collect: { prepared.snapshot }, sessionAcquirer: session, transport: prepared, sleep: pause)
        do {
            _ = try await client.report()
        } catch {
            if await key.unavailable { throw .signerUnavailable }
            throw Self.outcome(of: error)
        }
        // A machine that the record cannot describe still reports its packages.
        let report = facts.encoded(at: now()).flatMap { v3 in
            try? LinuxDeviceFactsReport(v3: v3) { architecture in
                UbuntuSecurityAssessment.read(in: directory, owner: owner, architecture: architecture)
            }
        }
        if let report { try await sendFacts(report, session: session) }
        if let runtime {
            do { try await runtime.run(session: session) } catch {
                FileHandle.standardError.write(Data("Inventory was accepted. The formula operation could not finish. Check the journal before retrying.\n".utf8))
                throw .reportNotSent
            }
        }
        await runUbuntuUpdates(device: device, session: session)
        guard report != nil else { throw .factsUnavailable }
    }

    private func runUbuntuUpdates(device: DeviceEnrollmentBindingV5, session: KeptSession) async {
        guard let updateTransport = transport as? any UbuntuSecurityUpdateHTTPTransport else { return }
        let channel: any UbuntuUpdateChannelProtocol
        if let overrideChannel = ubuntuUpdateChannel {
            channel = overrideChannel
        } else if UbuntuUpdateChannel.isAvailable(at: ubuntuUpdaterSocket) {
            channel = UbuntuUpdateChannel(socketPath: ubuntuUpdaterSocket)
        } else {
            return
        }
        let client = UbuntuSecurityUpdateClient(
            sessionAcquirer: session, transport: updateTransport, sleep: pause)
        let assessmentDirectory = directory
        let assessmentOwner = owner
        let hostArchitecture = facts.deviceArchitecture
        let enrolment = UbuntuUpdaterEnrolmentIdentity(
            instanceId: device.instanceId,
            deviceId: device.deviceId,
            deviceKeySha256: device.deviceKeyFingerprint
        )
        let updateRuntime = UbuntuUpdateRuntime(
            client: client,
            channel: channel,
            enrolment: enrolment,
            assessment: {
                guard let hostArchitecture else {
                    return UbuntuSecurityUpdateAssessmentV1(
                        state: UbuntuSecurityUpdateVocabularyV1.assessmentStateUnavailable)
                }
                return UbuntuSecurityAssessment.readForUpdater(
                    in: assessmentDirectory, owner: assessmentOwner, architecture: hostArchitecture)
            }
        )
        do {
            try await updateRuntime.run()
        } catch {
            FileHandle.standardError.write(
                Data("Inventory was accepted. Ubuntu security update sync did not finish. Check journalctl -u brewmdm-ubuntu-updater.service.\n".utf8))
        }
    }

    private func prepare(device: DeviceEnrollmentBindingV5, session: KeptSession) async throws(AgentOutcome) -> PreparedInventory {
        let folder: Int32
        do { folder = try reports.openDirectory() } catch { throw .reportStorage }
        defer { close(folder) }
        guard flock(folder, LOCK_EX | LOCK_NB) == 0 else { throw .reportStorage }
        let observation = try Self.readSnapshot(directory: directory, owner: owner)
        let key = PreparedInventory.Key(device: device, observation: observation)
        do {
            if let saved = try PreparedInventory.read(for: key, in: folder, owner: reports.owner, transport: transport) { return saved }
        } catch is PreparedInventory.ConflictingObservation {
            throw .unusableObservation
        } catch {
            throw .reportStorage
        }
        let snapshot = try await scoped(observation, device: device, session: session)
        do {
            return try PreparedInventory.save(snapshot, for: key, in: folder, transport: transport)
        } catch {
            var space = statvfs()
            if readSpace(folder, &space) == 0, space.f_bavail == 0 || (space.f_files > 0 && space.f_favail == 0) {
                throw .storageFull
            }
            throw .reportStorage
        }
    }

    /// The console presents catalogue rows as policy terms. An installed package is not necessarily
    /// in scope. Without independently verified terms, report only installed and outdated facts.
    private func scoped(
        _ observation: HomebrewInventorySnapshotV2, device: DeviceEnrollmentBindingV5, session: KeptSession
    ) async throws(AgentOutcome) -> HomebrewInventorySnapshotV2 {
        // A policy can change even when none of its targets is installed.
        var scope = Set<String>()
        if let bootstrap = try? PreviewFiles.bootstrap(in: settings),
            let credential = try? await session.acquireSession(),
            let response = try? await transport.effectivePolicy(credential: credential)
        {
            if response.statusCode == 401 { await session.invalidateSession(rejectedCredential: credential) }
            if response.statusCode == 200,
                let store = try? LinuxPolicyStore(files: state, device: device, bootstrap: bootstrap),
                let terms = try? store.catalogueTerms(response.body, inventory: observation, at: now())
            {
                scope = Set(terms.formulae.allowed + terms.formulae.required)
                    .subtracting(terms.formulae.prohibited)
                    .intersection(terms.installedFormulae)
            }
        }
        var snapshot = observation
        snapshot.content.catalogueMetadata.removeAll { $0.kind != .formula || !scope.contains($0.identity) }
        do {
            snapshot.contentHash = try HomebrewInventoryConformance.contentHash(for: snapshot.content)
            return snapshot
        } catch {
            throw .unusableObservation
        }
    }

    private func sendFacts(_ report: LinuxDeviceFactsReport, session: KeptSession) async throws(AgentOutcome) {
        var body = report.body
        var legacy = report.legacyBody
        for attempt in 1...Self.factsAttempts {
            var retryAfter: String?
            do {
                let credential = try await session.acquireSession()
                let response = try await transport.deviceFacts(body: body, credential: credential)
                switch response.statusCode {
                case 200: return
                case 400, 413:
                    // A pre-v5 server refuses this locally validated schema or its
                    // larger body. Do not change the report on any other failure.
                    struct Rejection: Decodable { let error: String }
                    guard let previous = legacy,
                        let reason = try? JSONDecoder().decode(Rejection.self, from: response.body),
                        reason.error == (response.statusCode == 400 ? "invalid-request" : "request-too-large")
                    else { throw AgentOutcome.factsNotConfirmed }
                    body = previous
                    legacy = nil
                    continue
                case 401:
                    await session.invalidateSession(rejectedCredential: credential)
                    continue
                case 408, 429, 502, 503, 504: retryAfter = response.retryAfter
                default: throw AgentOutcome.factsNotConfirmed
                }
            } catch AgentHTTPTransportError.transportFailed {
                // The server may have the facts. It keeps the same bytes once.
            } catch DeviceSessionAcquisitionError.retryable(let wait) {
                retryAfter = wait.map { String($0.delaySeconds) }
            } catch {
                if await key.unavailable { throw .signerUnavailable }
                throw .factsNotConfirmed
            }
            guard attempt < Self.factsAttempts else { break }
            do {
                try await pause(ReportingRetryPolicy().delay(forRetryOrdinal: attempt, retryAfter: retryAfter))
            } catch {
                break
            }
        }
        throw .factsNotConfirmed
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
actor KeptSession: DeviceSessionAcquiring {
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
