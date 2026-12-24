#if os(Linux)
import CBrewMDMLinuxSystem
import Glibc

/// Decides who may ask. A connection is checked when it opens and again before its answer leaves.
protocol SignerPeerChecking {
    func admits(_ connection: Int32) -> Bool
}

/// What the kernel says about the process at the other end of a connection.
package struct SignerPeerFacts: Equatable {
    package var user: uid_t
    package var controlGroup: String
    package var status: String
    var startedAtTick: UInt64

    /// Nil when any fact is missing, or when the process ended while its records were read.
    package init?(connection: Int32) {
        var user: UInt32 = 0
        var process: Int32 = 0
        var pidfd: Int32 = -1
        guard brewmdm_peer(connection, &user, &process, &pidfd) == 0 else { return nil }
        defer { close(pidfd) }
        guard process > 0, let controlGroup = SignerFiles.text("/proc/\(process)/cgroup"),
            let status = SignerFiles.text("/proc/\(process)/status"),
            let started = SignerFiles.text("/proc/\(process)/stat").flatMap(Self.startTick)
        else { return nil }
        // Still alive, so the number was not reused and the records are this process's own.
        guard brewmdm_has_exited(pidfd) == 0 else { return nil }
        self.init(user: user, controlGroup: controlGroup, status: status, startedAtTick: started)
    }

    package init(user: uid_t, controlGroup: String, status: String, startedAtTick: UInt64) {
        self.user = user
        self.controlGroup = controlGroup
        self.status = status
        self.startedAtTick = startedAtTick
    }

    /// Field 22 of `/proc/<pid>/stat`. The program name in field 2 can hold spaces and brackets.
    static func startTick(stat: String) -> UInt64? {
        guard let end = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: end)...].split(separator: " ")
        return fields.count > 19 ? UInt64(fields[19]) : nil
    }
}

/// Admits only the daemon's service, as its own account, without privileges, and only a process that
/// started after this signer was ready. A daemon that outlives a signer is refused by the next one.
struct SignerPeerRule {
    let user: uid_t
    let service: String
    let readyAtTick: UInt64

    func admits(_ facts: SignerPeerFacts) -> Bool {
        facts.user == user && facts.controlGroup == "0::/system.slice/\(service)\n"
            && SignerHost.hasNoPrivileges(status: facts.status) && facts.startedAtTick >= readyAtTick
    }
}

/// The production check. An unsafe launch setting refuses every later request too: a daemon started
/// under it may have been changed, and putting the setting right does not show that it was not.
final class SignerDaemonCheck: SignerPeerChecking {
    private let rule: SignerPeerRule
    private let launchIsSafe: () -> Bool
    private let facts: (Int32) -> SignerPeerFacts?
    private var refusesAll = false

    init(
        rule: SignerPeerRule, launchIsSafe: @escaping () -> Bool,
        facts: @escaping (Int32) -> SignerPeerFacts? = { SignerPeerFacts(connection: $0) }
    ) {
        self.rule = rule
        self.launchIsSafe = launchIsSafe
        self.facts = facts
    }

    func admits(_ connection: Int32) -> Bool {
        if !launchIsSafe() { refusesAll = true }
        guard !refusesAll, let facts = self.facts(connection) else { return false }
        return rule.admits(facts)
    }
}
#endif
