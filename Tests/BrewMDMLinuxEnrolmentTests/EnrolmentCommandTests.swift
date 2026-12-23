#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Foundation
import Glibc
import Testing

/// These run the command with a stand-in for the service manager. The command insists on root, which
/// the hosted test image provides; any other run fails.
@Suite("The enrol and status commands")
struct EnrolmentCommandTests {
    private final class Host {
        let root = NSTemporaryDirectory() + "/brewmdm-command-\(UUID().uuidString)"
        var requestFile: String { root + "/request/request.json" }
        var settingsFile: String { root + "/settings/agent.json" }
        /// What the service found when it started.
        var seenRequest: Data?
        var calls = [String]()

        init() throws {
            try #require(geteuid() == 0)
            try #require(mkdir(root, 0o700) == 0)
        }

        func command(token: String, exit status: Int32) throws -> EnrolmentCommand {
            let file = root + "/token"
            try Data(token.utf8).write(to: URL(fileURLWithPath: file))
            var command = EnrolmentCommand()
            command.settingsDirectory = root + "/settings"
            command.requestDirectory = root + "/request"
            command.store = LinuxBindingStore(directory: root + "/state", isPersistent: { _ in true })
            command.tokenInput = open(file, O_RDONLY | O_CLOEXEC)
            command.manage = { [self] arguments in
                calls.append(arguments[0])
                switch arguments[0] {
                case "start":
                    seenRequest = try? Data(contentsOf: URL(fileURLWithPath: requestFile))
                    return (status == 0 ? 0 : 1, "")
                case "show":
                    return (0, status < 0 ? "Result=success\nExecMainStatus=0\n" : "Result=exit-code\nExecMainStatus=\(status)\n")
                default: return (0, "")
                }
            }
            return command
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }
    }

    private let arguments = ["--server", "https://mdm.example.com", "--name", "Build host"]

    @Test("The service gets the server, name and token, and the token does not outlive it", arguments: [0, 13] as [Int32])
    func handsOverTheRequest(_ status: Int32) throws {
        let host = try Host()
        defer { host.remove() }
        let command = try host.command(token: testToken + "\n", exit: status)

        #expect(command.run(["enrol"] + arguments) == (status == 0 ? 0 : 1))

        let seen = try JSONDecoder().decode(EnrolmentRequest.self, from: #require(host.seenRequest))
        #expect(seen == EnrolmentRequest(token: testToken, deviceName: "Build host"))
        let settings = try JSONDecoder().decode(AgentSettings.self, from: Data(contentsOf: URL(fileURLWithPath: host.settingsFile)))
        #expect(settings == AgentSettings(server: "https://mdm.example.com"))
        var file = stat()
        let found = lstat(host.requestFile, &file)
        #expect(found == 0)
        #expect(file.st_size == 0)
        #expect(file.st_mode & 0o7777 == 0o600)
    }

    @Test("Each ending of the service has its own explanation")
    func explainsEveryOutcome() throws {
        let host = try Host()
        defer { host.remove() }
        for outcome in AgentOutcome.allCases where outcome != .enrolled {
            let command = try host.command(token: testToken, exit: outcome.rawValue)
            #expect(throws: EnrolmentCommand.Problem(text: outcome.explanation)) { try command.enrol(arguments) }
        }
        // The service did not run, so its last status says nothing.
        let error = #expect(throws: EnrolmentCommand.Problem.self) {
            try host.command(token: testToken, exit: -1).enrol(arguments)
        }
        #expect(error?.text.contains("did not run") == true)
    }

    @Test("A device with any trace of an enrolment is not enrolled again", arguments: [LinuxBindingStore.name, ".enrolment-binding.v5.new"])
    func keepsAnEnrolment(_ name: String) throws {
        let host = try Host()
        defer { host.remove() }
        try #require(mkdir(host.root + "/state", 0o700) == 0)
        try Data("x".utf8).write(to: URL(fileURLWithPath: host.root + "/state/" + name))
        #expect(try host.command(token: testToken, exit: 0).run(["enrol"] + arguments) == 1)
        #expect(host.calls.isEmpty)
        #expect(access(host.settingsFile, F_OK) != 0)
    }

    @Test("A token that is not one, or an unusable address, starts nothing")
    func refusesBadInput() throws {
        let host = try Host()
        defer { host.remove() }
        for token in ["", "not a token", String(testToken.dropLast()), testToken + testToken] {
            #expect(try host.command(token: token, exit: 0).run(["enrol"] + arguments) == 1)
        }
        #expect(try host.command(token: testToken, exit: 0).run(["enrol", "--server", "mdm.example.com"]) == 1)
        for wrong in [[], ["--server"], ["--token", testToken], arguments + ["--name", "Again"], arguments + [testToken]] {
            #expect(try host.command(token: testToken, exit: 0).run(["enrol"] + wrong) == 2)
        }
        #expect(host.calls.isEmpty)
    }

    @Test("The status of a device without an enrolment needs no service")
    func reportsNoEnrolment() throws {
        let host = try Host()
        defer { host.remove() }
        #expect(try host.command(token: testToken, exit: 0).run(["status"]) == 1)
        #expect(host.calls.isEmpty)
    }
}
#endif
