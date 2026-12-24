#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import CBrewMDMLinuxSystem

/// The active kernel security modules. A missing file alone never means a module is off.
struct LinuxKernelSecurity {
    private(set) var lockdown = LinuxKernelLockdownStateV1.unknown
    private(set) var selinux = LinuxSelinuxStateV1.unknown
    private(set) var appArmor = LinuxAppArmorStateV1.unknown

    static func read() -> Self {
        guard SignerHost.hasHostView(), brewmdm_has_securityfs() == 1 else { return Self() }
        return Self(
            modules: SignerFiles.text("/sys/kernel/security/lsm"),
            modes: SignerFiles.text("/sys/kernel/security/lockdown"),
            enforcing: SignerFiles.text("/sys/fs/selinux/enforce"),
            enabled: SignerFiles.text("/sys/module/apparmor/parameters/enabled"))
    }

    init(modules: String? = nil, modes: String? = nil, enforcing: String? = nil, enabled: String? = nil) {
        let active = modules.flatMap(Self.moduleNames)
        // Only the bracketed mode is selected. A kernel built without lockdown has no mode file.
        switch Self.line(modes) {
        case "[none] integrity confidentiality": lockdown = .none
        case "none [integrity] confidentiality": lockdown = .integrity
        case "none integrity [confidentiality]": lockdown = .confidentiality
        case nil where active?.contains("lockdown") == false: lockdown = .none
        default: break
        }
        guard let active else { return }
        if !active.contains("selinux") {
            selinux = .notActive
        } else {
            switch Self.line(enforcing) {
            case "1": selinux = .enforcing
            case "0": selinux = .permissive
            default: break
            }
        }
        if !active.contains("apparmor") {
            appArmor = .notActive
        } else if Self.line(enabled) == "Y" {
            appArmor = .enabled
        }
    }

    private static func line(_ text: String?) -> String? {
        guard let text else { return nil }
        return text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    /// The kernel always lists capability. Reject incomplete lists before drawing negative conclusions.
    private static func moduleNames(_ text: String) -> Set<Substring>? {
        guard let names = line(text)?.split(separator: ",", omittingEmptySubsequences: false),
            names.contains("capability"), Set(names).count == names.count,
            names.allSatisfy({ name in
                !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
            })
        else { return nil }
        return Set(names)
    }
}
#endif
