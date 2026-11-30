import BrewMDMLinuxAgent
import Foundation

#if os(Linux)
import Glibc

// No command or operand from argv can reach the Homebrew subprocess.
guard CommandLine.arguments.dropFirst().elementsEqual(["observe"]) else {
    FileHandle.standardError.write(Data("Usage: brewmdm observe\n".utf8))
    exit(2)
}

do {
    let snapshot = try LinuxHomebrewObservation.collect()
    try FileHandle.standardOutput.write(contentsOf: LinuxHomebrewObservation.encodeLine(snapshot))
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
