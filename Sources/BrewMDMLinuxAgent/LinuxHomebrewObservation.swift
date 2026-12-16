#if os(Linux)
import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Glibc

/// Reads the default Linux Homebrew installation without enrolling or uploading.
public enum LinuxHomebrewObservation {
    private static let agentVersion = "0.0.0-dev"

    /// Returns a verified snapshot, or throws when the local facts are unavailable.
    public static func collect() throws -> HomebrewInventorySnapshotV1 {
        guard geteuid() != 0 else { throw Unavailable.rootAccount }
        let environment = probeEnvironment()
        return try collect(at: Date()) { try capture($0, environment: environment) }
    }

    /// Returns validated v2 wire bytes without a trailing newline. Does not send or store them.
    public static func collectSnapshot() throws -> Data {
        guard geteuid() != 0 else { throw Unavailable.rootAccount }
        let environment = probeEnvironment()
        return try collectSnapshot(at: Date()) { try capture($0, environment: environment) }
    }

    package static func collectSnapshotLine() throws -> Data {
        var body = try collectSnapshot()
        guard body.count < HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes else { throw Unavailable.output }
        body.append(0x0A)
        return body
    }

    package static func encodeLine(_ snapshot: HomebrewInventorySnapshotV1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var data = try encoder.encode(snapshot)
        guard data.count < HomebrewInventoryLimits.maximumSnapshotEncodedBytes else { throw Unavailable.output }
        data.append(0x0A)
        return data
    }

    enum Probe {
        case version, installed, formulaNames, outdated

        var arguments: [String] {
            switch self {
            case .version: ["--version"]
            case .installed: ["info", "--json=v2", "--installed"]
            case .formulaNames: ["list", "--formula", "-1"]
            case .outdated: ["outdated", "--json=v2"]
            }
        }

        var maximumBytes: Int {
            switch self {
            case .version: 64 * 1024
            case .installed, .outdated: 64 * 1024 * 1024
            case .formulaNames: HomebrewInventoryLimits.maximumContentEncodedBytes
            }
        }
    }

    enum Unavailable: Error, Equatable, CustomStringConvertible {
        case rootAccount, homebrew, version, inventory, output

        var description: String {
            switch self {
            case .rootAccount: "observation must run as an unprivileged account"
            case .homebrew: "Homebrew is not executable at the default Linux prefix"
            case .version: "Homebrew version could not be read"
            case .inventory: "Homebrew inventory could not be read or was incomplete"
            case .output: "inventory did not fit the snapshot wire limits"
            }
        }
    }

    static func collect(at date: Date, run: (Probe) throws -> Data) throws -> HomebrewInventorySnapshotV1 {
        let versions: HomebrewInventorySourceVersionsV1
        do {
            versions = try LinuxAgentCore.InventorySource.parseVersions(run(.version))
        } catch let error as Unavailable {
            throw error
        } catch {
            throw Unavailable.version
        }

        do {
            let content = try LinuxAgentCore.InventorySource.decodeAndProject(run(.installed))
            try requireCompleteInventory(content, names: run(.formulaNames))
            let snapshot = HomebrewInventorySnapshotV1(
                collectedAt: collectionTime(date),
                agentVersion: agentVersion,
                sourceVersions: versions,
                content: content,
                contentHash: try HomebrewInventoryConformance.contentHash(for: content)
            )
            try HomebrewInventoryConformance.verify(snapshot)
            return snapshot
        } catch {
            throw Unavailable.inventory
        }
    }

    static func collectSnapshot(at date: Date, run: (Probe) throws -> Data) throws -> Data {
        let versionOutput = try run(.version)
        do {
            // Keep the version diagnostic ahead of inventory probes, as for v1.
            _ = try LinuxAgentCore.InventorySource.parseVersions(versionOutput)
        } catch {
            throw Unavailable.version
        }
        do {
            let body = try LinuxAgentCore.InventorySource.encodeSnapshot(
                installedJSON: run(.installed),
                outdatedJSON: run(.outdated),
                versionOutput: versionOutput,
                collectedAt: collectionTime(date),
                agentVersion: agentVersion,
                endpointUpdateVariant: BrewMDMAgentBuild.variant.endpointUpdateVariant
            )
            // The pinned encoder already verifies structure and hash. Read back its installed
            // projection to apply the Linux rack check without projecting the raw input twice.
            let snapshot = try JSONDecoder().decode(HomebrewInventorySnapshotV2.self, from: body)
            try requireCompleteInventory(snapshot.content.installed, names: run(.formulaNames))
            return body
        } catch {
            throw Unavailable.inventory
        }
    }

    private static func requireCompleteInventory(_ content: HomebrewInventoryContentV1, names: Data) throws {
        // `info` can omit a rack if metadata fails to load. `list` can enumerate racks without metadata.
        guard let names = String(data: names, encoding: .utf8),
            names.split(separator: "\n").map(String.init).sorted() == content.formulae.map(\.identity.token).sorted()
        else { throw Unavailable.inventory }
    }

    private static func collectionTime(_ date: Date) -> String {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return clock.string(from: date)
    }

    private static func probeEnvironment() -> [String: String] {
        var environment = [
            "HOME": "/nonexistent",
            "PATH": "/usr/bin:/bin",
            "LC_ALL": "C.UTF-8",
            "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_ASK": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1",
        ]
        let cache = "/var/cache/brewmdm/homebrew"
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: "\(cache)/api", isDirectory: &isDirectory), isDirectory.boolValue {
            environment["HOMEBREW_CACHE"] = cache
        } else {
            environment["HOMEBREW_NO_INSTALL_FROM_API"] = "1"
        }
        return environment
    }

    private static func capture(_ probe: Probe, environment: [String: String]) throws -> Data {
        let brew = "/home/linuxbrew/.linuxbrew/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else { throw Unavailable.homebrew }
        let failure: Unavailable = probe == .version ? .version : .inventory
        let process = Process()
        let stdout = Pipe()
        let reader = stdout.fileHandleForReading
        defer { try? reader.close() }
        process.executableURL = URL(fileURLWithPath: brew)
        process.arguments = probe.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            var output = Data()
            while let chunk = try reader.read(upToCount: min(64 * 1024, probe.maximumBytes + 1 - output.count)),
                !chunk.isEmpty
            {
                guard chunk.count <= probe.maximumBytes - output.count else { throw failure }
                output.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw failure }
            return output
        } catch {
            if process.isRunning { process.terminate() }
            throw failure
        }
    }
}
#endif
