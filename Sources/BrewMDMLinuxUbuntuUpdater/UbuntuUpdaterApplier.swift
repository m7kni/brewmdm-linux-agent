#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

/// Structured output returned by `ubuntu-apply.py` (or a test double).
package struct UbuntuUpdateApplyReport: Equatable, Sendable {
    package var outcome: String
    package var refusalReason: String?
    package var rebootRequiredBefore: Bool?
    package var rebootRequiredAfter: Bool?
    package var dpkgExitCode: UInt64?
    package var packages: [UbuntuSecurityUpdatePackageOutcomeV1]

    package init(
        outcome: String,
        refusalReason: String? = nil,
        rebootRequiredBefore: Bool?,
        rebootRequiredAfter: Bool?,
        dpkgExitCode: UInt64? = nil,
        packages: [UbuntuSecurityUpdatePackageOutcomeV1]
    ) {
        self.outcome = outcome
        self.refusalReason = refusalReason
        self.rebootRequiredBefore = rebootRequiredBefore
        self.rebootRequiredAfter = rebootRequiredAfter
        self.dpkgExitCode = dpkgExitCode
        self.packages = packages
    }
}

/// Outcome of invoking the package applier.
package enum UbuntuUpdateApplyOutcome: Equatable, Sendable {
    case finished(UbuntuUpdateApplyReport)
    case abortedBeforeCommit(reason: String)
    case crashedAfterCommit(rebootRequiredBefore: Bool?)
}

/// Read-only dpkg observation used when finalizing `outcome-unknown` after a crash or timeout.
package struct UbuntuUpdateInspectOutcome: Equatable, Sendable {
    package struct ObservedPackage: Equatable, Sendable {
        package var version: String?
        package var installed: Bool

        package init(version: String?, installed: Bool) {
            self.version = version
            self.installed = installed
        }
    }

    package var rebootRequired: Bool?
    package var observed: [String: ObservedPackage]

    package init(rebootRequired: Bool?, observed: [String: ObservedPackage]) {
        self.rebootRequired = rebootRequired
        self.observed = observed
    }
}

/// Abstracts execution of `ubuntu-apply.py` so Swift unit tests can exercise crash recovery,
/// durable start ordering, and timeouts deterministically.
package protocol UbuntuUpdateApplying: Sendable {
    func apply(
        plan: UbuntuSecurityUpdatePayloadV1,
        onReadyToCommit: (_ rebootRequiredBefore: Bool?) throws -> Void
    ) -> UbuntuUpdateApplyOutcome

    func inspect(packages: [UbuntuSecurityUpdatePlanPackageV1]) -> UbuntuUpdateInspectOutcome
}

/// Production applier that spawns `/usr/bin/python3 -I /usr/lib/brewmdm/ubuntu-apply.py` with
/// a fixed environment, clean stdin JSON plan, and 900-second wall-clock timeout.
package struct PythonUbuntuUpdateApplier: UbuntuUpdateApplying {
    package static let defaultPythonPath = "/usr/bin/python3"
    package static let defaultScriptPath = "/usr/lib/brewmdm/ubuntu-apply.py"
    package static let fixedEnvironment: [String: String] = [
        "PATH": "/usr/sbin:/usr/bin:/sbin:/bin",
        "DEBIAN_FRONTEND": "noninteractive",
        "NEEDRESTART_MODE": "l",
        "APT_LISTCHANGES_FRONTEND": "none",
        "LC_ALL": "C.UTF-8",
        "LANG": "C.UTF-8",
    ]

    package var pythonPath: String
    package var scriptPath: String
    package var scriptOwner: uid_t
    package var timeoutSeconds: Int

    package init(
        pythonPath: String = Self.defaultPythonPath,
        scriptPath: String = Self.defaultScriptPath,
        scriptOwner: uid_t = 0,
        timeoutSeconds: Int = Int(UbuntuSecurityUpdateLimitsV1.executionTimeoutSeconds)
    ) {
        self.pythonPath = pythonPath
        self.scriptPath = scriptPath
        self.scriptOwner = scriptOwner
        self.timeoutSeconds = timeoutSeconds
    }

    private struct PlanInput: Encodable {
        let runId: String
        let indexExpiresAt: String
        let packages: [UbuntuSecurityUpdatePlanPackageV1]
    }

    private struct ReadyMessage: Decodable {
        let phase: String
        let rebootRequiredBefore: Bool?
    }

    private struct ResultMessage: Decodable {
        let phase: String
        let outcome: String
        let refusalReason: String?
        let rebootRequiredBefore: Bool?
        let rebootRequiredAfter: Bool?
        let dpkgExitCode: UInt64?
        let packages: [UbuntuSecurityUpdatePackageOutcomeV1]
    }

    private struct InspectEntry: Decodable {
        let version: String?
        let installed: Bool
    }

    private struct InspectMessage: Decodable {
        let phase: String
        let rebootRequired: Bool?
        let observed: [String: InspectEntry]
    }

    package func apply(
        plan: UbuntuSecurityUpdatePayloadV1,
        onReadyToCommit: (_ rebootRequiredBefore: Bool?) throws -> Void
    ) -> UbuntuUpdateApplyOutcome {
        guard scriptIsSafe() else {
            return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }
        let input = PlanInput(runId: plan.runId, indexExpiresAt: plan.indexExpiresAt, packages: plan.packages)
        guard let encodedPlan = try? UbuntuUpdaterFiles.canonicalEncode(input) else {
            return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonMalformed)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = ["-I", scriptPath]
        process.environment = Self.fixedEnvironment
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.standardError

        do {
            try process.run()
        } catch {
            return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var planLine = encodedPlan
        planLine.append(0x0A)
        guard writeAll(planLine, to: stdinPipe.fileHandleForWriting.fileDescriptor) else {
            terminateAndWait(process)
            return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
        }

        var committed = false
        var recordedRebootBefore: Bool?
        let readerFD = stdoutPipe.fileHandleForReading.fileDescriptor
        var buffered = Data()

        while let line = readLine(from: readerFD, buffer: &buffered, until: deadline) {
            if let ready = try? JSONDecoder().decode(ReadyMessage.self, from: line), ready.phase == "ready-to-commit" {
                recordedRebootBefore = ready.rebootRequiredBefore
                do {
                    try onReadyToCommit(recordedRebootBefore)
                } catch {
                    _ = writeAll(Data("{\"proceed\":false}\n".utf8), to: stdinPipe.fileHandleForWriting.fileDescriptor)
                    try? stdinPipe.fileHandleForWriting.close()
                    terminateAndWait(process)
                    return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
                }
                committed = true
                let proceedSent = writeAll(Data("{\"proceed\":true}\n".utf8), to: stdinPipe.fileHandleForWriting.fileDescriptor)
                try? stdinPipe.fileHandleForWriting.close()
                if !proceedSent {
                    terminateAndWait(process)
                    return .crashedAfterCommit(rebootRequiredBefore: recordedRebootBefore)
                }
                continue
            }

            if let message = try? JSONDecoder().decode(ResultMessage.self, from: line), message.phase == "result" {
                try? stdinPipe.fileHandleForWriting.close()
                waitForExit(process, until: deadline)
                return .finished(
                    UbuntuUpdateApplyReport(
                        outcome: message.outcome,
                        refusalReason: message.refusalReason,
                        rebootRequiredBefore: message.rebootRequiredBefore,
                        rebootRequiredAfter: message.rebootRequiredAfter,
                        dpkgExitCode: message.dpkgExitCode,
                        packages: message.packages
                    )
                )
            }
            break
        }

        try? stdinPipe.fileHandleForWriting.close()
        terminateAndWait(process)
        if committed {
            return .crashedAfterCommit(rebootRequiredBefore: recordedRebootBefore)
        }
        return .abortedBeforeCommit(reason: UbuntuSecurityUpdateVocabularyV1.refusalReasonStateDamaged)
    }

    package func inspect(packages: [UbuntuSecurityUpdatePlanPackageV1]) -> UbuntuUpdateInspectOutcome {
        let fallbackReboot = UbuntuUpdaterFiles.readRebootRequired()
        guard scriptIsSafe() else {
            return UbuntuUpdateInspectOutcome(rebootRequired: fallbackReboot, observed: [:])
        }
        let input = PlanInput(
            runId: "00000000-0000-0000-0000-000000000000",
            indexExpiresAt: "1970-01-01T00:00:00Z",
            packages: packages
        )
        guard let encoded = try? UbuntuUpdaterFiles.canonicalEncode(input) else {
            return UbuntuUpdateInspectOutcome(rebootRequired: fallbackReboot, observed: [:])
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonPath)
        process.arguments = ["-I", scriptPath, "--inspect-only"]
        process.environment = Self.fixedEnvironment
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return UbuntuUpdateInspectOutcome(rebootRequired: fallbackReboot, observed: [:])
        }

        var line = encoded
        line.append(0x0A)
        _ = writeAll(line, to: stdinPipe.fileHandleForWriting.fileDescriptor)
        try? stdinPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(30)
        var buffered = Data()
        let response = readLine(
            from: stdoutPipe.fileHandleForReading.fileDescriptor, buffer: &buffered, until: deadline)
        waitForExit(process, until: deadline)
        guard let response,
            let decoded = try? JSONDecoder().decode(InspectMessage.self, from: response),
            decoded.phase == "inspect"
        else {
            return UbuntuUpdateInspectOutcome(rebootRequired: fallbackReboot, observed: [:])
        }
        let mapped = decoded.observed.mapValues {
            UbuntuUpdateInspectOutcome.ObservedPackage(version: $0.version, installed: $0.installed)
        }
        return UbuntuUpdateInspectOutcome(rebootRequired: decoded.rebootRequired, observed: mapped)
    }

    private func scriptIsSafe() -> Bool {
        var info = stat()
        guard lstat(scriptPath, &info) == 0,
            info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            info.st_uid == scriptOwner,
            info.st_nlink == 1,
            info.st_mode & 0o7077 == 0
        else { return false }
        return true
    }

    private func writeAll(_ bytes: Data, to descriptor: Int32) -> Bool {
        var remaining = [UInt8](bytes)
        while !remaining.isEmpty {
            let written = Glibc.write(descriptor, remaining, remaining.count)
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            remaining.removeFirst(written)
        }
        return true
    }

    private func readLine(from descriptor: Int32, buffer: inout Data, until deadline: Date) -> Data? {
        let maxLineBytes = Int(UbuntuSecurityUpdateLimitsV1.resultBytes) + 64 * 1024
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            if buffer.count > maxLineBytes { return nil }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(min(max(remaining * 1000, 1), 1000))
            let ready = poll(&entry, 1, waitMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 { continue }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = Glibc.read(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 {
                guard !buffer.isEmpty else { return nil }
                let rest = buffer
                buffer.removeAll()
                return rest
            }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }

    private func waitForExit(_ process: Process, until deadline: Date) {
        while process.isRunning && deadline.timeIntervalSinceNow > 0 {
            usleep(20_000)
        }
        if process.isRunning {
            terminateAndWait(process)
        } else {
            process.waitUntilExit()
        }
    }

    private func terminateAndWait(_ process: Process) {
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGTERM)
            let grace = Date().addingTimeInterval(2)
            while process.isRunning && grace.timeIntervalSinceNow > 0 {
                usleep(20_000)
            }
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
    }
}
#endif
