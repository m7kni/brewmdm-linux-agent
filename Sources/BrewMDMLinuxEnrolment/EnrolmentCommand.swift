#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import Foundation
import Glibc

/// Root runs the enrolment, status and policy preview commands.
///
/// The service enrols, because only it may use the device key. `status` reads what is stored and starts
/// nothing: a start of the service of an enrolled device sends a report.
package struct EnrolmentCommand {
    package static let usage = """
        Usage: brewmdm observe
               brewmdm formulae [--outdated]
               brewmdm enrol --server URL [--name NAME] [--token-file FILE]
               brewmdm status [--formula-operations | --ubuntu-updates]
               brewmdm preview < effective-policy.json
               brewmdm locks < version-lock.json

        """
    private static let unit = "brewmdm-agent.service"
    private static let tokenFileLimit = 1024
    private static let lockName = "lock"
    /// The signer's two files, which hold the halves of the device key.
    static let publicKeyName = "device-key.public.v1"
    static let privateKeyName = "device-key.v1"
    private static let publicPointBytes = 65
    private static let privateKeyBytes = 32

    /// The status of an enrolled device, with what the command cannot know.
    static let enrolledStatus = """
        \(AgentOutcome.enrolled.explanation)
        This local check cannot confirm server access or distinguish a copy with the same machine ID. Enrol copies separately.
        """
    static let unusableKey = Problem(
        text: "This device has an enrolment, but the files of its device key are missing or changed, so the key service cannot start "
            + "with them. See journalctl -u brewmdm-signer.service and \"The device key signer\" in the package guide.")

    private static let endedStates: Set = ["inactive", "failed"]
    private static let stillWorking = Problem(
        text: "The agent service is still working. Wait for it to end, then check brewmdm status.")

    /// Something to tell the administrator, with the exit status that goes with it.
    struct Problem: Error, Equatable {
        var text: String
        var status: Int32 = 1
        static let usage = Problem(text: EnrolmentCommand.usage, status: 2)
    }

    var settingsDirectory = AgentSettings.directory
    var requestDirectory = EnrolmentRequest.directory
    /// The daemon's account owns the enrolment.
    var store = LinuxBindingStore(owner: getpwnam("brewmdm")?.pointee.pw_uid ?? uid_t.max)
    var identityDirectory = "/var/lib/brewmdm-identity"
    var ubuntuUpdaterSocketPath = UbuntuUpdateFraming.socketPath
    var ubuntuOSReleasePath = "/etc/os-release"
    var ubuntuRebootRequiredPath = "/run/reboot-required"
    var tokenInput: Int32 = STDIN_FILENO
    var previewFiles = PreviewFiles()
    /// Runs the service manager's tool and returns its exit status and output.
    var manage: ([String]) -> (status: Int32, output: String) = EnrolmentCommand.systemctl

    package init() {}

    /// Returns the exit status.
    package func run(_ arguments: [String]) -> Int32 {
        do {
            let text: String
            if arguments == ["status"] {
                text = try status()
            } else if arguments == ["status", "--formula-operations"] {
                guard geteuid() == 0 else { throw Problem(text: "Run this command as root.") }
                if let problem = FormulaArchive.problem() {
                    text = problem
                } else if !FormulaRuntime.released {
                    text = "Formula operations are disabled in this build."
                } else if FormulaRuntime.enabled(in: settingsDirectory) {
                    text = "New formula operations are allowed locally. Each report checks the policy and services."
                } else {
                    text = "New formula operations are disabled locally. Pending results can still be reported."
                }
            } else if arguments == ["status", "--ubuntu-updates"] {
                guard geteuid() == 0 else { throw Problem(text: "Run this command as root.") }
                let loader = UbuntuUpdaterTrustLoader(
                    settingsDirectory: settingsDirectory,
                    identityDirectory: identityDirectory,
                    enrolmentDirectory: store.directory,
                    osReleasePath: ubuntuOSReleasePath,
                    rootOwner: 0,
                    daemonOwner: store.owner == uid_t.max ? nil : store.owner
                )
                let inspector = UbuntuUpdaterHostInspector(
                    trustLoader: loader,
                    socketPath: ubuntuUpdaterSocketPath,
                    rebootRequiredPath: ubuntuRebootRequiredPath
                )
                text = inspector.render(socketState: serviceState("brewmdm-ubuntu-updater.socket"))
            } else if arguments == ["locks"] {
                guard isatty(tokenInput) == 0, let bytes = SignerFiles.read(tokenInput, limit: Int(VersionLockVisibilityLimitsV1.manifestIngressBytes)) else {
                    throw Problem(text: "Supply one bounded canonical lock manifest on standard input.")
                }
                text = try LinuxLockPreview.render(bytes, assignment: nil)
            } else if arguments == ["preview"] {
                text = try preview()
            } else if arguments.first == "enrol" {
                text = try enrol(Array(arguments.dropFirst()))
            } else {
                throw Problem.usage
            }
            FileHandle.standardOutput.write(Data("\(text)\n".utf8))
            return 0
        } catch {
            let problem = error as? Problem ?? Problem(text: "It failed.")
            FileHandle.standardError.write(Data((problem.text.hasSuffix("\n") ? problem.text : problem.text + "\n").utf8))
            return problem.status
        }
    }

    func status() throws -> String {
        guard geteuid() == 0 else { throw Problem(text: "Run this command as root.") }
        guard !store.isEmpty else { throw Problem(text: AgentOutcome.notEnrolled.explanation) }
        // Asked first, so that an enrolment which is being stored now is not taken for a damaged one.
        let state = serviceState()
        guard !hasUnusableKey() else { throw Self.unusableKey }
        var lines = [Self.enrolledStatus]
        do {
            _ = try checkEnrolment { lines.append($0) }
        } catch {
            guard error == .damagedEnrolment, let state, !Self.endedStates.contains(state) else {
                throw Problem(text: error.explanation)
            }
            throw Self.stillWorking
        }
        for unit in ["brewmdm-report.timer", LinuxReport.service, "brewmdm-signer.service", Self.unit] {
            if let warning = reportingWarning(unit, agentState: state) { lines.append(warning) }
        }
        return lines.joined(separator: "\n")
    }

    /// A successful oneshot is normally inactive. Only the timer must stay active.
    private func reportingWarning(_ unit: String, agentState: String?) -> String? {
        let answer = manage(["show", unit, "--property=LoadState,ActiveState,ConditionResult,ConditionTimestampMonotonic"])
        guard answer.status == 0 else { return "Could not check \(unit). Check systemctl status \(unit)." }
        let fields = answer.output.split(separator: "\n")
        if fields.contains("LoadState=masked") { return "\(unit) is masked. Check with your administrator before unmasking it." }
        if fields.contains("LoadState=not-found") { return "\(unit) is missing. Check the installed package." }
        if unit == Self.unit, fields.contains("ActiveState=failed"), let failure = serviceFailure() {
            return "Last agent failure: " + failure.explanation
        }
        if unit == LinuxReport.service, agentState == "inactive", fields.contains("ActiveState=failed") {
            return "The last observation failed. See journalctl -u brewmdm-report.service and the system audit log."
        }
        guard fields.contains("LoadState=loaded") else { return nil }
        if unit == "brewmdm-report.timer" {
            return fields.contains("ActiveState=active") ? nil : "Scheduled reporting is stopped. To resume, run sudo systemctl start brewmdm-report.timer."
        }
        if fields.contains("ConditionResult=no"), !fields.contains("ConditionTimestampMonotonic=0") {
            return "\(unit) was skipped. Check systemctl status \(unit) and the system audit log."
        }
        guard fields.contains("ActiveState=failed") else { return nil }
        return "\(unit) failed. Check journalctl -u \(unit) and the system audit log."
    }

    /// Whether the signer would refuse its files for a reason that shows without opening them. The private
    /// half is not opened, so a right-looking file with wrong content is not found here.
    private func hasUnusableKey() -> Bool {
        let directory = AgentFiles.openDirectory(identityDirectory)
        // Without files the signer makes a new key. The enrolment does not belong to that one, which is
        // for the check of the enrolment to say.
        guard directory >= 0 else { return errno != ENOENT }
        defer { close(directory) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: identityDirectory) else { return true }
        if names.isEmpty { return false }
        var status = stat()
        guard Set(names) == [Self.publicKeyName, Self.privateKeyName], fstat(directory, &status) == 0, status.st_uid == 0,
            status.st_mode & 0o7777 == 0o700
        else { return true }
        let mode = mode_t(S_IFREG) | 0o600
        return [(Self.publicKeyName, Self.publicPointBytes), (Self.privateKeyName, Self.privateKeyBytes)].contains { name, size in
            var file = stat()
            return fstatat(directory, name, &file, AT_SYMLINK_NOFOLLOW) != 0 || file.st_mode != mode
                || file.st_uid != 0 || file.st_nlink != 1 || file.st_size != size
        }
    }

    /// The same check as the daemon's, against the public key that the signer keeps.
    private func checkEnrolment(warning: (String) -> Void = { _ in }) throws(AgentOutcome) -> DeviceEnrollmentBindingV5 {
        guard let record = try store.read(warning: warning) else { throw .notEnrolled }
        guard let settings = try AgentInputs(settingsDirectory: settingsDirectory).readSettings() else { throw .unusableSettings }
        let origin = try settings.origin()
        let directory = AgentFiles.openDirectory(identityDirectory)
        guard directory >= 0 else { throw .damagedEnrolment }
        defer { close(directory) }
        guard
            let publicPoint = try? AgentFiles.read(
                Self.publicKeyName, in: directory, owner: 0, forbidden: 0o7177, limit: Self.publicPointBytes)
        else { throw .damagedEnrolment }
        return try LinuxEnrolment.open(record, publicPoint: publicPoint, origin: origin)
    }

    func preview() throws -> String {
        guard geteuid() == 0 else { throw Problem(text: "Run this command as root.") }
        guard isatty(tokenInput) == 0,
            let policy = SignerFiles.read(tokenInput, limit: EffectivePolicyV2Generated.outerIngressBytes), !policy.isEmpty
        else { throw Problem(text: "Supply one signed effective policy on standard input within the protocol size limit.") }
        guard !hasUnusableKey() else { throw Self.unusableKey }
        let device: DeviceEnrollmentBindingV5
        do { device = try checkEnrolment() } catch { throw Problem(text: error.explanation) }
        return try previewFiles.compare(policy, device: device, settings: settingsDirectory, service: store.owner)
    }

    func enrol(_ arguments: [String]) throws -> String {
        var options = [String: String]()
        var remaining = arguments[...]
        while let option = remaining.popFirst() {
            guard ["--server", "--name", "--token-file"].contains(option), options[option] == nil,
                let value = remaining.popFirst()
            else { throw Problem.usage }
            options[option] = value
        }
        guard let server = options["--server"] else { throw Problem.usage }
        guard geteuid() == 0 else { throw Problem(text: "Run this command as root.") }
        // Held until the request is cleared, so that the settings always belong to the enrolment that runs.
        let lock = try takeLock()
        defer { close(lock) }
        guard store.isEmpty else {
            throw Problem(text: "This device already has an enrolment. Check it with brewmdm status.")
        }
        let settings = AgentSettings(server: server)
        do { _ = try settings.origin() } catch { throw Problem(text: error.explanation) }
        guard let name = options["--name"] ?? Self.hostName() else {
            throw Problem(text: "This machine has no usable host name. Give the device a name with --name.")
        }
        let request = EnrolmentRequest(token: try readToken(options["--token-file"]), deviceName: name)

        // A command that was killed leaves its service running, with the settings it read when it started.
        guard let state = serviceState() else {
            throw Problem(
                text: "The state of the agent service is unknown, so no enrolment was started. See systemctl status \(Self.unit).")
        }
        guard Self.endedStates.contains(state) else { throw Self.stillWorking }
        if state == "failed", manage(["reset-failed", Self.unit]).status != 0 {
            throw Problem(text: "The agent failure could not be cleared. See systemctl status \(Self.unit). No enrolment was started.")
        }
        try write(settings, as: AgentSettings.name, in: settingsDirectory, directoryMode: 0o755, mode: 0o644)
        // An interruption here would not stop the service. It would only leave the token in its file.
        for number in [SIGINT, SIGTERM, SIGHUP] { signal(number, SIG_IGN) }
        let text: String
        do {
            try write(request, as: EnrolmentRequest.name, in: requestDirectory, directoryMode: 0o700, mode: 0o600)
            text = try startService()
        } catch {
            try clearRequest()
            throw error
        }
        try clearRequest()
        guard manage(["start", "--no-block", LinuxReport.service]).status == 0 else {
            return text + "\nThe first report could not be queued. Check systemctl status brewmdm-report.timer."
        }
        return text
    }

    /// Lets one enrolment run on this machine. The kernel frees the lock when the command ends, however it
    /// ends, and no program that the command starts inherits it. The file itself means nothing.
    private func takeLock() throws -> Int32 {
        let problem = Problem(text: "\(requestDirectory)/\(Self.lockName) cannot be used.")
        guard let directory = Self.openDirectory(requestDirectory, mode: 0o700) else { throw problem }
        defer { close(directory) }
        let descriptor = openat(directory, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw problem }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let isHeld = errno == EWOULDBLOCK
            close(descriptor)
            throw isHeld ? Problem(text: "Another enrolment is running on this machine. This command changed nothing.") : problem
        }
        return descriptor
    }

    /// The token is never an argument, because every account can read those.
    private func readToken(_ path: String?) throws -> String {
        let descriptor = path.map { open($0, O_RDONLY | O_CLOEXEC) } ?? tokenInput
        guard descriptor >= 0 else { throw Problem(text: "The token file cannot be read.") }
        defer { if path != nil { close(descriptor) } }
        guard isatty(descriptor) == 0 else {
            throw Problem(text: "Give the enrolment token with --token-file, or on standard input from a file or another command.")
        }
        guard let bytes = SignerFiles.read(descriptor, limit: Self.tokenFileLimit),
            let token = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
            EnrolmentRequest.tokenBytes(token) != nil
        else { throw Problem(text: "That is not an enrolment token. Copy the whole token from the console.") }
        return token
    }

    private func write(
        _ value: some Encodable, as name: String, in path: String, directoryMode: mode_t, mode: mode_t
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try writeBytes(try encoder.encode(value), as: name, in: path, directoryMode: directoryMode, mode: mode)
    }

    private func writeBytes(_ bytes: Data, as name: String, in path: String, directoryMode: mode_t, mode: mode_t) throws {
        let problem = Problem(text: "\(path)/\(name) cannot be written.")
        guard let directory = Self.openDirectory(path, mode: directoryMode) else { throw problem }
        defer { close(directory) }
        guard AgentFiles.publish(bytes, as: name, in: directory, mode: mode, replacing: true) else { throw problem }
    }

    /// Makes the directory if there is none.
    private static func openDirectory(_ path: String, mode: mode_t) -> Int32? {
        if mkdir(path, mode) == 0 {
            // The mask of root's shell must not decide who can read the settings.
            guard chmod(path, mode) == 0 else { return nil }
        } else {
            guard errno == EEXIST else { return nil }
        }
        let directory = AgentFiles.openDirectory(path)
        return directory >= 0 ? directory : nil
    }

    /// The file stays, empty, because the service opens it at every start.
    private func clearRequest() throws {
        do {
            try writeBytes(Data(), as: EnrolmentRequest.name, in: requestDirectory, directoryMode: 0o700, mode: 0o600)
        } catch {
            // Replacement can fail on a full filesystem. Remove both possible copies of the token.
            let directory = AgentFiles.openDirectory(requestDirectory)
            if directory >= 0 {
                defer { close(directory) }
                for name in [EnrolmentRequest.name, AgentFiles.temporaryName(EnrolmentRequest.name)] {
                    _ = unlinkat(directory, name, 0)
                }
            }
            throw Problem(
                text: "Could not reset \(requestDirectory)/request.json. Check for a remaining token in request.json or .request.json.new. "
                    + "Restore the empty request file with systemd-tmpfiles --create brewmdm.conf and check brewmdm status.")
        }
    }

    /// Nil when the service manager gives no answer.
    private func serviceState(_ unit: String = Self.unit) -> String? {
        let name = "ActiveState="
        let answer = manage(["show", unit, "--property=ActiveState"])
        let line = answer.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard answer.status == 0, line.hasPrefix(name), line != name else { return nil }
        return String(line.dropFirst(name.count))
    }

    private func serviceFailure() -> AgentOutcome? {
        let answer = manage(["show", Self.unit, "--property=Result", "--property=ExecMainStatus"])
        guard answer.status == 0 else { return nil }
        let properties = answer.output.split(separator: "\n")
        let status = properties.first { $0.hasPrefix("ExecMainStatus=") }.flatMap { Int32($0.dropFirst(15)) }
        guard properties.contains("Result=exit-code"), let status, status != 0 else { return nil }
        return AgentOutcome(rawValue: status)
    }

    private func startService() throws -> String {
        if manage(["start", Self.unit]).status == 0 {
            // A skipped unit can return success without running the daemon.
            guard let record = try? store.read(), !record.isEmpty else {
                throw Problem(text: "No stored enrolment could be confirmed. See journalctl -u brewmdm-agent.service and check brewmdm status.")
            }
            return AgentOutcome.enrolled.explanation
        }
        guard let outcome = serviceFailure() else {
            throw Problem(text: "The agent service did not run or its result is unknown. See journalctl -u brewmdm-agent.service -u brewmdm-signer.service.")
        }
        throw Problem(text: outcome.explanation)
    }

    private static func hostName() -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        let name = String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        return name?.isEmpty == false ? name : nil
    }

    private static func systemctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/systemctl")
        process.arguments = arguments
        // Without this, systemctl would load the private libraries of this package.
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C.UTF-8"]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            return (process.terminationStatus, String(bytes: bytes, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }
}
#endif
