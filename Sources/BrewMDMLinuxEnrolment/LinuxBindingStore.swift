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

    static let marker = "machine-origin.v1"
    static let legacyWarning = "This enrolment has no machine check. If this is a copy, stop reporting and enrol it separately."

    var directory = "/var/lib/brewmdm"
    var owner: uid_t = geteuid()
    var isPersistent: (Int32) -> Bool = { brewmdm_is_persistent_filesystem($0) == 1 }

    var machine: () -> MachineOrigin? = MachineOrigin.current

    static let adapterWarning =
        "None of the original network addresses are visible. Reporting continues. Check for a disconnected dock or a network change. Enrol copies separately."

    /// The stored bytes, or nil when this device has none. They prove nothing until the protocol opens them.
    func read(warning: (String) -> Void = { _ in }) throws(AgentOutcome) -> Data? {
        let descriptor = try openDirectory()
        defer { close(descriptor) }
        // An unfinished write means that the server completed an enrolment which this device did not keep.
        guard AgentFiles.isAbsent(AgentFiles.temporaryName(Self.name), in: descriptor) else { throw .damagedEnrolment }
        guard AgentFiles.isAbsent(AgentFiles.temporaryName(Self.marker), in: descriptor) else { throw .damagedEnrolment }
        let record: Data?
        let marker: MachineOrigin.Marker?
        do {
            record = try AgentFiles.read(
                Self.name, in: descriptor, owner: owner, forbidden: 0o7177, limit: DeviceEnrollmentBindingV5Limits.recordBytes)
            marker = try AgentFiles.read(Self.marker, in: descriptor, owner: owner, forbidden: 0o7177, limit: 65536)
                .map { try JSONDecoder().decode(MachineOrigin.Marker.self, from: $0) }
        } catch {
            throw .damagedEnrolment
        }
        // Pre-existing enrolments have no marker. Never silently adopt the first
        // machine to open an old image as the original.
        guard let marker else {
            if record != nil { warning(Self.legacyWarning) }
            return record
        }
        guard let record else { throw .damagedEnrolment }
        guard let local = machine() else { throw .machineChanged }
        let current = MachineOrigin.Marker(local, record: record)
        guard marker.binding == current.binding else { throw .damagedEnrolment }
        guard marker.machine == current.machine else { throw .machineChanged }
        if marker.lostAdapters(comparedWith: current) { warning(Self.adapterWarning) }
        return record
    }

    func create(_ record: Data) throws(AgentOutcome) {
        let descriptor = try openDirectory()
        defer { close(descriptor) }
        // Publish the marker first so an interrupted enrolment cannot look like a legacy one.
        guard let local = machine(), let bytes = try? JSONEncoder().encode(MachineOrigin.Marker(local, record: record)),
            bytes.count <= 65536, AgentFiles.isAbsent(Self.name, in: descriptor),
            AgentFiles.publish(bytes, as: Self.marker, in: descriptor, mode: 0o600, replacing: false),
            AgentFiles.publish(record, as: Self.name, in: descriptor, mode: 0o600, replacing: false)
        else {
            throw .enrolmentNotStored
        }
    }

    /// For root, who may look before the service has made the directory: whether there is no trace of an enrolment.
    var isEmpty: Bool {
        let descriptor = AgentFiles.openDirectory(directory)
        guard descriptor >= 0 else { return errno == ENOENT }
        defer { close(descriptor) }
        return AgentFiles.isAbsent(Self.name, in: descriptor)
            && AgentFiles.isAbsent(Self.marker, in: descriptor)
            && AgentFiles.isAbsent(AgentFiles.temporaryName(Self.marker), in: descriptor)
            && AgentFiles.isAbsent(AgentFiles.temporaryName(Self.name), in: descriptor)
    }

    func openDirectory() throws(AgentOutcome) -> Int32 {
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
