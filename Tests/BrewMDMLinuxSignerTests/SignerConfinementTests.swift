#if os(Linux)
@testable import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc
import Testing

/// Ends the child process with a number that names the step which went wrong.
private func check(_ condition: Bool, _ step: Int32) {
    if !condition { exit(step) }
}

private func isRefused(_ result: Int, by reason: Int32) -> Bool { result == -1 && errno == reason }

/// The rules last for the life of a process, so each test applies them in a child of its own.
@Suite("The rules the signer puts on itself")
struct SignerConfinementTests {
    @Test("The memory rule applies, and the process can still read the records that the signer checks")
    func protectsMemory() async {
        await #expect(processExitsWith: .success) {
            check(brewmdm_protect_memory() == 0, 10)
            check((try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/ns/pid")) != nil, 11)
            for name in ["status", "stat", "cgroup", "mountinfo"] {
                check(SignerFiles.text("/proc/self/\(name)")?.isEmpty == false, 12)
            }
            exit(EXIT_SUCCESS)
        }
    }

    @Test("The daemon's own rule refuses programs and still allows connections")
    func refusesPrograms() async {
        await #expect(processExitsWith: .success) {
            let path = NSTemporaryDirectory() + "/daemon-calls-\(getpid())"
            check(brewmdm_listen(path) >= 0, 10)
            check(brewmdm_refuse_programs() == 0, 11)
            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("false"), nil]
            check(isRefused(Int(execv("/bin/false", &arguments)), by: EPERM), 12)
            check(brewmdm_connect(path) >= 0, 13)
            exit(EXIT_SUCCESS)
        }
    }

    @Test("Only procfs and its own two directories can be opened")
    func limitsFiles() async {
        await #expect(processExitsWith: .success) {
            let root = NSTemporaryDirectory() + "/signer-files-\(getpid())"
            let state = root + "/state"
            let runtime = root + "/runtime"
            check(mkdir(root, 0o700) == 0 && mkdir(state, 0o700) == 0 && mkdir(runtime, 0o700) == 0, 10)
            check(open("/etc/passwd", O_RDONLY) >= 0, 11)

            check(brewmdm_restrict_files(state, runtime) == 0, 12)

            check(open("/proc/self/status", O_RDONLY) >= 0, 13)
            let directory = open(state, O_RDONLY | O_DIRECTORY)
            check(directory >= 0, 14)
            check(openat(directory, "new", O_WRONLY | O_CREAT | O_EXCL, 0o600) >= 0, 15)
            check(brewmdm_rename_without_replacing(directory, "new", "key") == 0, 16)
            check(brewmdm_listen(runtime + "/signer.sock") >= 0, 17)

            check(isRefused(Int(open("/etc/passwd", O_RDONLY)), by: EACCES), 20)
            check(isRefused(Int(open(root + "/other", O_WRONLY | O_CREAT, 0o600)), by: EACCES), 21)
            check(isRefused(Int(open(runtime + "/file", O_WRONLY | O_CREAT, 0o600)), by: EACCES), 22)
            check(isRefused(Int(mkdir(state + "/directory", 0o700)), by: EACCES), 23)
            exit(EXIT_SUCCESS)
        }
    }

    @Test("No program can be started and no connection made, and later only replies can be sent")
    func limitsCalls() async {
        await #expect(processExitsWith: .success) {
            let path = NSTemporaryDirectory() + "/signer-calls-\(getpid())"
            let listener = brewmdm_listen(path)
            let client = brewmdm_connect(path)
            let connection = brewmdm_accept(listener)
            check(listener >= 0 && client >= 0 && connection >= 0, 10)

            check(brewmdm_restrict_calls(0) == 0, 11)
            // This program would end the child with a failure if it could start.
            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("false"), nil]
            check(isRefused(Int(execv("/bin/false", &arguments)), by: EPERM), 12)
            check(isRefused(Int(brewmdm_connect(path)), by: EPERM), 13)
            let second = brewmdm_listen(path + "-2")
            check(second >= 0, 14)

            check(brewmdm_restrict_calls(1) == 0, 15)
            check(isRefused(Int(brewmdm_listen(path + "-3")), by: EPERM), 16)
            var message: UInt8 = 7
            var address = sockaddr()
            let size = socklen_t(MemoryLayout<sockaddr>.size)
            check(isRefused(sendto(connection, &message, 1, 0, &address, size), by: EPERM), 17)
            check(brewmdm_send(connection, &message, 1) == 0, 18)
            var received: UInt8 = 0
            check(brewmdm_receive(client, &received, 1, 1000) == 1 && received == 7, 19)
            exit(EXIT_SUCCESS)
        }
    }
}
#endif
