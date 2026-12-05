import BrewMDMLinuxAgent
import Foundation

#if os(Linux)
import Glibc

// No command or operand from argv can reach the Homebrew subprocess.
let arguments = Array(CommandLine.arguments.dropFirst())
let v2 = arguments == ["observe", "--format=v2"]
guard arguments == ["observe"] || v2 else {
    FileHandle.standardError.write(Data("Usage: brewmdm observe\n".utf8))
    exit(2)
}

do {
    let line: Data
    if v2 {
        line = try LinuxHomebrewObservation.collectSnapshotLine()
    } else {
        let snapshot = try LinuxHomebrewObservation.collect()
        line = try LinuxHomebrewObservation.encodeLine(snapshot)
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
