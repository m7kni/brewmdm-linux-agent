#if os(Linux)
import Foundation
import Testing

@Test("the built CLI refuses a caller-supplied command without printing inventory")
func observeRejectsExtraArguments() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        .deletingLastPathComponent().appendingPathComponent("brewmdm")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path), "SwiftPM must build brewmdm")

    let stdout = Pipe()
    let process = Process()
    process.executableURL = executable
    process.arguments = ["observe", "install", "tree"]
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
#endif
