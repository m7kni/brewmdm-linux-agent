#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

/// The collector writes its local preview through a file opened by systemd.
/// Only the fields needed for a read-only assessment cross the network.
struct UbuntuSecurityAssessment: Decodable {
    private struct Package: Decodable {
        let name, architecture, installed, candidate, origin, suite, eligibility: String
    }

    private let schemaRevision, distribution, release, architecture, ecosystem, state, observedAt: String
    private let localPreview: Bool
    private let indexDate, indexExpiresAt: String?
    private let updates: [Package]?

    static let name = "ubuntu-updates.json"
    private static let previewLimit = 4 * 1024 * 1024
    private static let unavailable = UbuntuSecurityUpdatesV5(state: "unavailable")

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
}
#endif
