#if os(Linux)
import BrewMDMProtocol
import Glibc

/// Kernel memory and the root filesystem, measured when the daemon makes its report.
struct LinuxCapacity {
    let memory: UInt64?
    let storage: UInt64?
    let available: UInt64?

    static func read() -> Self {
        var root = statvfs()
        let readable = statvfs("/", &root) == 0
        return Self(
            pages: sysconf(Int32(_SC_PHYS_PAGES)), pageSize: sysconf(Int32(_SC_PAGESIZE)),
            root: readable ? root : nil)
    }

    init(pages: Int, pageSize: Int, root: statvfs?) {
        memory = pages > 0 && pageSize > 0 ? Self.bytes(UInt64(pages), of: UInt64(pageSize)) : nil
        guard let root, root.f_frsize > 0, root.f_blocks > 0 else {
            storage = nil
            available = nil
            return
        }
        let fragment = UInt64(root.f_frsize)
        storage = Self.bytes(UInt64(root.f_blocks), of: fragment)
        // Reserved blocks are not available to the service account. Zero available is a valid reading.
        available = root.f_bavail <= root.f_blocks ? Self.bytes(UInt64(root.f_bavail), of: fragment) : nil
    }

    private static func bytes(_ count: UInt64, of size: UInt64) -> UInt64? {
        let (bytes, overflow) = count.multipliedReportingOverflow(by: size)
        return overflow || bytes > DeviceFactsLimitsV1.maximumByteQuantity ? nil : bytes
    }
}
#endif
