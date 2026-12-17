#if os(Linux)
@testable import BrewMDMLinuxAgent
import BrewMDMProtocol
import Foundation
import Testing

private typealias Reporter = LinuxAgentCore.InventoryReporter

@Test("Linux observations retain their original contents and device on reconnect")
func retainsLinuxInventoryAfterLostReply() async throws {
    let deviceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, 1))
    let first = try snapshot(0, installed: "2.2.1")
    let second = try snapshot(60, installed: "2.2.2")
    let newer = try snapshot(120, installed: "2.2.3")
    let sink = InventoryFixture(dropReplyFor: second)
    let reporter = Reporter(enrolledDeviceID: deviceID) { id, body in
        try await sink.deliver(deviceID: id, body: body)
    }

    let initial = try await reporter.submit(first)
    #expect(initial == .committed)
    await #expect(throws: InventoryFixture.Disconnected.self) {
        try await reporter.submit(second)
    }
    await #expect(throws: Reporter.SubmissionError.observationPending) {
        try await reporter.submit(newer)
    }
    let retry = try await reporter.retryPending()
    #expect(retry == .replayed)
    let pending = try await reporter.retryPending()
    #expect(pending == nil)

    let attempts = await sink.attempts
    #expect(attempts.map(\.deviceID) == [deviceID, deviceID, deviceID])
    #expect(attempts.map(\.body) == [first, second, second])
    let retained = await sink.retained
    #expect(
        retained == [
            deviceID: [
                "1970-01-01T00:00:00.000Z": first,
                "1970-01-01T00:01:00.000Z": second,
            ]
        ])
    let history = try #require(retained[deviceID])
    let snapshots = try history.keys.sorted().map { key in
        try HomebrewInventoryConformance.decodeSnapshotV2(from: #require(history[key]))
    }
    #expect(snapshots.map { $0.content.installed.formulae.map(\.identity.token) } == [["tree"], ["tree"]])
    #expect(
        snapshots.map { $0.content.installed.formulae.flatMap(\.installed).map(\.version) }
            == [["2.2.1"], ["2.2.2"]])
    #expect(snapshots.map { $0.content.outdated.formulae.map(\.currentVersion) } == [["2.2.4"], ["2.2.4"]])
}

private func snapshot(_ seconds: TimeInterval, installed: String) throws -> Data {
    try LinuxHomebrewObservation.collectSnapshot(at: Date(timeIntervalSince1970: seconds), receiptTap: { _, _, _ in "homebrew/core" }, run: { probe in
        switch probe {
        case .version: Data("Homebrew 4.6.0\n".utf8)
        case .installed, .catalogue:
            Data(
                #"""
                {"formulae":[{"name":"tree","tap":"homebrew/core",
                  "installed":[{"version":"\#(installed)","installed_on_request":true}],
                  "linked_keg":"\#(installed)","keg_only":false,"pinned":false,"outdated":true}],
                  "casks":[]}
                """#.utf8)
        case .formulaNames: Data("tree\n".utf8)
        case .cellar: Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
        case .outdated:
            Data(
                #"""
                {"formulae":[{"name":"tree","installed_versions":["\#(installed)"],"current_version":"2.2.4","pinned":false,"pinned_version":null}],"casks":[]}
                """#.utf8)
        }
    })
}

/// Fixture for the device and collection-time replay key. It is not a control-plane test.
private actor InventoryFixture {
    struct Disconnected: Error {}
    struct Attempt: Sendable {
        let deviceID: UUID
        let body: Data
    }

    private let dropReplyFor: Data
    private(set) var attempts: [Attempt] = []
    private(set) var retained: [UUID: [String: Data]] = [:]

    init(dropReplyFor: Data) {
        self.dropReplyFor = dropReplyFor
    }

    func deliver(deviceID: UUID, body: Data) throws -> Reporter.Delivery {
        attempts.append(Attempt(deviceID: deviceID, body: body))
        let observation = try HomebrewInventoryConformance.decodeSnapshotV2(from: body)
        let key = observation.collectedAt
        if let previous = retained[deviceID]?[key] {
            return previous == body ? .replayed : .refused
        }
        retained[deviceID, default: [:]][key] = body
        if body == dropReplyFor { throw Disconnected() }
        return .committed
    }
}
#endif
