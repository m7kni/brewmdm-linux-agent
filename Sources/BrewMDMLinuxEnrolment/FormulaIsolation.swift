#if os(Linux)
import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc

enum FormulaArchive {
    static let executable = "/usr/bin/bsdtar"
    static let extractor = "/usr/lib/brewmdm/brewmdm-tar"
    static let mount = "/usr/bin/tar"

    static func problem(_ path: String = executable, wrapper: String = extractor) -> String? {
        for (file, name) in [(path, executable), (wrapper, extractor)] {
            var info = stat()
            // Status runs as root, but the worker runs as a separate service account.
            guard stat(file, &info) == 0, info.st_mode & mode_t(S_IFMT) == S_IFREG,
                info.st_mode & mode_t(S_IXOTH) != 0, access(file, X_OK) == 0
            else { return "Formula operations are unavailable because \(name) is missing or cannot run." }
        }
        return nil
    }

    static func matches(_ source: String = extractor, _ destination: String = mount) -> Bool {
        var original = stat()
        var bound = stat()
        return stat(source, &original) == 0 && stat(destination, &bound) == 0
            && original.st_dev == bound.st_dev && original.st_ino == bound.st_ino
    }
}

enum FormulaRole: String {
    case worker = "brewmdm-formula"
    case observer = "brewmdm-inspect"
    case daemon = "brewmdm-agent"

    var socket: String { "/run/\(rawValue)/control.sock" }
    var group: String { "0::/system.slice/\(rawValue).service\n" }
    var user: uid_t? {
        guard let accounts = SignerFiles.text("/etc/passwd") else { return nil }
        return SignerHost.account(self == .daemon ? "brewmdm" : rawValue, in: accounts)?.user
    }

    func admits(_ facts: SignerPeerFacts, expected: uid_t) -> Bool {
        expected != 0 && facts.user == expected && facts.controlGroup == group && SignerHost.hasNoPrivileges(status: facts.status)
    }

    func trusts(_ connection: Int32) -> Bool {
        guard let facts = SignerPeerFacts(connection: connection), let user else { return false }
        return admits(facts, expected: user)
    }

    // Check the running service, including mount effects. A unit filename on disk is insufficient.
    struct InvalidMounts: Error {}

    func ready() -> Bool { (try? requireReady()) != nil }

    func requireReady() throws {
        if self != .daemon {
            guard let mounts = SignerFiles.text("/proc/self/mountinfo"), acceptsMounts(mounts) else { throw InvalidMounts() }
        }
        guard let worker = Self.worker.user, let daemon = Self.daemon.user, let inspector = Self.observer.user,
            Set([worker, daemon, inspector]).count == 3, geteuid() == user, getuid() == geteuid(), geteuid() != 0,
            SignerHost.hasHostView(), SignerFiles.text("/proc/self/cgroup") == group,
            let status = SignerFiles.text("/proc/self/status"), SignerHost.hasNoPrivileges(status: status),
            SignerHost.field("Seccomp", in: status) == "2"
        else { throw FormulaJob.Refusal.unavailable }
        if self == .daemon { return }
        let prefix = "/home/linuxbrew/.linuxbrew"
        guard PreviewFiles().ownsPrefix(service: worker), access(prefix + "/bin/brew", X_OK) == 0,
            (access(prefix, W_OK) == 0) == (self == .worker),
            ["/run/brewmdm-identity", "/var/lib/brewmdm-identity", "/var/lib/brewmdm", "/var/lib/brewmdm-report"].allSatisfy({ (path: String) in access(path, X_OK) != 0 })
        else { throw FormulaJob.Refusal.unavailable }
    }

    func acceptsMounts(_ mounts: String, extractor: String = FormulaArchive.extractor, archive: String = FormulaArchive.mount) -> Bool {
        let prefix = "/home/linuxbrew/.linuxbrew"
        let paths = mounts.split(separator: "\n").map { $0.split(separator: " ") }.filter { $0.count > 5 }
        func mounted(_ path: String, as mode: String) -> Bool {
            paths.last { $0[4] == path }?[5].split(separator: ",").contains(Substring(mode)) == true
        }
        if self == .worker {
            guard mounted(archive, as: "ro"), FormulaArchive.matches(extractor, archive) else { return false }
        }
        return mounted("/", as: "ro") && mounted("/tmp", as: "rw") && mounted(prefix, as: self == .worker ? "rw" : "ro")
    }
}

/// Linux flock is tied to the open file description. The worker keeps its descriptor until
/// Homebrew exits even if the daemon disappears while the child is running.
final class FormulaLock {
    static let file = "/run/brewmdm-prefix.lock"
    let descriptor: Int32

    init(path: String = file, owner: uid_t = 0, exclusive: Bool, wait: Duration = .zero) throws {
        let file = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        var info = stat()
        guard file >= 0, fstat(file, &info) == 0, info.st_uid == owner, info.st_nlink == 1,
            info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_mode & 0o7777 == 0o440
        else {
            if file >= 0 { close(file) }
            throw FormulaJob.Refusal.unavailable
        }
        let deadline = ContinuousClock.now + wait
        while flock(file, LOCK_NB | (exclusive ? LOCK_EX : LOCK_SH)) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else {
                close(file)
                throw FormulaJob.Refusal.unavailable
            }
            usleep(50_000)
        }
        descriptor = file
    }

    deinit { close(descriptor) }
}
#endif
