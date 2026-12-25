#if os(Linux)
import Foundation
import Testing

@Test("the built CLI refuses invalid flags and caller-supplied commands without printing inventory")
func observeRejectsExtraArguments() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        .deletingLastPathComponent().appendingPathComponent("brewmdm")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path), "SwiftPM must build brewmdm")

    for invalidArguments in [["observe", "install", "tree"], ["observe", "--timings", "--timings"], ["observe", "--unknown"]] {
        let stdout = Pipe()
        let process = Process()
        process.executableURL = executable
        process.arguments = invalidArguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try stdout.fileHandleForReading.readToEnd()
        process.waitUntilExit()

        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 2)
        #expect(output?.isEmpty ?? true)
    }
}
#endif
