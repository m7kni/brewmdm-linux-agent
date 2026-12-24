#if os(Linux)
import BrewMDMProtocol
import Foundation

/// A conclusion about the root filesystem requires every backing chain, including the
/// devices below a recognised encryption layer. Other mounts are outside this reading.
struct LinuxRootStorage {
    var sys = "/sys"
    private static let encrypted = ["CRYPT-LUKS1-", "CRYPT-LUKS2-", "CRYPT-PLAIN-", "CRYPT-BITLK-", "CRYPT-TCRYPT-"]
    private static let transparent = ["CRYPT-VERITY-", "CRYPT-INTEGRITY-", "LVM-", "mpath-"]

    func state(mounts: String) -> LinuxRootVolumeEncryptionStateV1 {
        let roots = mounts.split(separator: "\n").map { $0.split(separator: " ") }.filter { $0.count > 4 && $0[4] == "/" }
        guard roots.count == 1, let row = roots.first, let dash = row.firstIndex(of: "-"), dash + 3 < row.count else { return .unknown }
        let devices: [String]
        switch row[dash + 1] {
        case "ext4", "xfs": devices = [String(row[2])]
        case "btrfs":
            guard let members = members(of: String(row[dash + 2])) else { return .unknown }
            devices = members
        default: return .unknown
        }
        var budget = 512
        var paths = Set<Bool>()
        for device in devices {
            guard let evidence = walk(device, encrypted: false, ancestors: [], budget: &budget) else { return .unknown }
            paths.formUnion(evidence)
        }
        guard paths.count == 1 else { return .unknown }
        return paths.contains(true) ? .dmCrypt : .none
    }

    private func walk(_ device: String, encrypted: Bool, ancestors: Set<String>, budget: inout Int) -> Set<Bool>? {
        guard budget > 0, ancestors.count < 32, !ancestors.contains(device),
            device.range(of: #"\A[0-9]+:[0-9]+\z"#, options: .regularExpression) != nil
        else { return nil }
        budget -= 1
        let url = URL(fileURLWithPath: sys + "/dev/block/" + device).resolvingSymlinksInPath()
        let path = url.path
        let name = url.lastPathComponent
        guard path.hasPrefix(sys + "/devices/"), LinuxHostDetails.line(path + "/dev") == device,
            let entries = list(path)
        else { return nil }
        let visited = ancestors.union([device])
        if entries.contains("partition") {
            guard let parent = LinuxHostDetails.line(url.deletingLastPathComponent().path + "/dev") else { return nil }
            return walk(parent, encrypted: encrypted, ancestors: visited, budget: &budget)
        }
        guard let children = list(path + "/slaves") else { return nil }
        var covered = encrypted
        if entries.contains("dm") {
            guard let identifier = LinuxHostDetails.line(path + "/dm/uuid"),
                identifier.range(of: #"\A[!-~]+\z"#, options: .regularExpression) != nil
            else { return nil }
            if Self.encrypted.contains(where: { identifier.hasPrefix($0) && identifier.count > $0.count }) {
                covered = true
            } else if !Self.transparent.contains(where: { identifier.hasPrefix($0) && identifier.count > $0.count })
                && identifier.range(of: #"\Apart[0-9]+-.+\z"#, options: .regularExpression) == nil
            {
                return nil
            }
        } else if entries.contains("md") {
            guard LinuxHostDetails.line(path + "/md/degraded") == "0",
                LinuxHostDetails.line(path + "/md/raid_disks") == String(children.count)
            else { return nil }
        } else {
            guard children.isEmpty, entries.contains("device"), !path.hasPrefix(sys + "/devices/virtual/"),
                name.range(of: #"\A((sd|vd|xvd)[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)\z"#, options: .regularExpression) != nil
            else { return nil }
            return [covered]
        }
        guard !children.isEmpty else { return nil }
        var paths = Set<Bool>()
        for child in children {
            guard let number = LinuxHostDetails.line(path + "/slaves/" + child + "/dev"),
                let evidence = walk(number, encrypted: covered, ancestors: visited, budget: &budget)
            else { return nil }
            paths.formUnion(evidence)
        }
        return paths
    }

    // PrivateDevices hides /dev/mapper links. The kernel exposes both the mapper
    // name and its device number in sysfs, independently of the service's /dev.
    private func deviceNumber(for source: String) -> String? {
        guard source.hasPrefix("/dev/") else { return nil }
        let block = sys + "/class/block"
        let name = String(source.dropFirst(5))
        if name.hasPrefix("mapper/") {
            let alias = String(name.dropFirst(7))
            guard !alias.isEmpty, !alias.contains("/"), let entries = list(block) else { return nil }
            let matches = entries.filter { $0.hasPrefix("dm-") && LinuxHostDetails.line(block + "/" + $0 + "/dm/name") == alias }
            guard matches.count == 1 else { return nil }
            return LinuxHostDetails.line(block + "/" + matches[0] + "/dev")
        }
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
        return LinuxHostDetails.line(block + "/" + name + "/dev")
    }

    // Btrfs uses an anonymous mount device number. Identify one complete filesystem by
    // its mount source and require every member to be present, including during replacement.
    private func members(of source: String) -> [String]? {
        guard let number = deviceNumber(for: source), let filesystems = list(sys + "/fs/btrfs") else { return nil }
        var match: [String]?
        for id in filesystems where UUID(uuidString: id) != nil {
            let path = sys + "/fs/btrfs/" + id
            guard let names = list(path + "/devices") else { return nil }
            let devices = names.compactMap { LinuxHostDetails.line(path + "/devices/" + $0 + "/dev") }
            guard Set(devices).count == names.count else { return nil }
            guard devices.contains(number) else { continue }
            guard match == nil, let info = list(path + "/devinfo"), info.count == names.count,
                info.allSatisfy({ LinuxHostDetails.line(path + "/devinfo/" + $0 + "/missing") == "0" })
            else { return nil }
            match = devices
        }
        return match
    }

    private func list(_ path: String) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: path)
    }
}
#endif
