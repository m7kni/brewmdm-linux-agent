import BrewMDMLinuxAgent
import BrewMDMLinuxEnrolment
import Foundation

#if os(Linux)
import Glibc

// No command or operand from argv can reach the Homebrew subprocess.
let arguments = Array(CommandLine.arguments.dropFirst())
if let command = arguments.first, ["enrol", "status", "preview"].contains(command) {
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
let v2 = arguments == ["observe", "--format=v2"]
let list = arguments == ["formulae"] || arguments == ["formulae", "--outdated"]
guard arguments == ["observe"] || v2 || list else {
    FileHandle.standardError.write(Data(EnrolmentCommand.usage.utf8))
    exit(2)
}

do {
    let line = try FormulaService.withObservationLock { () throws -> Data in
        let line: Data
        if list {
            line = try LinuxHomebrewObservation.formulaList(outdatedOnly: arguments.last == "--outdated")
        } else if v2 {
            line = try LinuxHomebrewObservation.collectSnapshotLine()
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
