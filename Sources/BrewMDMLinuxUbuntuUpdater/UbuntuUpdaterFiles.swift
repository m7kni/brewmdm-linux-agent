#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Glibc

/// Low-level root-owned filesystem helpers for the Ubuntu security updater.
package enum UbuntuUpdaterFiles {
    package static func exists(_ name: String, in directory: Int32) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    package static func createExclusive(_ bytes: Data, as name: String, in directory: Int32, mode: mode_t) -> Bool {
        let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fchmod(descriptor, mode) == 0,
            SignerFiles.write(bytes, to: descriptor),
            fsync(descriptor) == 0
        else { return false }
        return fsync(directory) == 0
    }

    package static func readRebootRequired(path: String = "/run/reboot-required") -> Bool? {
        var info = stat()
        if stat(path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        return nil
    }

    package static func parseOSRelease(_ text: String) -> (distribution: String?, release: String?) {
        var distribution: String?
        var release: String?
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            var value = String(parts[1])
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            } else if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
                value = String(value.dropFirst().dropLast())
            }
            if parts[0] == "ID" { distribution = value }
            if parts[0] == "VERSION_ID" { release = value }
        }
        return (distribution, release)
    }

    package static func isSupportedHost(osReleasePath: String = "/etc/os-release") -> Bool {
        guard let text = SignerFiles.text(osReleasePath) else { return false }
        let parsed = parseOSRelease(text)
        return parsed.distribution == "ubuntu" && parsed.release == "24.04"
    }

    package static func readRunnerVersion(path: String = "/usr/lib/brewmdm/version") -> String {
        guard let raw = SignerFiles.text(path) else { return "0.0.0" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= Int(UbuntuSecurityUpdateLimitsV1.runnerVersionUtf8Bytes) else {
            return "0.0.0"
        }
        let valid = trimmed.utf8.enumerated().allSatisfy { offset, byte in
            let isAlnum = (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
            if offset == 0 { return isAlnum }
            return isAlnum || byte == 0x2E || byte == 0x2B || byte == 0x2D
        }
        return valid ? trimmed : "0.0.0"
    }

    package static func canonicalEncode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
#endif
