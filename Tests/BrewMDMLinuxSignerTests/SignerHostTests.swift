#if os(Linux)
@testable import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc
import Testing

private let safeStatus = """
    Name:\tbrewmdm-agent
    Threads:\t1
    CapInh:\t0000000000000000
    CapPrm:\t0000000000000000
    CapEff:\t0000000000000000
    CapBnd:\t0000000000000000
    CapAmb:\t0000000000000000
    NoNewPrivs:\t1
    Seccomp:\t2

    """

@Suite("What the signer requires of the machine and its caller")
struct SignerHostTests {
    private let rule = SignerPeerRule(user: 990, service: "brewmdm-agent.service", readyAtTick: 500)
    private let daemon = SignerPeerFacts(
        user: 990, controlGroup: "0::/system.slice/brewmdm-agent.service\n", status: safeStatus, startedAtTick: 501)

    @Test("The daemon's own service is admitted")
    func admitsDaemon() {
        #expect(rule.admits(daemon))
    }

    @Test(
        "Another account is refused, root included", arguments: [0, 991] as [uid_t])
    func refusesUser(_ user: uid_t) {
        var facts = daemon
        facts.user = user
        #expect(!rule.admits(facts))
    }

    @Test(
        "Another control group is refused",
        arguments: [
            "0::/system.slice/brewmdm.service\n",
            "0::/system.slice/brewmdm-agent.service/child\n",
            "0::/user.slice/system.slice/brewmdm-agent.service\n",
            "1:name=systemd:/system.slice/brewmdm-agent.service\n0::/system.slice/brewmdm-agent.service\n",
            "",
        ])
    func refusesControlGroup(_ controlGroup: String) {
        var facts = daemon
        facts.controlGroup = controlGroup
        #expect(!rule.admits(facts))
    }

    @Test(
        "A caller with a capability, or with a way to gain one, is refused",
        arguments: ["CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb", "NoNewPrivs"])
    func refusesPrivilege(_ field: String) {
        var facts = daemon
        let changed = field == "NoNewPrivs" ? ("\(field):\t1", "\(field):\t0") : ("\(field):\t0000000000000000", "\(field):\t0000000000000004")
        facts.status = safeStatus.replacingOccurrences(of: changed.0, with: changed.1)
        #expect(!rule.admits(facts))
        facts.status = safeStatus.replacingOccurrences(of: changed.0 + "\n", with: "")
        #expect(!rule.admits(facts))
        facts.status = safeStatus + changed.0 + "\n"
        #expect(!rule.admits(facts))
    }

    @Test("A daemon from before the signer was ready is refused")
    func refusesEarlierDaemon() {
        var facts = daemon
        facts.startedAtTick = 499
        #expect(!rule.admits(facts))
    }

    @Test("An unsafe launch setting refuses every later request, even once it is corrected")
    func latchesUnsafeLaunch() {
        var safe = true
        let check = SignerDaemonCheck(rule: rule, launchIsSafe: { safe }, facts: { _ in daemon })
        #expect(check.admits(0))
        safe = false
        #expect(!check.admits(0))
        safe = true
        #expect(!check.admits(0))
    }

    @Test("A caller that cannot be read is refused")
    func refusesUnknownCaller() {
        #expect(!SignerDaemonCheck(rule: rule, launchIsSafe: { true }, facts: { _ in nil }).admits(0))
    }

    @Test("The start time is found after a program name with spaces and brackets")
    func readsStartTime() {
        let stat = "42 (a) b) S 1 42 42 0 -1 4194560 1 2 3 4 5 6 7 8 20 0 1 0 98765 1000 10\n"
        #expect(SignerPeerFacts.startTick(stat: stat) == 98765)
        #expect(SignerPeerFacts.startTick(stat: "42 (a) S 1") == nil)
    }

    @Test("The kernel's facts about a connected process are read from a real socket")
    func readsRealPeer() throws {
        let path = NSTemporaryDirectory() + "/s-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        let listener = brewmdm_listen(path)
        try #require(listener >= 0)
        defer {
            close(listener)
            unlink(path)
        }
        let client = brewmdm_connect(path)
        try #require(client >= 0)
        defer { close(client) }
        let connection = brewmdm_accept(listener)
        try #require(connection >= 0)
        defer { close(connection) }

        let facts = try #require(SignerPeerFacts(connection: connection))
        #expect(facts.user == geteuid())
        #expect(facts.controlGroup == SignerFiles.text("/proc/self/cgroup"))
        #expect(SignerHost.field("Pid", in: facts.status) == String(getpid()))
        #expect(facts.startedAtTick > 0 && facts.startedAtTick <= brewmdm_boot_ticks())
    }

    @Test("The signer must have no privilege or second thread, and its filter must apply")
    func requiresConfinement() {
        #expect(SignerHost.isConfined(status: safeStatus))
        for (from, to) in [("Seccomp:\t2", "Seccomp:\t0"), ("Threads:\t1", "Threads:\t2"), ("NoNewPrivs:\t1", "NoNewPrivs:\t0")] {
            let status = safeStatus.replacingOccurrences(of: from, with: to)
            #expect(!SignerHost.isConfined(status: status))
        }
    }

    @Test("Hidden processes are refused")
    func requiresVisibleProcesses() {
        let proc = "32 30 0:27 / /proc rw,nosuid shared:5 - proc proc rw"
        #expect(SignerHost.showsEveryProcess(mountinfo: proc + "\n"))
        #expect(SignerHost.showsEveryProcess(mountinfo: proc + ",hidepid=off\n"))
        #expect(!SignerHost.showsEveryProcess(mountinfo: proc + ",gid=5,hidepid=invisible\n"))
        #expect(!SignerHost.showsEveryProcess(mountinfo: proc + "\n" + proc + ",hidepid=2\n"))
        #expect(!SignerHost.showsEveryProcess(mountinfo: "32 30 0:27 / /proc rw - tmpfs tmpfs rw\n"))
        #expect(!SignerHost.showsEveryProcess(mountinfo: ""))
    }

    @Test("A machine that forgets its state is refused")
    func requiresLastingState() {
        for line in ["root=/dev/vda1 ro quiet", "systemd.volatile=no", "systemd.volatile=OFF ro", ""] {
            #expect(SignerHost.keepsState(commandLine: line + "\n"), "\(line)")
        }
        for line in [
            "systemd.volatile", "systemd.volatile=", "systemd.volatile=yes", "ro systemd.volatile=state",
            "systemd.volatile=no systemd.volatile=overlay", "\"systemd.volatile=yes\"", "systemd.volatile=\"yes\"", "systemd.volatile=maybe",
        ] {
            #expect(!SignerHost.keepsState(commandLine: line + "\n"), "\(line)")
        }
    }

    @Test("The daemon's program must be one that its account cannot read or replace")
    func requiresSafeLaunch() throws {
        // Not in /tmp, which every account can write to. The hosted test image runs as root, and any other run
        // must fail here, because only root can give a file away.
        try #require(geteuid() == 0)
        let directory = "/var/lib/brewmdm-launch-\(UUID().uuidString)"
        try #require(mkdir(directory, 0o755) == 0)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let program = directory + "/agent"
        try Data("x".utf8).write(to: URL(fileURLWithPath: program))
        func isSafe(_ dumpable: String? = "2\n") -> Bool {
            SignerHost.launchesDaemonSafely(program: program, dumpable: dumpable)
        }
        #expect(chmod(program, 0o711) == 0)
        #expect(isSafe())
        #expect(isSafe("0\n"))
        #expect(!isSafe("1\n"))
        #expect(!isSafe(nil))

        for path in [program, directory] {
            #expect(chown(path, 65534, 0) == 0)
            #expect(!isSafe(), "\(path)")
            #expect(chown(path, 0, 0) == 0)
            #expect(isSafe())
        }

        #expect(chmod(program, 0o755) == 0)
        #expect(!isSafe())
        #expect(chmod(program, 0o711) == 0)
        #expect(chmod(directory, 0o775) == 0)
        #expect(!isSafe())
        #expect(chmod(directory, 0o755) == 0)
        #expect(link(program, program + "-2") == 0)
        #expect(!isSafe())
        #expect(unlink(program) == 0)
        #expect(!isSafe())
        #expect(symlink(program + "-2", program) == 0)
        #expect(!isSafe())
    }

    @Test("The daemon's account is found once and is never root")
    func readsAccount() {
        let accounts = "root:x:0:0:root:/root:/bin/sh\nbrewmdm:x:990:989::/nonexistent:/usr/sbin/nologin\n"
        let account = SignerHost.account("brewmdm", in: accounts)
        #expect(account?.user == 990)
        #expect(account?.group == 989)
        #expect(SignerHost.account("root", in: accounts)?.user == nil)
        #expect(SignerHost.account("brew", in: accounts)?.user == nil)
        #expect(SignerHost.account("brewmdm", in: accounts + accounts)?.user == nil)
    }
}
#endif
