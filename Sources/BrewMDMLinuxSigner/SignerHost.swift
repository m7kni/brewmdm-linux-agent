#if os(Linux)
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// What the signer and the daemon require of the machine, read from procfs. The parsers take text so that each rule
/// can be tested.
package enum SignerHost {
    // The kernel gives the first control group and process namespaces these fixed numbers.
    private static let initialNamespaces = ["cgroup": "cgroup:[4026531835]", "pid": "pid:[4026531836]"]

    /// The signer runs without capabilities or new privileges, on one filtered thread. The file rules
    /// cover only the thread that sets them, so there must be no other.
    static func isConfined(status: String) -> Bool {
        hasNoPrivileges(status: status) && field("Seccomp", in: status) == "2" && field("Threads", in: status) == "1"
    }

    /// No capability in any set, and no way to gain one.
    package static func hasNoPrivileges(status: String) -> Bool {
        ["CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb"].allSatisfy {
            field($0, in: status).flatMap { UInt64($0, radix: 16) } == 0
        } && field("NoNewPrivs", in: status) == "1"
    }

    /// The value of a field that `/proc/<pid>/status` holds exactly once.
    package static func field(_ name: String, in status: String) -> String? {
        let lines = status.split(separator: "\n").filter { $0.hasPrefix("\(name):") }
        guard lines.count == 1 else { return nil }
        return lines[0].dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
    }

    /// The caller sees the host's own processes, so that a peer's records are the host's records.
    package static func hasHostView() -> Bool {
        guard brewmdm_is_procfs("/proc") == 1, let mounts = SignerFiles.text("/proc/self/mountinfo"),
            showsEveryProcess(mountinfo: mounts)
        else { return false }
        return initialNamespaces.allSatisfy { name, link in
            (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/ns/\(name)")) == link
        }
    }

    static func showsEveryProcess(mountinfo: String) -> Bool {
        let mounts = mountinfo.split(separator: "\n").map { $0.split(separator: " ") }
            .filter { $0.count > 4 && $0[4] == "/proc" }
        return !mounts.isEmpty
            && mounts.allSatisfy { fields in
                guard let separator = fields.firstIndex(of: "-"), separator + 1 < fields.count,
                    fields[separator + 1] == "proc"
                else { return false }
                return fields.flatMap { $0.split(separator: ",") }.allSatisfy {
                    !$0.hasPrefix("hidepid=") || $0 == "hidepid=off" || $0 == "hidepid=0"
                }
            }
    }

    /// A machine that forgets its state at shutdown would enrol again at each start.
    static func keepsState(commandLine: String) -> Bool {
        // Quotes group words in this file, so drop them. That can only make more words match.
        let text = commandLine.filter { !"\"'\\".contains($0) }
        return text.split(whereSeparator: \.isWhitespace).filter { $0.hasPrefix("systemd.volatile") }.allSatisfy {
            let parts = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] == "systemd.volatile"
                && ["0", "no", "n", "false", "f", "off"].contains(parts[1].lowercased())
        }
    }

    /// The kernel protects the daemon from its own account while it starts only if that account cannot
    /// read its program, and if a process that changes user is not made dumpable.
    static func launchesDaemonSafely(program: String, dumpable: String?, owner: uid_t = 0) -> Bool {
        guard let dumpable, ["0", "2"].contains(dumpable.trimmingCharacters(in: .whitespacesAndNewlines)),
            program.hasPrefix("/")
        else { return false }
        var status = stat()
        guard lstat(program, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            status.st_uid == owner, status.st_mode & 0o7777 == 0o711, status.st_nlink == 1
        else { return false }
        var parent = program
        repeat {
            parent = NSString(string: parent).deletingLastPathComponent
            var status = stat()
            guard lstat(parent, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                status.st_uid == 0 || status.st_uid == owner, status.st_mode & 0o022 == 0
            else { return false }
        } while parent != "/"
        return true
    }

    /// The user and group numbers of a local account. This reads the file itself, because the usual
    /// lookup can ask other services over sockets the signer may not use.
    package static func account(_ name: String, in accounts: String) -> (user: uid_t, group: gid_t)? {
        let lines = accounts.split(separator: "\n").map { $0.split(separator: ":", omittingEmptySubsequences: false) }
            .filter { $0[0] == name }
        guard lines.count == 1, lines[0].count == 7, let user = uid_t(lines[0][2]), let group = gid_t(lines[0][3]),
            user != 0, group != 0
        else { return nil }
        return (user, group)
    }
}
#endif
