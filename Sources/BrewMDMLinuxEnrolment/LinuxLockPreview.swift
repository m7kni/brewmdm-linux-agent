#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation

/// No option selects the platform. Never use a bottle from a different host for this view.
enum LinuxLockPreview {
    #if arch(arm64)
    static let architecture = "arm64"
    #elseif arch(x86_64)
    static let architecture = "x86_64"
    #else
    static let architecture = ""
    #endif

    static func render(_ bytes: Data, assignment: VersionLockAssignmentV1?) throws -> String {
        let view: VersionLockPreview
        do {
            view = try VersionLockPreview(manifest: bytes, platform: .init(os: "linux", architecture: architecture), assignment: assignment)
        } catch VersionLockPreview.Refusal.missingPlatform {
            throw EnrolmentCommand.Problem(text: "The lock has no entry for Linux \(architecture).")
        } catch VersionLockPreview.Refusal.assignmentMismatch {
            throw EnrolmentCommand.Problem(text: "The lock digest or snapshot differs from the signed assignment.")
        } catch {
            throw EnrolmentCommand.Problem(text: "Supply one valid canonical version lock manifest.")
        }
        let source = assignment == nil ? "Unverified offline manifest" : "Advisory lock from the signed policy"
        var lines = ["\(source) for Linux \(architecture). No changes made.", "Snapshot \(view.snapshotID), SHA-256 \(view.digest)"]
        for entry in view.entries {
            let version = entry.revision == 0 ? entry.version : "\(entry.version)_\(entry.revision)"
            let state = entry.unavailableReason.map { "unavailable (\($0))" } ?? "bottle listed"
            let dependencies = entry.dependencies.isEmpty ? "none" : entry.dependencies.joined(separator: ", ")
            lines.append("\(entry.identity) \(version), \(state), dependencies \(dependencies)")
        }
        return lines.joined(separator: "\n")
    }
}
#endif
