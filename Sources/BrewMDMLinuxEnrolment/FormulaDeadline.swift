#if os(Linux)
import Glibc

/// A deadline shared by the reporter and worker on this boot only. A distinct
/// packet field prevents an older worker interpreting nanoseconds as Unix time.
struct FormulaDeadline: Codable, Equatable {
    let bootNanoseconds: UInt64

    static func now() throws -> UInt64 {
        try now(read: clock_gettime)
    }

    static func now(read: (clockid_t, UnsafeMutablePointer<timespec>) -> Int32) throws -> UInt64 {
        var value = timespec()
        // BOOTTIME includes suspend. Wall clock corrections cannot renew the lease.
        guard read(CLOCK_BOOTTIME, &value) == 0, value.tv_sec >= 0 else { throw FormulaJob.Refusal.unavailable }
        return UInt64(value.tv_sec) * 1_000_000_000 + UInt64(value.tv_nsec)
    }

    // Anchor the server's remaining interval before sending. Neither network
    // delay nor suspend while waiting for a reply may extend the lease.
    init(expires: UInt64, serverTime: UInt64, sentAt: UInt64) throws {
        guard serverTime < expires, expires - serverTime <= (UInt64.max - sentAt) / 1_000_000_000 else {
            throw FormulaJob.Refusal.invalid
        }
        bootNanoseconds = sentAt + (expires - serverTime) * 1_000_000_000
    }

    func shortened(by other: Self) -> Self {
        bootNanoseconds <= other.bootNanoseconds ? self : other
    }
}
#endif
