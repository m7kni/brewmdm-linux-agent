#if os(Linux)
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// The signed record of the server and enrolment this device belongs to.
///
/// It is written once and never replaced. A record that is there and cannot be read is a fault to
/// report, because a second enrolment would hide it.
struct LinuxBindingStore {
    static let name = "enrolment-binding.v5"

    var directory = "/var/lib/brewmdm"
    var owner: uid_t = geteuid()
    var isPersistent: (Int32) -> Bool = { brewmdm_is_persistent_filesystem($0) == 1 }

    /// The stored bytes, or nil when this device has none. They prove nothing until the protocol opens them.
    func read() throws(AgentOutcome) -> Data? {
        let descriptor = try openDirectory()
        defer { close(descriptor) }
        // An unfinished write means that the server completed an enrolment which this device did not keep.
        guard AgentFiles.isAbsent(AgentFiles.temporaryName(Self.name), in: descriptor) else { throw .damagedEnrolment }
        do {
            return try AgentFiles.read(
                Self.name, in: descriptor, owner: owner, forbidden: 0o7177, limit: DeviceEnrollmentBindingV5Limits.recordBytes)
        } catch {
            throw .damagedEnrolment
        }
    }

    func create(_ record: Data) throws(AgentOutcome) {
        let descriptor = try openDirectory()
        defer { close(descriptor) }
        guard AgentFiles.publish(record, as: Self.name, in: descriptor, mode: 0o600, replacing: false) else {
            throw .enrolmentNotStored
        }
    }

    /// For root, who may look before the service has made the directory: whether there is no trace of an enrolment.
    var isEmpty: Bool {
        let descriptor = AgentFiles.openDirectory(directory)
        guard descriptor >= 0 else { return errno == ENOENT }
        defer { close(descriptor) }
        return AgentFiles.isAbsent(Self.name, in: descriptor)
            && AgentFiles.isAbsent(AgentFiles.temporaryName(Self.name), in: descriptor)
    }

    private func openDirectory() throws(AgentOutcome) -> Int32 {
        let descriptor = AgentFiles.openDirectory(directory)
        guard descriptor >= 0 else { throw .unsafeStart }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == owner, status.st_mode & 0o7777 == 0o700,
            isPersistent(descriptor)
        else {
            close(descriptor)
            throw .unsafeStart
        }
        return descriptor
    }
}
#endif
