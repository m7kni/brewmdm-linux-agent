#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Testing

@Suite("Linux hardware and boot evidence")
struct LinuxHostDetailsTests {
    @Test("The native service reads the current boot while a container gives no host security answer")
    func runningHost() throws {
        // procfs reports zero file sizes. Read to EOF rather than mapping the file.
        func proc(_ name: String) throws -> String {
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/proc/" + name))
            defer { try? file.close() }
            let data = try #require(try file.readToEnd())
            return try #require(String(bytes: data, encoding: .utf8))
        }
        let before = try proc("uptime")
        let bytes = try #require(LinuxDeviceFacts().encoded(at: Date()))
        guard case .linux(let record) = try DeviceFactsProtocolV3.decode(bytes) else { throw AgentOutcome.unusableObservation }
        if SignerHost.hasHostView() {
            let uptime = try #require(record.runtime.uptimeSeconds)
            let boot = try #require(record.runtime.lastBootAt)
            let time = try #require(ISO8601DateFormatter().date(from: boot))
            let after = try proc("uptime")
            let start = try #require(UInt64(before.prefix { $0 != "." }))
            let end = try #require(UInt64(after.prefix { $0 != "." }))
            #expect(start <= uptime && uptime <= end)
            let statistics = try proc("stat")
            #expect(statistics.contains("btime \(Int(time.timeIntervalSince1970))\n"))
            let variable = "/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: variable)), data.count == 5 {
                #expect(record.security.uefiSecureBoot == (data.last == 1 ? .enabled : .disabled))
            }
        } else {
            #expect(record.security.uefiSecureBoot == .unknown)
            #expect(record.security.rootVolumeEncryption == .unknown)
        }
        #expect(record.hardware.serialNumber == nil)
    }

    @Test("Device facts keep a single model name, whole uptime seconds and the kernel boot timestamp")
    func reportsDetails() throws {
        var facts = LinuxDeviceFacts()
        facts.readSecurity = {
            LinuxKernelSecurity(modules: "capability,lockdown,apparmor", modes: "none [integrity] confidentiality", enabled: "Y")
        }
        facts.kernel = .init(release: "6.12", machine: "x86_64") { date in
            var details = LinuxHostDetails(
                model: "Example tower", cpu: "model name\t: Test CPU\nmodel name\t: Test CPU\n",
                uptime: "345.98 121.00\n", statistics: "cpu 1 2 3\nbtime 1700000000\n", at: date)
            details.secureBoot = LinuxHostDetails.secureBootState(Data([7, 0, 0, 0, 1]))
            details.encryption = .dmCrypt
            return details
        }
        let bytes = try #require(facts.encoded(at: Date(timeIntervalSince1970: 1_700_000_345)))
        guard case .linux(let record) = try DeviceFactsProtocolV3.decode(bytes) else { throw AgentOutcome.unusableObservation }
        #expect(record.hardware.modelIdentifier == "Example tower")
        #expect(record.hardware.chip == "Test CPU")
        #expect(record.runtime.uptimeSeconds == 345)
        #expect(record.runtime.lastBootAt == "2023-11-14T22:13:20Z")
        #expect(record.security.uefiSecureBoot == .enabled)
        #expect(record.security.kernelLockdown == .integrity)
        #expect(record.security.selinux == .notActive)
        #expect(record.security.appArmor == .enabled)
        #expect(record.security.rootVolumeEncryption == .dmCrypt)
    }

    @Test("Unreadable, conflicting, future and out-of-range evidence stays absent")
    func invalidDetails() {
        for model in ["Unknown", "To Be Filled By O.E.M.", "two\nlines", String(repeating: "界", count: 24)] {
            let details = LinuxHostDetails(
                model: model, cpu: "model name : One\nmodel name : Two", uptime: "315576001.00 1.00",
                statistics: "btime 2000", at: Date(timeIntervalSince1970: 1000))
            #expect(details.model == nil)
            #expect(details.chip == nil)
            #expect(details.boot == nil)
            #expect(details.uptime == nil)
        }
        let ambiguous = LinuxHostDetails(model: nil, cpu: nil, uptime: "-1.00 0.00", statistics: "btime 1\nbtime 2", at: Date())
        #expect(ambiguous.uptime == nil)
        #expect(ambiguous.boot == nil)
        #expect(LinuxHostDetails.secureBootState(Data([1, 1, 1, 1, 0])) == .disabled)
        for bad in [nil, Data([1]), Data([7, 0, 0, 0, 2]), Data([7, 0, 0, 0, 1, 0])] {
            #expect(LinuxHostDetails.secureBootState(bad) == .unknown)
        }
    }

    @Test("Every partition, mapper and RAID member must lead to known physical storage")
    func encryptionChains() throws {
        let files = FileManager.default
        let sys = files.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try files.createDirectory(atPath: sys, withIntermediateDirectories: false)
        defer { try? files.removeItem(atPath: sys) }
        func write(_ path: String, _ value: String) throws {
            let file = URL(fileURLWithPath: sys + "/" + path)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((value + "\n").utf8).write(to: file)
        }
        func disk(_ number: String, _ name: String, children: [String] = []) throws {
            let node = "devices/" + name
            try write(node + "/dev", number)
            try files.createDirectory(atPath: sys + "/dev/block", withIntermediateDirectories: true)
            try files.createSymbolicLink(atPath: sys + "/dev/block/" + number, withDestinationPath: sys + "/" + node)
            try files.createDirectory(atPath: sys + "/" + node + "/slaves", withIntermediateDirectories: true)
            for child in children { try write(node + "/slaves/" + child + "/dev", child) }
        }
        let storage = LinuxRootStorage(sys: sys)
        func state(_ number: String, type: String = "ext4") -> LinuxRootVolumeEncryptionStateV1 {
            storage.state(mounts: "1 2 \(number) / / rw - \(type) /dev/sda rw\n")
        }
        try disk("8:0", "sda")
        try write("class/block/sda/dev", "8:0")
        try write("devices/sda/device", "present")
        try disk("8:1", "sda/sda1")
        try write("devices/sda/sda1/partition", "1")
        #expect(state("8:1") == .none)
        #expect(state("8:1", type: "overlay") == .unknown)
        try disk("7:0", "loop0")
        #expect(state("7:0") == .unknown)
        try disk("253:0", "dm-0", children: ["8:1"])
        try disk("253:1", "dm-1", children: ["253:0"])
        try write("devices/dm-1/dm/uuid", "CRYPT-LUKS2-example")
        #expect(state("253:1") == .unknown)
        try write("devices/dm-0/dm/uuid", "CRYPT-OTHER-example")
        #expect(state("253:1") == .unknown)
        try write("devices/dm-0/dm/uuid", "LVM-example")
        #expect(state("253:1") == .dmCrypt)
        // The service's private /dev hides the mapper link. Mountinfo and sysfs
        // can use different names for the same Btrfs member.
        let mapped = "fs/btrfs/" + UUID().uuidString
        try write(mapped + "/devices/dm-1/dev", "253:1")
        try write(mapped + "/devinfo/1/missing", "0")
        try write("class/block/dm-1/dev", "253:1")
        try write("class/block/dm-1/dm/name", "root")
        let mount = "1 2 0:42 / / rw - btrfs /dev/mapper/root rw\n"
        #expect(storage.state(mounts: mount) == .dmCrypt)
        #expect(storage.state(mounts: mount.replacingOccurrences(of: "mapper/root", with: "mapper/other")) == .unknown)
        try write("class/block/dm-1/dev", "253:8")
        #expect(storage.state(mounts: mount) == .unknown)
        try write("class/block/dm-1/dev", "253:1")
        try write(mapped + "/devinfo/1/missing", "1")
        #expect(storage.state(mounts: mount) == .unknown)
        try disk("9:0", "md0", children: ["253:1", "253:0"])
        try write("devices/md0/md/raid_disks", "2")
        try write("devices/md0/md/degraded", "0")
        #expect(state("9:0") == .unknown)
        try write("devices/dm-0/dm/uuid", "CRYPT-PLAIN-example")
        #expect(state("9:0") == .dmCrypt)
        try write("devices/md0/md/degraded", "1")
        #expect(state("9:0") == .unknown)
        try write("devices/dm-0/slaves/8:1/dev", "253:1")
        #expect(state("253:1") == .unknown)
        let volume = "fs/btrfs/" + UUID().uuidString
        try write(volume + "/devices/sda/dev", "8:0")
        #expect(state("0:42", type: "btrfs") == .unknown)
        try write(volume + "/devinfo/1/missing", "0")
        #expect(state("0:42", type: "btrfs") == .none)
        try write(volume + "/devinfo/1/missing", "1")
        #expect(state("0:42", type: "btrfs") == .unknown)
    }
}
#endif
