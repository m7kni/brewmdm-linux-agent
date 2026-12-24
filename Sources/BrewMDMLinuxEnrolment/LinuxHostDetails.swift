#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Glibc

/// Read at collection time, after any retries of the Homebrew upload.
struct LinuxHostDetails {
    var model: String?
    var chip: String?
    var uptime: UInt64?
    var boot: String?
    var secureBoot = LinuxUefiSecureBootStateV1.unknown
    var encryption = LinuxRootVolumeEncryptionStateV1.unknown

    static func read(at date: Date) -> Self {
        guard SignerHost.hasHostView() else { return Self() }
        let mounts = SignerFiles.text("/proc/self/mountinfo") ?? ""
        var result = Self(
            model: line("/sys/class/dmi/id/product_name"), cpu: text("/proc/cpuinfo"),
            uptime: text("/proc/uptime"), statistics: text("/proc/stat"), at: date)
        result.secureBoot = firmware(mounts: mounts)
        result.encryption = LinuxRootStorage().state(mounts: mounts)
        return result
    }

    init() {}

    init(model: String?, cpu: String?, uptime: String?, statistics: String?, at date: Date) {
        self.model = Self.label(model, maximum: DeviceFactsLimitsV1.modelIdentifierUtf8Bytes)
        let models =
            cpu?.split(separator: "\n").compactMap { line -> String? in
                let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "model name" else { return nil }
                return pair[1].trimmingCharacters(in: .whitespaces)
            } ?? []
        if Set(models).count == 1 { chip = Self.label(models.first, maximum: DeviceFactsLimitsV1.chipUtf8Bytes) }

        if let uptime, uptime.range(of: #"\A[0-9]+\.[0-9]+ [0-9]+\.[0-9]+\n?\z"#, options: .regularExpression) != nil,
            let seconds = UInt64(uptime.prefix { $0 != "." }), seconds <= DeviceFactsLimitsV1.maximumUptimeSeconds
        {
            self.uptime = seconds
        }
        let boots = statistics?.split(separator: "\n").filter { $0.hasPrefix("btime ") } ?? []
        if boots.count == 1, let seconds = UInt64(boots[0].dropFirst(6)), seconds > 0, Double(seconds) <= date.timeIntervalSince1970 {
            boot = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(seconds)))
        }
    }

    private static func label(_ input: String?, maximum: UInt64) -> String? {
        guard let value = input?.trimmingCharacters(in: .whitespaces), !value.isEmpty, value.utf8.count <= maximum,
            value.rangeOfCharacter(from: .controlCharacters) == nil,
            !["unknown", "none", "default string", "system product name", "to be filled by o.e.m."].contains(value.lowercased())
        else { return nil }
        return value
    }

    static func text(_ path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard let bytes = SignerFiles.read(descriptor, limit: 1 << 20) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    static func line(_ path: String) -> String? {
        guard let value = text(path) else { return nil }
        return value.hasSuffix("\n") ? String(value.dropLast()) : value
    }

    private static func firmware(mounts: String) -> LinuxUefiSecureBootStateV1 {
        let firmware = AgentFiles.openDirectory("/sys/firmware")
        guard firmware >= 0 else { return .unknown }
        defer { close(firmware) }
        if AgentFiles.isAbsent("efi", in: firmware) {
            let rows = mounts.split(separator: "\n")
            guard rows.contains(where: { $0.contains(" /sys ") && $0.contains(" - sysfs ") }),
                !rows.contains(where: { $0.contains(" /sys/firmware ") })
            else { return .unknown }
            return .notUefi
        }
        let variables = "/sys/firmware/efi/efivars"
        guard
            mounts.split(separator: "\n").contains(where: { row in
                let fields = row.split(separator: " ")
                return fields.count > 5 && fields[4] == variables && row.contains(" - efivarfs ")
            })
        else { return .unknown }
        let descriptor = open(variables + "/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return .unknown }
        defer { close(descriptor) }
        return secureBootState(SignerFiles.read(descriptor, limit: 5))
    }

    static func secureBootState(_ bytes: Data?) -> LinuxUefiSecureBootStateV1 {
        guard let bytes, bytes.count == 5 else { return .unknown }
        switch bytes.last {
        case 0: return .disabled
        case 1: return .enabled
        default: return .unknown
        }
    }
}
#endif
