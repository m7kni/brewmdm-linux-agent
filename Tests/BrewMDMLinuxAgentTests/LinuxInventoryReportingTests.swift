import BrewMDMLinuxAgent
import Foundation
import Testing

@Suite("Linux Homebrew inventory reporting")
struct LinuxInventoryReportingTests {
    private let deviceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, 1))
    private let firstTime = "2026-01-01T00:00:00.000Z"
    private let secondTime = "2026-01-01T00:01:00.000Z"

    @Test func firstUploadContainsTheObservedFormulaAndTime() async throws {
        let server = InventoryFixture()
        let reporter = makeReporter(server)
        let body = try snapshot(at: firstTime)

        let delivery = try await reporter.submit(body)
        #expect(delivery == .committed)

        let stored = await server.observations
        let accepted = try #require(stored[deviceID]?[firstTime])
        let snapshot = try #require(JSONSerialization.jsonObject(with: accepted) as? [String: Any])
        let content = try #require(snapshot["content"] as? [String: Any])
        let installed = try #require(content["installed"] as? [String: Any])
        let formulae = try #require(installed["formulae"] as? [[String: Any]])
        let formula = try #require(formulae.first)
        #expect(formula["identity"] as? [String: String] == [
            "kind": "formula", "tap": "homebrew/core", "token": "lua",
        ])
        let versions = try #require(formula["installed"] as? [[String: Any]])
        #expect(versions.compactMap { $0["version"] as? String } == ["5.5.0"])
        #expect(snapshot["collectedAt"] as? String == firstTime)
        #expect(snapshot["deviceId"] == nil)
        #expect(snapshot["platform"] == nil)
        #expect(snapshot["homebrewPrefix"] == nil)
    }

    @Test func reconnectAfterLostAcknowledgementReplaysTheSameBytesForTheSameDevice() async throws {
        let server = InventoryFixture(loseAcknowledgementFor: secondTime)
        let reporter = makeReporter(server)
        let first = try snapshot(at: firstTime)
        let second = try snapshot(at: secondTime)

        let firstDelivery = try await reporter.submit(first)
        #expect(firstDelivery == .committed)
        await #expect(throws: InventoryFixture.Failure.disconnected) {
            try await reporter.submit(second)
        }
        await #expect(throws: LinuxInventoryReporter.SubmissionError.observationPending) {
            try await reporter.submit(first)
        }
        let afterReconnect = try await reporter.retryPending()
        #expect(afterReconnect == .replayed)
        let noPending = try await reporter.retryPending()
        #expect(noPending == nil)

        let stored = await server.observations
        #expect(stored == [deviceID: [firstTime: first, secondTime: second]])
        let requests = await server.requests
        #expect(requests.map(\.deviceID) == [deviceID, deviceID, deviceID])
        #expect(requests.map(\.body) == [first, second, second])
    }

    @Test func mismatchedDigestIsNotSent() async throws {
        let server = InventoryFixture()
        let reporter = makeReporter(server)
        let valid = try snapshot(at: firstTime)
        var changed = try #require(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        changed["contentHash"] = String(repeating: "A", count: 43)
        let tampered = try JSONSerialization.data(withJSONObject: changed)
        await #expect(throws: (any Error).self) {
            try await reporter.submit(tampered)
        }
        let requests = await server.requests
        #expect(requests.isEmpty)
    }

    private func makeReporter(_ server: InventoryFixture) -> LinuxInventoryReporter {
        LinuxInventoryReporter(enrolledDeviceID: deviceID) { deviceID, body in
            try await server.deliver(deviceID: deviceID, body: body)
        }
    }

    private func snapshot(at time: String) throws -> Data {
        let installed = Data(#"""
            {"formulae":[{"name":"lua","tap":"homebrew/core","installed":[{"version":"5.5.0","installed_on_request":true}],"linked_keg":"5.5.0","keg_only":false,"pinned":false,"outdated":true}],"casks":[]}
            """#.utf8)
        let outdated = Data(#"""
            {"formulae":[{"name":"lua","installed_versions":["5.5.0"],"current_version":"5.5.1","pinned":false,"pinned_version":null}],"casks":[]}
            """#.utf8)
        return try LinuxInventorySnapshot.encode(
            installedJSON: installed,
            outdatedJSON: outdated,
            versionOutput: Data("Homebrew 6.0.14\n".utf8),
            collectedAt: time,
            agentVersion: "1.0.0"
        )
    }
}

/// An in-memory model of the existing endpoint's device and collection-time replay key.
/// It creates no session or device and can drop a reply after recording an observation.
private actor InventoryFixture {
    enum Failure: Error { case disconnected, invalidBody }

    struct Request: Sendable {
        let deviceID: UUID
        let body: Data
    }

    private(set) var requests: [Request] = []
    private(set) var observations: [UUID: [String: Data]] = [:]
    private let loseAcknowledgementFor: String?

    init(loseAcknowledgementFor: String? = nil) {
        self.loseAcknowledgementFor = loseAcknowledgementFor
    }

    func deliver(deviceID: UUID, body: Data) throws -> LinuxInventoryReporter.Delivery {
        requests.append(Request(deviceID: deviceID, body: body))
        guard let snapshot = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let time = snapshot["collectedAt"] as? String else {
            throw Failure.invalidBody
        }
        if let previous = observations[deviceID]?[time] {
            return previous == body ? .replayed : .refused
        }
        observations[deviceID, default: [:]][time] = body
        if time == loseAcknowledgementFor { throw Failure.disconnected }
        return .committed
    }
}
