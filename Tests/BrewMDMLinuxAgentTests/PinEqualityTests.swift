import BrewMDMLinuxAgent
import Foundation
import Testing

/// The Linux product selects an immutable agent-core release and keeps a direct
/// protocol pin. The two must name one protocol revision: the revision the core
/// was compiled against, the manifest's direct pin and the lock's protocol pin.
@Suite("Immutable core and direct protocol pin")
struct PinEqualityTests {
    private static let protocolLocation = "https://github.com/brewmdm/protocol.git"

    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("the core's compiled protocol revision is the product's direct pin in the manifest and the lock")
    func coreEmbedsTheDirectProtocolPin() throws {
        let manifestPin = try Self.manifestProtocolRevision()
        let lockPin = try Self.lockedProtocolRevision()

        #expect(manifestPin == lockPin)
        #expect(LinuxAgentCore.compiledProtocolRevision == manifestPin)
        #expect(LinuxAgentCore.compiledProtocolRevision == lockPin)
    }

    private static func manifestProtocolRevision() throws -> String {
        let manifest = try String(
            contentsOf: packageRoot.appendingPathComponent("Package.swift"),
            encoding: .utf8
        )
        let prefix = "let protocolRevision = \""
        let declarations = manifest.split(separator: "\n").filter { $0.hasPrefix(prefix) }
        try #require(declarations.count == 1, "Package.swift must declare protocolRevision exactly once")
        let revision = String(declarations[0].dropFirst(prefix.count).dropLast())
        try #require(declarations[0].hasSuffix("\""), "protocolRevision must be one quoted literal")
        try #require(isFullCommit(revision), "protocolRevision must be a full commit, not \(revision)")
        return revision
    }

    private static func lockedProtocolRevision() throws -> String {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Package.resolved"))
        let lock = try JSONDecoder().decode(Lock.self, from: data)
        let pins = lock.pins.filter { $0.identity == "protocol" && $0.location == protocolLocation }
        try #require(pins.count == 1, "Package.resolved must hold exactly one protocol pin at its original URL")
        let revision = pins[0].state.revision
        try #require(isFullCommit(revision), "the locked protocol revision must be a full commit")
        return revision
    }

    private static func isFullCommit(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    private struct Lock: Decodable {
        struct Pin: Decodable {
            struct State: Decodable {
                let revision: String
            }

            let identity: String
            let location: String
            let state: State
        }

        let pins: [Pin]
    }
}
