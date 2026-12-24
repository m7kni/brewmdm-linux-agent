/// How one run of the daemon ended. The raw value is its exit status, which `brewmdm` reads from the
/// service manager, so a number never changes its meaning.
package enum AgentOutcome: Int32, Error, CaseIterable {
    case enrolled = 0
    case notEnrolled = 10
    case tokenRefused = 11
    case serverRefused = 12
    case unreachable = 13
    case nameInUse = 14
    case signerUnavailable = 15
    case damagedEnrolment = 16
    case unusableSettings = 17
    case unsafeStart = 18
    case enrolmentNotStored = 19
    case reportNotSent = 20
    case reportRefused = 21
    case unusableObservation = 22
    case machineChanged = 23
    case storageFull = 24

    /// What to tell the administrator. It names no token, key or server answer.
    package var explanation: String {
        switch self {
        case .enrolled: "This device is enrolled."
        case .notEnrolled: "This device is not enrolled."
        case .tokenRefused:
            "The server refused the token. It may be used, expired, revoked or for another platform. "
                + "An interrupted attempt can also use it up: see \"Start again\" in the enrolment guide."
        case .serverRefused:
            "The server ended the enrolment. If this machine is a copy of another, or was enrolled before, "
                + "see \"Start again\" in the enrolment guide."
        case .unreachable:
            "The server gave no usable answer. Check its address, the network and this machine's clock, then try the same token again."
        case .nameInUse:
            "Another active device has this name. Retire that device or choose another name, then enrol with a new token."
        case .signerUnavailable: "The device key service did not answer. See journalctl -u brewmdm-signer.service."
        case .damagedEnrolment:
            "The stored enrolment is damaged, or it belongs to another device key or server. It was not changed. "
                + "See \"Start again\" in the enrolment guide."
        case .unusableSettings:
            "The server address or the device name cannot be used. An address is like https://mdm.example.com, with nothing after it."
        case .unsafeStart: "The agent could not start safely, so it did nothing."
        case .enrolmentNotStored:
            "The server enrolled this device, but the enrolment could not be stored here. See \"Start again\" in the enrolment guide."
        case .reportNotSent:
            "This device is enrolled, but its last report did not reach the server. Check journalctl -u brewmdm-agent.service and the report timer."
        case .reportRefused:
            "This device is enrolled here, but the server did not accept its last report. "
                + "Check in the console that the device is still active."
        case .machineChanged:
            "The machine identity is missing or changed. Reporting stopped. Check the machine ID and network hardware. Enrol a copy separately and leave the original device active."
        case .storageFull:
            "The report could not be stored. Free space or inodes under /var/lib/brewmdm-report and start brewmdm-report.service."
        case .unusableObservation:
            "This device is enrolled, but there is no usable observation to report. See journalctl -u brewmdm-report.service."
        }
    }
}
