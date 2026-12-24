#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

struct FormulaJob: Codable, Equatable {
    enum Refusal: Error { case invalid, unavailable, changed }
    let operation: HomebrewPolicyOperationV1
    let target: HomebrewPackageReferenceV1
    let removeAllVersions: Bool

    init(operation: HomebrewPolicyOperationV1, target: HomebrewPackageReferenceV1, removeAllVersions: Bool = false) throws {
        guard !removeAllVersions || operation == .uninstall else { throw Refusal.invalid }
        guard operation != .tapAdd, target.kind == .formula, target.identity.hasPrefix("homebrew/core/"),
            let name = target.identity.split(separator: "/", omittingEmptySubsequences: false).last,
            target.identity == "homebrew/core/" + name,
            let first = name.first, first.isASCII && (first.isLowercase || first.isNumber),
            name.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || "+-.@_".contains($0)) }),
            try canonicalizeHomebrewPackageReferencesV1([target]) == [target]
        else { throw Refusal.invalid }
        self.operation = operation
        self.target = target
        self.removeAllVersions = removeAllVersions
    }

    private enum CodingKeys: CodingKey { case operation, target, removeAllVersions }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            operation: values.decode(HomebrewPolicyOperationV1.self, forKey: .operation),
            target: values.decode(HomebrewPackageReferenceV1.self, forKey: .target),
            removeAllVersions: values.decode(Bool.self, forKey: .removeAllVersions))
    }

    var arguments: [String] {
        // Ordinary uninstall selects the linked keg and can leave older versions installed.
        let options = operation == .uninstall ? (removeAllVersions ? ["--force"] : []) : ["--force-bottle"]
        return [operation.rawValue, "--formula"] + options + ["--", target.identity]
    }

    #if arch(arm64)
    static let architecture = "arm64_linux"
    #elseif arch(x86_64)
    static let architecture = "x86_64_linux"
    #else
    static let architecture = ""
    #endif

    struct Candidate: Codable, Equatable {
        let version: String
        let sha256: String
    }

    // Restrict this first plan to one leaf. A missing dependency list cannot establish that.
    func candidate(_ bytes: Data, dependencies: Data) throws -> Candidate {
        guard dependencies.isEmpty, !Self.architecture.isEmpty,
            let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
            let casks = result["casks"] as? [Any], casks.isEmpty,
            let entries = result["formulae"] as? [[String: Any]], entries.count == 1,
            let info = entries.first, let name = info["name"] as? String, "homebrew/core/" + name == target.identity,
            info["tap"] as? String == "homebrew/core", info["pinned"] as? Bool == false,
            info["disabled"] as? Bool == false,
            ["dependencies", "recommended_dependencies", "uses_from_macos", "requirements"].allSatisfy({ (info[$0] as? [Any])?.isEmpty == true }),
            let versions = info["versions"] as? [String: Any], versions["bottle"] as? Bool == true,
            let version = versions["stable"] as? String, !version.isEmpty, let revision = info["revision"] as? Int, revision >= 0,
            let bottles = info["bottle"] as? [String: Any], let stable = bottles["stable"] as? [String: Any],
            let files = stable["files"] as? [String: [String: Any]], let bottle = files[Self.architecture],
            let digest = bottle["sha256"] as? String, digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }),
            let url = bottle["url"] as? String, url.hasPrefix("https://ghcr.io/v2/homebrew/core/"), url.hasSuffix("/blobs/sha256:" + digest)
        else { throw Refusal.invalid }
        return Candidate(version: revision == 0 ? version : "\(version)_\(revision)", sha256: digest)
    }
}

/// The worker calls these fixed probes and one mutation. No process inherits the caller's environment.
struct FormulaBrew {
    var bootTime: () throws -> UInt64 = FormulaDeadline.now
    var executable = "/home/linuxbrew/.linuxbrew/bin/brew"
    var ownsPrefix: () -> Bool = { PreviewFiles().ownsPrefix(service: geteuid()) }

    func resolve(_ job: FormulaJob) throws -> FormulaJob.Candidate? {
        try Self.resolve(job) { try run($0, capture: true) }
    }

    static func resolve(_ job: FormulaJob, query: ([String]) throws -> Data) throws -> FormulaJob.Candidate? {
        if job.operation == .uninstall {
            guard try query(["uses", "--installed", "--recursive", "--", job.target.identity]).isEmpty else { throw FormulaJob.Refusal.invalid }
            if job.removeAllVersions {
                // --force also permits removing a pin. Recheck it immediately before the child.
                let info = try query(["info", "--json=v2", "--formula", "--", job.target.identity])
                guard let result = try JSONSerialization.jsonObject(with: info) as? [String: Any],
                    let entries = result["formulae"] as? [[String: Any]], entries.count == 1, let formula = entries.first,
                    let name = formula["name"] as? String, "homebrew/core/" + name == job.target.identity,
                    formula["tap"] as? String == "homebrew/core", formula["pinned"] as? Bool == false
                else { throw FormulaJob.Refusal.changed }
            }
            return nil
        }
        // Ask Homebrew for the Linux resolution too. Metadata can omit implicit dependencies.
        let dependencies = try query(["deps", "--full-name", "--formula", "--include-implicit", "--", job.target.identity])
        let info = try query(["info", "--json=v2", "--formula", "--", job.target.identity])
        return try job.candidate(info, dependencies: dependencies)
    }

    func execute(_ job: FormulaJob, approved: FormulaJob.Candidate?, deadline: FormulaDeadline) throws {
        guard try resolve(job) == approved else { throw FormulaJob.Refusal.changed }
        _ = try run(job.arguments, capture: false, deadline: deadline)
    }

    private func run(_ arguments: [String], capture: Bool, deadline: FormulaDeadline? = nil) throws -> Data {
        guard getuid() != 0, geteuid() == getuid(), ownsPrefix() else { throw FormulaJob.Refusal.unavailable }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.arguments = arguments
        process.environment = [
            "HOME": "/var/lib/brewmdm-formula", "PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8",
            "HOMEBREW_CACHE": "/var/cache/brewmdm-formula", "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ASK": "1", "HOMEBREW_NO_BOOTSNAP": "1",
            "HOMEBREW_NO_AUTOREMOVE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
            "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1", "HOMEBREW_NO_INSTALL_UPGRADE": "1",
            "HOMEBREW_NO_INSECURE_REDIRECT": "1",
        ]
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if capture { process.standardOutput = pipe } else { process.standardOutput = FileHandle.nullDevice }
        if let deadline, try bootTime() >= deadline.bootNanoseconds { throw FormulaJob.Refusal.changed }
        try process.run()
        var data = Data()
        if capture {
            // Drain even a rejected producer. Keep the lock until systemd or the child ends the run.
            let limit = 1024 * 1024
            while let chunk = try reader.read(upToCount: 16384), !chunk.isEmpty {
                if data.count <= limit { data.append(chunk) }
            }
            process.waitUntilExit()
            guard data.count <= limit else { throw FormulaJob.Refusal.invalid }
        } else {
            process.waitUntilExit()
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw FormulaJob.Refusal.unavailable }
        return data
    }
}
#endif
