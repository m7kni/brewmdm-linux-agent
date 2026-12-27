import BrewMDMLinuxAgent
import BrewMDMLinuxEnrolment
import Foundation

#if os(Linux)
import Glibc

// No command or operand from argv can reach the Homebrew subprocess.
let arguments = Array(CommandLine.arguments.dropFirst())
if let command = arguments.first, ["enrol", "status", "preview", "locks"].contains(command) {
    exit(EnrolmentCommand().run(arguments))
}
if arguments == ["formula-service"] || arguments == ["inspection-service"] {
    do {
        try FormulaService.run(observer: arguments == ["inspection-service"], collect: LinuxHomebrewObservation.collectSnapshotLine)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("The service isolation or socket check failed. Check the packaged unit and Homebrew ownership.\n".utf8))
        exit(1)
    }
}
let observeFlags = Array(arguments.dropFirst())
let validObserveFlags: Set<String> = ["--format=v2", "--timings"]
let validObserve =
    arguments.first == "observe"
    && observeFlags.allSatisfy { validObserveFlags.contains($0) }
    && Set(observeFlags).count == observeFlags.count
let v2 = validObserve && observeFlags.contains("--format=v2")
let emitTimings = validObserve && observeFlags.contains("--timings")
let list = arguments == ["formulae"] || arguments == ["formulae", "--outdated"]
guard validObserve || list else {
    FileHandle.standardError.write(Data(EnrolmentCommand.usage.utf8))
    exit(2)
}

let writeTimingLine: (LinuxHomebrewObservation.ObservationTimings) -> Void = { timings in
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if var encoded = try? encoder.encode(timings) {
        encoded.append(0x0A)
        FileHandle.standardError.write(encoded)
    }
}

do {
    let line = try FormulaService.withObservationLock { () throws -> Data in
        let line: Data
        if list {
            line = try LinuxHomebrewObservation.formulaList(outdatedOnly: arguments.last == "--outdated")
        } else if v2 && emitTimings {
            line = try LinuxHomebrewObservation.collectSnapshotLineTimed(onTimings: writeTimingLine)
        } else if v2 {
            line = try LinuxHomebrewObservation.collectSnapshotLine()
        } else if emitTimings {
            let snapshot = try LinuxHomebrewObservation.collectTimed(onTimings: writeTimingLine)
            line = try LinuxHomebrewObservation.encodeLine(snapshot)
        } else {
            let snapshot = try LinuxHomebrewObservation.collect()
            line = try LinuxHomebrewObservation.encodeLine(snapshot)
        }
        return line
    }
    try FileHandle.standardOutput.write(contentsOf: line)
} catch {
    let message = "unavailable: \(error)\n"
    FileHandle.standardError.write(Data(message.utf8))
    exit(1)
}
#else
import Darwin

FileHandle.standardError.write(Data("unavailable: brewmdm observe requires Linux\n".utf8))
exit(1)
#endif
