#if os(Linux)
import Crypto
import Foundation

/// The machine ID survives a change of network. An original hardware address
/// may disappear when undocking or bonding an interface, so it is advisory.
struct MachineOrigin {
    let machine: String
    let addresses: Set<String>

    static func current() -> Self? {
        guard let machine = LinuxHostDetails.line("/etc/machine-id"),
            machine.utf8.count == 32, machine.allSatisfy({ $0.isASCII && $0.isHexDigit }),
            machine.contains(where: { $0 != "0" })
        else { return nil }
        let root = "/sys/class/net/"
        let interfaces = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let addresses = interfaces.compactMap { name -> String? in
            let path = root + name
            guard FileManager.default.fileExists(atPath: path + "/device"),
                LinuxHostDetails.line(path + "/addr_assign_type") == "0",
                let address = LinuxHostDetails.line(path + "/address"), address != "00:00:00:00:00:00"
            else { return nil }
            return address
        }
        return Self(machine: machine.lowercased(), addresses: Set(addresses))
    }

    struct Marker: Codable {
        let binding: Data
        let machine: Data
        let addresses: Set<Data>

        init(_ origin: MachineOrigin, record: Data) {
            let salt = Data(SHA256.hash(data: record))
            binding = salt
            machine = Data(SHA256.hash(data: salt + Data(origin.machine.utf8)))
            addresses = Set(origin.addresses.map { Data(SHA256.hash(data: salt + Data($0.utf8))) })
        }

        func lostAdapters(comparedWith current: Self) -> Bool {
            !addresses.isEmpty && addresses.isDisjoint(with: current.addresses)
        }
    }
}
#endif
