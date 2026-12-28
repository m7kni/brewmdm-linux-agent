#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Glibc

/// The machine's operating system, hardware, runtime and security observations.
///
/// The daemon reads them itself, without another program. A null or `unknown` member is one that this
/// agent does not read. It never stands for a negative finding.
struct LinuxDeviceFacts {
    /// The kernel's own names for its release and the machine.
    struct Kernel {
        var release: String
        var machine: String
        var details: (Date) -> LinuxHostDetails = { _ in LinuxHostDetails() }
    }

    var readSecurity: () -> LinuxKernelSecurity = LinuxKernelSecurity.read
    var releaseFiles = ["/etc/os-release", "/usr/lib/os-release"]
    var kernel: Kernel? = Self.runningKernel()
    var readCapacity: () -> LinuxCapacity = LinuxCapacity.read

    var deviceArchitecture: DeviceArchitectureV1? {
        switch kernel?.machine {
        case "x86_64": .x86_64
        case "aarch64": .arm64
        default: nil
        }
    }

    /// Nil when the kernel or the architecture has no place in the record. The reader of the protocol
    /// checks every other member.
    func encoded(at date: Date) -> Data? {
        guard let kernel, let architecture = Self.architectures[kernel.machine] else { return nil }
        let details = kernel.details(date)
        let system = releaseFiles.lazy.compactMap { SignerFiles.text($0) }.first.map(Self.values) ?? [:]
        let distribution = system["ID"].flatMap {
            $0.utf8.allSatisfy(Self.isDistributionByte) ? Self.text($0, DeviceFactsLimitsV3.distributionIdUtf8Bytes) : nil
        }
        let version = system["VERSION_ID"].flatMap { Self.text($0, DeviceFactsLimitsV1.osVersionUtf8Bytes) }
        let operatingSystem: [String: Any] = [
            "name": "Linux", "distributionId": Self.member(distribution), "version": Self.member(version),
            "kernelRelease": kernel.release,
        ]
        let capacity = readCapacity()
        let hardware: [String: Any] = [
            "architecture": architecture, "modelIdentifier": Self.member(details.model), "marketingName": NSNull(), "chip": Self.member(details.chip),
            "physicalMemoryBytes": Self.member(capacity.memory), "storageCapacityBytes": Self.member(capacity.storage),
            "storageFreeBytes": Self.member(capacity.available),
            "serialNumber": NSNull(),
        ]
        let runtime: [String: Any] = [
            "uptimeSeconds": Self.member(details.uptime),
            "lastBootAt": Self.member(details.boot), "locale": NSNull(), "timeZone": NSNull(),
        ]
        let security = readSecurity()
        let record: [String: Any] = [
            "hashRevision": "brewmdm.device-facts/v3", "platform": DeviceFactsPlatformV3.linux.rawValue,
            "collectedAt": ISO8601DateFormatter().string(from: date), "operatingSystem": operatingSystem,
            "hardware": hardware, "runtime": runtime,
            "security": [
                "uefiSecureBoot": details.secureBoot.rawValue, "kernelLockdown": security.lockdown.rawValue,
                "selinux": security.selinux.rawValue, "appArmor": security.appArmor.rawValue, "rootVolumeEncryption": details.encryption.rawValue,
            ],
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
            (try? DeviceFactsProtocolV3.decode(bytes)) != nil
        else { return nil }
        return bytes
    }

    private static let architectures = [
        "x86_64": DeviceArchitectureV1.x86_64.rawValue, "aarch64": DeviceArchitectureV1.arm64.rawValue,
    ]

    private static func runningKernel() -> Kernel? {
        var name = utsname()
        guard uname(&name) == 0, let release = text(of: name.release), let machine = text(of: name.machine) else { return nil }
        return Kernel(release: release, machine: machine, details: LinuxHostDetails.read)
    }

    /// The text of a C character array, up to its first zero.
    private static func text(of characters: some Any) -> String? {
        withUnsafeBytes(of: characters) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
    }

    private static func member<Value>(_ value: Value?) -> Any {
        if let value { return value }
        return NSNull()
    }

    private static func text(_ value: String, _ limit: UInt64) -> String? {
        value.isEmpty || value.utf8.count > Int(limit) ? nil : value
    }

    private static func isDistributionByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
            UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-"):
            true
        default: false
        }
    }

    /// The assignments of an os-release file. A value that needs a shell to read it is left out.
    private static func values(_ file: String) -> [String: String] {
        var values = [String: String]()
        for line in file.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !line.hasPrefix("#") else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "\"" || quote == "'", value.count > 1, value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            values[String(parts[0])] = value.contains(where: { "\"'\\$`".contains($0) }) ? nil : value
        }
        return values
    }
}
#endif
