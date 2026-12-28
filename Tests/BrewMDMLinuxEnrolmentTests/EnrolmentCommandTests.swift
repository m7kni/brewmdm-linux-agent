#if os(Linux)
@testable import BrewMDMLinuxEnrolment
@testable import BrewMDMLinuxSigner
import BrewMDMProtocol
import Crypto
import Foundation
import Glibc
import Testing

/// These run the command with a stand-in for the service manager. The command insists on root, which
/// the hosted test image provides; any other run fails.
@Suite("The enrol and status commands")
struct EnrolmentCommandTests {
    private final class Host {
        let root: String
        var requestFile: String { root + "/request/request.json" }
        var settingsFile: String { root + "/settings/agent.json" }
        /// What the service found when it started.
        var seenRequest: Data?
        var calls = [String]()
        var reportStarts = [[String]]()
        /// Nil when the service manager does not answer.
        var serviceState: String? = "inactive"
        var storesBinding = true
        var onStart: () -> Void = {}

        init(name: String = UUID().uuidString) throws {
            root = NSTemporaryDirectory() + "/brewmdm-command-\(name)"
            try #require(geteuid() == 0)
            try #require(mkdir(root, 0o700) == 0 || errno == EEXIST)
        }

        /// Whether a command holds the lock now. Asking changes nothing.
        var isLocked: Bool {
            let descriptor = open(root + "/request/lock", O_RDWR | O_CLOEXEC)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            return flock(descriptor, LOCK_EX | LOCK_NB) != 0
        }

        func command(token: String, exit status: Int32) throws -> EnrolmentCommand {
            let file = root + "/token"
            try Data(token.utf8).write(to: URL(fileURLWithPath: file))
            var command = EnrolmentCommand()
            command.settingsDirectory = root + "/settings"
            command.requestDirectory = root + "/request"
            let store = LinuxBindingStore(
                directory: root + "/state", isPersistent: { _ in true },
                machine: { MachineOrigin(machine: "fixture", addresses: ["adapter"]) })
            command.store = store
            command.tokenInput = open(file, O_RDONLY | O_CLOEXEC)
            command.manage = { [self] arguments in
                if arguments.contains("--property=ActiveState") {
                    guard let state = serviceState else { return (1, "") }
                    return (0, "ActiveState=\(state)\n")
                }
                if arguments.contains(LinuxReport.service) {
                    // The report service starts the daemon, which must not find the token again.
                    #expect((try? Data(contentsOf: URL(fileURLWithPath: requestFile))) == Data())
                    reportStarts.append(arguments)
                    return (1, "")
                }
                calls.append(arguments[0])
                switch arguments[0] {
                case "start":
                    seenRequest = try? Data(contentsOf: URL(fileURLWithPath: requestFile))
                    onStart()
                    if status == 0 && storesBinding {
                        do {
                            try FileManager.default.createDirectory(atPath: store.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                            try store.create(Data("binding".utf8))
                        } catch { Issue.record(error) }
                    }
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
        // An enrolled device reports at once, and the command does not wait for that or fail with it.
        #expect(host.reportStarts == (status == 0 ? [["start", "--no-block", "brewmdm-report.service"]] : []))
    }

    @Test("A skipped start cannot report an enrolment without a binding")
    func skippedStart() throws {
        let host = try Host()
        defer { host.remove() }
        host.storesBinding = false
        let command = try host.command(token: testToken, exit: 0)
        #expect(command.run(["enrol"] + arguments) == 1)
        #expect(host.reportStarts.isEmpty)
    }

    @Test("The command explains a failed first report without asking for another token")
    func reportQueue() throws {
        let host = try Host()
        defer { host.remove() }
        let text = try host.command(token: testToken, exit: 0).enrol(arguments)
        #expect(text.contains(AgentOutcome.enrolled.explanation))
        #expect(text.contains("brewmdm-report.timer"))
    }

    @Test("An earlier service failure must be cleared before handing over a token")
    func failedReset() throws {
        let host = try Host()
        defer { host.remove() }
        host.serviceState = "failed"
        var command = try host.command(token: testToken, exit: 0)
        let manage = command.manage
        command.manage = { $0.first == "reset-failed" ? (1, "") : manage($0) }
        #expect(command.run(["enrol"] + arguments) == 1)
        #expect(host.seenRequest == nil)
        #expect(access(host.settingsFile, F_OK) != 0)
    }

    @Test("A failed start ignores an unsuccessful property read or an impossible exit code", arguments: [true, false])
    func failedShow(_ failed: Bool) throws {
        let host = try Host()
        defer { host.remove() }
        var command = try host.command(token: testToken, exit: 13)
        let manage = command.manage
        command.manage = { args in
            if args.contains("--property=Result") { return (failed ? 1 : 0, "Result=exit-code\nExecMainStatus=\(failed ? 11 : 0)\n") }
            return manage(args)
        }
        let problem = #expect(throws: EnrolmentCommand.Problem.self) { try command.enrol(arguments) }
        #expect(problem?.text.contains("journalctl") == true)
    }

    @Test("A failed replacement of the token file cannot silently leave the request available")
    func failedClear() throws {
        let host = try Host()
        defer { host.remove() }
        host.onStart = { #expect(mkdir(host.root + "/request/.request.json.new", 0o700) == 0) }
        let command = try host.command(token: testToken, exit: 0)
        let problem = #expect(throws: EnrolmentCommand.Problem.self) { try command.enrol(arguments) }
        #expect(problem?.text.contains("request.json") == true)
        #expect(access(host.requestFile, F_OK) != 0)
        #expect(host.reportStarts.isEmpty)
    }

    @Test("Status identifies a failed observer even if the agent never ran")
    func failedObserver() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        var command = statusCommand(machine, identity)
        command.manage = { args in
            #expect(args.first == "show")
            return (0, args.contains(LinuxReport.service) ? "ActiveState=failed\n" : "ActiveState=inactive\n")
        }
        let text = try command.status()
        #expect(text.contains(EnrolmentCommand.enrolledStatus))
        #expect(text.contains("journalctl -u brewmdm-report.service"))
    }

    @Test("Status separates local enrolment from a refused report")
    func refusedStatus() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        var command = statusCommand(machine, identity)
        command.manage = { args in
            #expect(args.first == "show")
            return (0, args.contains("--property=Result") ? "Result=exit-code\nExecMainStatus=21\n" : "ActiveState=failed\n")
        }
        let text = try command.status()
        #expect(text.contains(EnrolmentCommand.enrolledStatus))
        #expect(text.contains(AgentOutcome.reportRefused.explanation))
    }

    @Test("Each ending of the service has its own explanation")
    func explainsEveryOutcome() throws {
        // A concurrently forked child can hold a duplicate of the previous lock until exec.
        // Each outcome describes a separate enrolment, so give each its own request directory.
        for outcome in AgentOutcome.allCases where outcome != .enrolled {
            let host = try Host()
            defer { host.remove() }
            let command = try host.command(token: testToken, exit: outcome.rawValue)
            #expect(throws: EnrolmentCommand.Problem(text: outcome.explanation)) { try command.enrol(arguments) }
        }
        // The service did not run, so its last status says nothing.
        let host = try Host()
        defer { host.remove() }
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

    /// Carries a command to another thread. The test waits for that thread before it reads the result.
    private final class Background: @unchecked Sendable {
        private let work: () -> Int32
        private let ended = DispatchSemaphore(value: 0)
        private var status: Int32 = -1

        init(_ work: @escaping () -> Int32) {
            self.work = work
            Thread.detachNewThread { [self] in
                status = self.work()
                ended.signal()
            }
        }

        func result() -> Int32? { ended.wait(timeout: .now() + 20) == .success ? status : nil }
    }

    @Test("A second command is refused while the first waits for its token, and changes nothing")
    func runsOneAtATime() throws {
        let host = try Host()
        defer { host.remove() }
        let fifo = host.root + "/fifo"
        try #require(mkfifo(fifo, 0o600) == 0)
        let command = try host.command(token: testToken, exit: 0)
        let running = Background { command.run(["enrol"] + arguments + ["--token-file", fifo]) }
        // This opens only once the command is at its token. Looking at the lock earlier could take it.
        var token: Int32 = -1
        for _ in 0..<500 where token < 0 {
            usleep(10_000)
            token = open(fifo, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        }
        try #require(token >= 0)
        #expect(host.isLocked)

        let other = try Host()
        defer { other.remove() }
        var second = try other.command(token: testToken, exit: 0)
        second.settingsDirectory = host.root + "/settings"
        second.requestDirectory = host.root + "/request"
        second.store = command.store
        #expect(
            throws: EnrolmentCommand.Problem(text: "Another enrolment is running on this machine. This command changed nothing.")
        ) { try second.enrol(["--server", "https://other.example.com", "--name", "Other host"]) }
        #expect(other.calls.isEmpty)
        #expect(access(host.settingsFile, F_OK) != 0)
        #expect(access(host.requestFile, F_OK) != 0)
        #expect(second.run(["status"]) == 1)
        #expect(other.calls.isEmpty)

        #expect(SignerFiles.write(Data(testToken.utf8), to: token))
        close(token)
        #expect(running.result() == 0)
        let settings = try JSONDecoder().decode(AgentSettings.self, from: Data(contentsOf: URL(fileURLWithPath: host.settingsFile)))
        #expect(settings == AgentSettings(server: "https://mdm.example.com"))
        let seen = try JSONDecoder().decode(EnrolmentRequest.self, from: #require(host.seenRequest))
        #expect(seen.deviceName == "Build host")
        #expect(!host.isLocked)
    }

    @Test("A command that was killed leaves no lock, only its file")
    func releasesTheLockOfAKilledCommand() async throws {
        // The child finds the same directory by the number of its parent.
        let host = try Host(name: "killed-\(getpid())")
        defer { host.remove() }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let host = try Host(name: "killed-\(getppid())")
            host.onStart = {
                // Without the lock this ends in another way, and the test fails.
                if host.isLocked { kill(getpid(), SIGKILL) }
            }
            _ = try host.command(token: testToken, exit: 0).run(["enrol", "--server", "https://mdm.example.com", "--name", "Build host"])
        }
        #expect(access(host.root + "/request/lock", F_OK) == 0)
        #expect(!host.isLocked)
        #expect(try host.command(token: testToken, exit: 0).run(["enrol"] + arguments) == 0)
    }

    @Test("The service of a killed command must end first", arguments: ["activating", "active", "deactivating", "", nil] as [String?])
    func waitsForTheService(_ state: String?) throws {
        let host = try Host()
        defer { host.remove() }
        host.serviceState = state
        let command = try host.command(token: testToken, exit: 0)
        let error = #expect(throws: EnrolmentCommand.Problem.self) { try command.enrol(arguments) }
        let isKnown = state?.isEmpty == false
        #expect(error?.text.contains(isKnown ? "is still working" : "is unknown") == true)
        #expect(error?.status == 1)
        #expect(host.calls.isEmpty)
        #expect(access(host.settingsFile, F_OK) != 0)
        host.serviceState = "failed"
        #expect(try host.command(token: testToken, exit: 0).run(["enrol"] + arguments) == 0)
    }

    @Test("The status of a device without an enrolment needs no service")
    func reportsNoEnrolment() throws {
        let host = try Host()
        defer { host.remove() }
        #expect(try host.command(token: testToken, exit: 0).run(["status"]) == 1)
        #expect(host.calls.isEmpty)
    }

    @Test("The status of an enrolled device comes from its files, and starts nothing")
    func readsTheStatus() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        var state = "inactive"
        var command = statusCommand(machine, identity)
        command.manage = { arguments in
            #expect(arguments.first == "show")
            return (0, "ActiveState=\(state)\n")
        }
        let damaged = EnrolmentCommand.Problem(text: AgentOutcome.damagedEnrolment.explanation)

        // A report that is being sent changes nothing.
        for current in ["inactive", "failed", "activating"] {
            state = current
            #expect(try command.status() == EnrolmentCommand.enrolledStatus)
        }

        // The daemon is storing the enrolment, or stopped while it did.
        try Data().write(to: URL(fileURLWithPath: machine.state + "/.\(LinuxBindingStore.name).new"))
        let error = #expect(throws: EnrolmentCommand.Problem.self) { try command.status() }
        #expect(error?.text.contains("is still working") == true)
        state = "inactive"
        #expect(throws: damaged) { try command.status() }
    }

    @Test("Enrolment status distinguishes a stopped timer, an observation failure and a refused upload")
    func reportingStatus() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        var command = statusCommand(machine, identity)
        for (unit, detail, expected) in [
            ("brewmdm-report.timer", "ActiveState=inactive", "start brewmdm-report.timer"),
            ("brewmdm-report.service", "ActiveState=failed\nResult=exit-code", "journalctl -u brewmdm-report.service"),
            ("brewmdm-agent.service", "ActiveState=failed\nResult=exit-code\nExecMainStatus=21", AgentOutcome.reportRefused.explanation),
            ("brewmdm-signer.service", "ActiveState=failed", "journalctl -u brewmdm-signer.service"),
        ] {
            command.manage = { arguments in
                #expect(arguments.first == "show")
                let answer = arguments.contains(unit) ? detail : "ActiveState=active"
                return (0, "LoadState=loaded\n" + answer + "\n")
            }
            let output = try command.status()
            #expect(output.hasPrefix(AgentOutcome.enrolled.explanation))
            #expect(output.contains(expected))
        }
    }

    @Test("A damaged or interrupted machine marker stops a copied enrolment before contacting the server")
    func copiedState() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        let command = statusCommand(machine, identity)
        let record = try Data(contentsOf: URL(fileURLWithPath: machine.binding))
        let marker = machine.state + "/machine-origin.v1"
        try Data("foreign".utf8).write(to: URL(fileURLWithPath: marker))
        try #require(chmod(marker, 0o600) == 0)
        let server = EnrolmentServer()
        #expect(try await machine.start(server) != .enrolled)
        #expect(throws: EnrolmentCommand.Problem.self) { try command.status() }
        try FileManager.default.moveItem(atPath: marker, toPath: machine.state + "/.machine-origin.v1.new")
        #expect(try await machine.start(server) != .enrolled)
        #expect(await server.requestCount == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: machine.binding)) == record)
    }

    @Test("Only an existing machine can reuse an enrolment. A legacy enrolment is reported without being adopted")
    func machineOrigin() async throws {
        var (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        let server = EnrolmentServer()
        let marker = machine.state + "/" + LinuxBindingStore.marker
        let bytes = try Data(contentsOf: URL(fileURLWithPath: marker))
        let saved = try JSONDecoder().decode(MachineOrigin.Marker.self, from: bytes)
        let record = try Data(contentsOf: URL(fileURLWithPath: machine.binding))
        let salt = Data(SHA256.hash(data: record))
        #expect(saved.binding == salt)
        #expect(saved.machine == Data(SHA256.hash(data: salt + Data("fixture".utf8))))
        #expect(saved.addresses == [Data(SHA256.hash(data: salt + Data("adapter".utf8)))])
        for origin in [MachineOrigin(machine: "copy", addresses: ["adapter"]), MachineOrigin(machine: "copy", addresses: ["other"]), nil] {
            machine.origin = origin
            #expect(try await machine.start(server) == .machineChanged)
            #expect(throws: EnrolmentCommand.Problem(text: AgentOutcome.machineChanged.explanation)) {
                try statusCommand(machine, identity).status()
            }
        }
        for addresses: Set<String> in [[], ["other"]] {
            machine.origin = MachineOrigin(machine: "fixture", addresses: addresses)
            #expect(try await machine.start(server) == .enrolled)
            let message = try statusCommand(machine, identity).status()
            #expect(message.contains("network addresses") && message.contains("Reporting continues"))
            #expect(!message.contains("other"))
        }
        machine.origin = MachineOrigin(machine: "fixture", addresses: ["adapter", "added"])
        #expect(try !statusCommand(machine, identity).status().contains("network addresses"))
        #expect(try await machine.start(server) == .enrolled)
        #expect(await server.requestCount == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: marker)) == bytes)
        try FileManager.default.removeItem(atPath: marker)
        #expect(try statusCommand(machine, identity).status().contains(LinuxBindingStore.legacyWarning))
        #expect(try await machine.start(server) == .enrolled)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    enum KeyChange: CaseIterable {
        case noPrivateKey, noPublicKey, shortPrivateKey, readable, linked, pipe, another, openDirectory, otherKey, empty, gone

        /// The signer starts with these. It uses, or makes, a key that the enrolment does not belong to.
        var leavesAnotherKey: Bool { [.otherKey, .empty, .gone].contains(self) }
    }

    @Test("The status finds the key files that the signer refuses", arguments: KeyChange.allCases)
    func checksTheKeyFiles(_ change: KeyChange) async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        let command = statusCommand(machine, identity)
        #expect(try command.status() == EnrolmentCommand.enrolledStatus)
        let privateKey = identity + "/" + EnrolmentCommand.privateKeyName
        let publicKey = identity + "/" + EnrolmentCommand.publicKeyName
        switch change {
        case .noPrivateKey: try #require(unlink(privateKey) == 0)
        case .noPublicKey: try #require(unlink(publicKey) == 0)
        case .shortPrivateKey: try #require(truncate(privateKey, 31) == 0)
        case .readable: try #require(chmod(privateKey, 0o640) == 0)
        case .linked: try #require(link(privateKey, machine.root + "/copy") == 0)
        case .pipe: try #require(unlink(privateKey) == 0 && mkfifo(privateKey, 0o600) == 0)
        case .another: try Data().write(to: URL(fileURLWithPath: identity + "/.device-key.v1.new"))
        case .openDirectory: try #require(chmod(identity, 0o755) == 0)
        case .otherKey:
            try #require(unlink(privateKey) == 0 && unlink(publicKey) == 0)
            _ = try keyStore(identity).open()
        case .empty: try #require(unlink(privateKey) == 0 && unlink(publicKey) == 0)
        case .gone: try FileManager.default.removeItem(atPath: identity)
        }

        let expected =
            change.leavesAnotherKey
            ? EnrolmentCommand.Problem(text: AgentOutcome.damagedEnrolment.explanation) : EnrolmentCommand.unusableKey
        #expect(throws: expected) { try command.status() }
        // The signer agrees.
        if !change.leavesAnotherKey {
            #expect(throws: SignerFailure.keyState) { _ = try keyStore(identity).open() }
        }
    }

    @Test("Preview reads the signed enrolment and fixed service files without a service start or a write")
    func previewCommand() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer())
        let authority = PreviewAuthority(device: device)
        var command = statusCommand(machine, identity)
        command.manage = { _ in
            Issue.record("Preview called systemctl")
            return (1, "")
        }
        command.previewFiles = PreviewFiles(root: machine.root, report: machine.root, clock: { Date(timeIntervalSince1970: TimeInterval(now)) })
        let service: uid_t = 65534
        command.store.owner = service
        let parent = machine.root + "/home/linuxbrew"
        let prefix = parent + "/.linuxbrew"
        try FileManager.default.createDirectory(atPath: prefix, withIntermediateDirectories: true)
        for file in [machine.binding, machine.state + "/" + LinuxBindingStore.marker, machine.state, prefix] { try #require(chown(file, service, gid_t.max) == 0) }
        let policy = machine.root + "/input"
        let bootstrap = command.settingsDirectory + "/policy-bootstrap.json"
        let snapshot = machine.root + "/" + LinuxReport.name
        try authority.policy().write(to: URL(fileURLWithPath: policy))
        try authority.bootstrap().write(to: URL(fileURLWithPath: bootstrap))
        try LinuxReportTests().homebrew(installed: "2.2.1", at: now).write(to: URL(fileURLWithPath: snapshot))
        try #require(chmod(snapshot, 0o640) == 0)
        command.tokenInput = open(policy, O_RDONLY)
        try #require(command.tokenInput >= 0)
        defer { close(command.tokenInput) }
        func files() throws -> [Data] {
            try [machine.binding, bootstrap, snapshot, policy].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        }
        let before = try files()
        #expect(command.run(["preview"]) == 0)
        #expect(try files() == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: prefix).isEmpty)
        #expect(command.run(["preview", "--apply"]) == 2)
        try #require(chmod(bootstrap, 0o666) == 0)
        try #require(lseek(command.tokenInput, 0, SEEK_SET) == 0)
        #expect(command.run(["preview"]) == 1)
        #expect(!command.previewFiles.ownsPrefix(service: 0))
        #expect(!command.previewFiles.ownsPrefix(service: service - 1))
        try #require(chmod(parent, 0o777) == 0)
        #expect(!command.previewFiles.ownsPrefix(service: service))
        try #require(chmod(parent, 0o755) == 0)
        try #require(rename(parent, parent + "-moved") == 0 && symlink(parent + "-moved", parent) == 0)
        #expect(!command.previewFiles.ownsPrefix(service: service))
    }

    @Test("status --ubuntu-updates inspects local switch, key and socket offline")
    func statusUbuntuUpdates() async throws {
        let (machine, identity) = try await enrolledMachine()
        defer { machine.remove() }
        let osRelease = machine.root + "/os-release"
        try Data("ID=ubuntu\nVERSION_ID=\"24.04\"\n".utf8).write(to: URL(fileURLWithPath: osRelease))
        var command = statusCommand(machine, identity)
        command.ubuntuOSReleasePath = osRelease
        command.ubuntuUpdaterSocketPath = machine.root + "/control.sock"
        command.ubuntuRebootRequiredPath = machine.root + "/reboot-required"
        #expect(command.run(["status", "--ubuntu-updates"]) == 0)
        #expect(command.run(["status", "--ubuntu-updates", "--extra"]) == 2)
    }

    /// An enrolled machine, with the key files that the signer itself makes.
    private func enrolledMachine() async throws -> (Machine, identity: String) {
        let identity = NSTemporaryDirectory() + "/brewmdm-identity-\(UUID().uuidString)"
        try #require(mkdir(identity, 0o700) == 0)
        let machine = try Machine(key: keyStore(identity).open().rawRepresentation)
        try #require(rename(identity, machine.root + "/identity") == 0)
        #expect(try await machine.start(EnrolmentServer(), request: testRequest) == .enrolled)
        return (machine, machine.root + "/identity")
    }

    private func keyStore(_ directory: String) -> SignerKeyStore {
        SignerKeyStore(directory: directory, isPersistent: { _ in true })
    }

    private func statusCommand(_ machine: Machine, _ identity: String) -> EnrolmentCommand {
        var command = EnrolmentCommand()
        command.settingsDirectory = machine.root + "/settings"
        command.store = machine.store
        command.identityDirectory = identity
        command.manage = { _ in (0, "ActiveState=inactive\n") }
        return command
    }
}
#endif
