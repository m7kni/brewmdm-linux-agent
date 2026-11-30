#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

/// Reads the default Linux Homebrew installation without enrolling or uploading.
public enum LinuxHomebrewObservation {
    /// Returns a verified snapshot, or throws when the local facts are unavailable.
    public static func collect() throws -> HomebrewInventorySnapshotV1 {
        guard geteuid() != 0 else { throw Unavailable.rootAccount }
        return try collect(at: Date(), run: capture)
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
        case version, installed, formulaNames

        var arguments: [String] {
            switch self {
            case .version: ["--version"]
            case .installed: ["info", "--json=v2", "--installed"]
            case .formulaNames: ["list", "--formula", "-1"]
            }
        }

        var maximumBytes: Int {
            switch self {
            case .version: 64 * 1024
            case .installed: 64 * 1024 * 1024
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
            // Homebrew can omit a rack from `info` if its metadata cannot be loaded.
            // Check against `list`, which can enumerate racks without loading the formula.
            guard let names = String(data: try run(.formulaNames), encoding: .utf8),
                  names.split(separator: "\n").map(String.init).sorted() == content.formulae.map(\.identity.token).sorted()
            else { throw Unavailable.inventory }

            let clock = ISO8601DateFormatter()
            clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let snapshot = HomebrewInventorySnapshotV1(
                collectedAt: clock.string(from: date),
                agentVersion: "0.0.0-dev",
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

    private static func capture(_ probe: Probe) throws -> Data {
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
        process.environment = [
            "HOME": "/nonexistent",
            "PATH": "/usr/bin:/bin",
            "LC_ALL": "C.UTF-8",
            "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_ASK": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            "HOMEBREW_NO_INSTALL_FROM_API": "1",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            var output = Data()
            while let chunk = try reader.read(upToCount: min(64 * 1024, probe.maximumBytes + 1 - output.count)),
                  !chunk.isEmpty {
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
