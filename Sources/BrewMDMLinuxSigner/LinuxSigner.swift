#if os(Linux)
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// The root service that holds the device key. It signs for the daemon and does nothing else.
package enum LinuxSigner {
    static let stateDirectory = "/var/lib/brewmdm-identity"
    static let runtimeDirectory = "/run/brewmdm-identity"
    package static let socketPath = "\(runtimeDirectory)/signer.sock"
    static let daemonAccount = "brewmdm"
    static let daemonService = "brewmdm-agent.service"
    static let daemonProgram = "/usr/libexec/brewmdm-agent"

    package static func run(arguments: [String]) throws -> Never {
        guard arguments.isEmpty else { throw SignerFailure.usage }
        guard geteuid() == 0 else { throw SignerFailure.notRoot }
        umask(0o077)
        guard let accounts = SignerFiles.text("/etc/passwd"),
            let daemon = SignerHost.account(daemonAccount, in: accounts)
        else { throw SignerFailure.account }

        // A limit on core files does not stop a kernel that hands them to a program.
        guard brewmdm_protect_memory() == 0, brewmdm_restrict_files(stateDirectory, runtimeDirectory) == 0, brewmdm_restrict_calls(0) == 0,
            let status = SignerFiles.text("/proc/self/status"), SignerHost.isConfined(status: status)
        else { throw SignerFailure.confinement }
        guard SignerHost.hasHostView() else { throw SignerFailure.hostView }
        guard launchIsSafe() else { throw SignerFailure.daemonLaunch }
        guard let commandLine = SignerFiles.text("/proc/cmdline"), SignerHost.keepsState(commandLine: commandLine) else {
            throw SignerFailure.volatileStorage
        }

        let key = try SignerKeyStore(directory: stateDirectory).open()
        let listener = try listen(group: daemon.group)
        let readyAtTick = brewmdm_boot_ticks()
        guard readyAtTick > 0, brewmdm_notify_ready() == 0 else { throw SignerFailure.readiness }
        // From here the signer opens no socket and sends only on a connection it accepted.
        guard brewmdm_restrict_calls(1) == 0 else { throw SignerFailure.confinement }

        let rule = SignerPeerRule(user: daemon.user, service: daemonService, readyAtTick: readyAtTick)
        let service = SignerService(key: key, peers: SignerDaemonCheck(rule: rule, launchIsSafe: launchIsSafe))
        while true { try service.serveNext(on: listener) }
    }

    private static func launchIsSafe() -> Bool {
        SignerHost.launchesDaemonSafely(
            program: daemonProgram, dumpable: SignerFiles.text("/proc/sys/fs/suid_dumpable"))
    }

    /// Only root can write in the directory. The daemon's group may enter it and connect.
    private static func listen(group: gid_t) throws -> Int32 {
        var status = stat()
        if lstat(socketPath, &status) == 0 {
            guard status.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK), status.st_uid == 0, unlink(socketPath) == 0 else {
                throw SignerFailure.socket
            }
        }
        guard lstat(runtimeDirectory, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
            status.st_uid == 0, lchown(runtimeDirectory, 0, group) == 0, chmod(runtimeDirectory, 0o750) == 0
        else { throw SignerFailure.socket }
        let listener = brewmdm_listen(socketPath)
        guard listener >= 0, lchown(socketPath, 0, group) == 0, chmod(socketPath, 0o660) == 0 else {
            throw SignerFailure.socket
        }
        return listener
    }
}
#endif
