#if os(Linux)
@testable import BrewMDMLinuxAgent
import BrewMDMProtocol
import Foundation
import Testing

private typealias Reporter = LinuxAgentCore.InventoryReporter

struct LinuxInventoryReportingTests {
    @Test("Linux observations retain their original contents and device on reconnect")
    func retainsLinuxInventoryAfterLostReply() async throws {
        let sink = InventoryFixture([.normal, .disconnectAfterCommit])
        let reporting = makeReporting(sink)

        #expect(try await report(reporting, at: 0, installed: "2.2.1") == .committed)
        await #expect(throws: InventoryFixture.Disconnected.self) {
            try await report(reporting, at: 60, installed: "2.2.2")
        }
        let beforeRetry = await sink.attempts
        try #require(beforeRetry.count == 2)
        let first = beforeRetry[0].body
        let second = beforeRetry[1].body
        let retained = await sink.retained
        #expect(
            retained == [
                deviceID: [
                    "1970-01-01T00:00:00.000Z": first,
                    "1970-01-01T00:01:00.000Z": second,
                ]
            ])

        await #expect(throws: Reporter.SubmissionError.observationPending) {
            try await report(reporting, at: 120, installed: "2.2.3")
        }
        #expect(try await reporting.retryPending() == .replayed)
        #expect(try await reporting.retryPending() == nil)

        let attempts = await sink.attempts
        #expect(attempts.map(\.deviceID) == [deviceID, deviceID, deviceID])
        #expect(attempts.map(\.body) == [first, second, second])
        #expect(attempts.allSatisfy { $0.body.last != 0x0A })
        let afterReplay = await sink.retained
        #expect(afterReplay == retained)
        let snapshots = try [first, second].map { try HomebrewInventoryConformance.decodeSnapshotV2(from: $0) }
        #expect(snapshots.map { $0.content.installed.formulae.map(\.identity.token) } == [["tree"], ["tree"]])
        #expect(snapshots.map { $0.content.installed.formulae.flatMap(\.installed).map(\.version) } == [["2.2.1"], ["2.2.2"]])
        #expect(snapshots.map { $0.content.outdated.formulae.map(\.currentVersion) } == [["2.2.4"], ["2.2.4"]])
        for snapshot in snapshots {
            let metadata = snapshot.content.catalogueMetadata
            #expect(metadata.map(\.identity) == ["homebrew/core/tree"])
            let detail = try #require(metadata.first)
            #expect(detail.availableVersion == "2.2.4")
            #expect(detail.description == "List a directory")
            #expect(detail.availability.platform == "linux")
            #expect(detail.availability.status == "bottle")
            #if arch(arm64)
            #expect(detail.availability.bottleTag == "arm64_linux")
            #else
            #expect(detail.availability.bottleTag == "x86_64_linux")
            #endif
        }
    }

    @Test func cancellationBeforeReportDoesNotCollectOrSend() async throws {
        let sink = InventoryFixture()
        let reporting = makeReporting(sink)
        let upload = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reporting.report(
                at: Date(timeIntervalSince1970: 0),
                receiptTap: { _, _, _ in
                    Issue.record("A report cancelled before collection read a receipt")
                    throw LinuxHomebrewObservation.Unavailable.inventory
                },
                run: { _ in
                    Issue.record("A report cancelled before collection ran a probe")
                    throw LinuxHomebrewObservation.Unavailable.homebrew
                })
        }
        await #expect(throws: CancellationError.self) { try await upload.value }
        #expect(try await reporting.retryPending() == nil)
        let attempts = await sink.attempts
        #expect(attempts.isEmpty)
    }

    @Test("A version without a Linux bottle is distinct from absent catalogue evidence")
    func distinguishesMissingBottles() throws {
        func snapshot(description: String) throws -> HomebrewInventoryContentV2 {
            let body = try LinuxHomebrewObservation.collectSnapshot(
                at: Date(timeIntervalSince1970: 0), receiptTap: { _, _, _ in "homebrew/core" },
                run: { probe in
                    let data = probeOutput(probe, installed: "2.2.1")
                    guard case .catalogue = probe else { return data }
                    let json = try #require(String(data: data, encoding: .utf8))
                        .replacingOccurrences(of: #""arm64_linux":{},"x86_64_linux":{},"all":{}"#, with: #""arm64_tahoe":{}"#)
                        .replacingOccurrences(of: "List a directory", with: description)
                    return Data(json.utf8)
                })
            return try HomebrewInventoryConformance.decodeSnapshotV2(from: body).content
        }
        let sourceOnly = try snapshot(description: "A directory listing")
        let detail = try #require(sourceOnly.catalogueMetadata.first)
        #expect(detail.availability.status == "no-bottle")
        #expect(detail.availability.bottleTag == nil)
        #expect(try LinuxFormulaList.render(sourceOnly, outdatedOnly: true).contains("homebrew/core/tree\t2.2.1\t2.2.4\toutdated\tnone\n"))

        let limited = try snapshot(description: String(repeating: "a", count: 10_000))
        #expect(limited.catalogueMetadata.isEmpty)
        #expect(limited.installed == sourceOnly.installed)
        #expect(limited.outdated == sourceOnly.outdated)
        #expect(try LinuxFormulaList.render(limited, outdatedOnly: false).hasSuffix("outdated\tunknown\n"))
    }

    @Test("The list preserves installed kegs and pins, and never infers an update from the stable version")
    func listsCurrentFormulae() throws {
        let body = try LinuxHomebrewObservation.collectSnapshot(
            at: Date(timeIntervalSince1970: 0), receiptTap: { _, _, _ in "homebrew/core" },
            run: { probe in
                switch probe {
                case .installed, .catalogue:
                    return Data(
                        #"""
                        {"formulae":[{"name":"tree","tap":"homebrew/core","versions":{"stable":"2.2.4","bottle":false},
                          "installed":[{"version":"2.2.1","installed_on_request":true},{"version":"2.2.4_1","installed_on_request":true}],
                          "linked_keg":"2.2.4_1","keg_only":false,"pinned":true,"outdated":false}],
                          "casks":[]}
                        """#.utf8)
                case .outdated: return Data(#"{"formulae":[],"casks":[]}"#.utf8)
                default: return probeOutput(probe, installed: "2.2.1")
                }
            })
        let content = try HomebrewInventoryConformance.decodeSnapshotV2(from: body).content
        #expect(try LinuxFormulaList.render(content, outdatedOnly: false).hasSuffix("homebrew/core/tree\t2.2.1, 2.2.4_1\t2.2.4\tcurrent, pinned\tnone\n"))
        #expect(try LinuxFormulaList.render(content, outdatedOnly: true) == "No outdated formulae.\n")
        var controls = content
        controls.installed.formulae[0].installed[0].version = "1\t2\n3\u{1B}[m"
        #expect(try LinuxFormulaList.render(controls, outdatedOnly: false).contains("1?2?3?[m, 2.2.4_1"))
    }

    enum ReplyKnowledge: CaseIterable, Equatable, Sendable {
        case known, unknown
    }

    @Test(arguments: ReplyKnowledge.allCases)
    func cancellationAfterCommitFollowsTheReply(_ knowledge: ReplyKnowledge) async throws {
        let pause = ReplyPause()
        let sink = InventoryFixture([.cancelAfterCommit(pause, knowledge)])
        let reporting = makeReporting(sink)
        let upload = Task {
            defer { pause.finish() }
            return try await report(reporting, at: 0, installed: "2.2.1")
        }

        // The receiver commits and parks before cancellation. An early exit closes the stream.
        var arrivals = pause.entered.makeAsyncIterator()
        let entered = await arrivals.next()
        try #require(entered != nil)
        await #expect(throws: Reporter.SubmissionError.uploadInProgress) {
            try await report(reporting, at: 60, installed: "2.2.2")
        }
        await #expect(throws: Reporter.SubmissionError.uploadInProgress) {
            try await reporting.retryPending()
        }
        upload.cancel()
        await pause.release()

        let committed = await sink.retained
        let original = try #require(committed[deviceID]?["1970-01-01T00:00:00.000Z"])
        switch knowledge {
        case .known:
            #expect(try await upload.value == .committed)
        case .unknown:
            await #expect(throws: CancellationError.self) { try await upload.value }
            await #expect(throws: Reporter.SubmissionError.observationPending) {
                try await report(reporting, at: 60, installed: "2.2.2")
            }
            #expect(try await reporting.retryPending() == .replayed)
        }
        #expect(try await reporting.retryPending() == nil)
        let attempts = await sink.attempts
        #expect(attempts.map(\.deviceID) == (knowledge == .known ? [deviceID] : [deviceID, deviceID]))
        #expect(attempts.map(\.body) == (knowledge == .known ? [original] : [original, original]))
        let retained = await sink.retained
        #expect(retained == committed)
    }

    @Test func cancellationBeforeRetryKeepsOriginalBytes() async throws {
        let sink = InventoryFixture([.disconnectAfterCommit])
        let reporting = makeReporting(sink)
        await #expect(throws: InventoryFixture.Disconnected.self) {
            try await report(reporting, at: 0, installed: "2.2.1")
        }
        let beforeRetry = await sink.attempts
        try #require(beforeRetry.count == 1)
        let original = beforeRetry[0].body

        let retry = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reporting.retryPending()
        }
        await #expect(throws: CancellationError.self) { try await retry.value }
        let afterCancellation = await sink.attempts
        #expect(afterCancellation.map(\.body) == [original])
        #expect(try await reporting.retryPending() == .replayed)
        #expect(try await reporting.retryPending() == nil)
        let attempts = await sink.attempts
        #expect(attempts.map(\.deviceID) == [deviceID, deviceID])
        #expect(attempts.map(\.body) == [original, original])
    }

    @Test func definitiveRefusalClearsPendingReport() async throws {
        let sink = InventoryFixture([.disconnectBeforeCommit, .refuse])
        let reporting = makeReporting(sink)
        await #expect(throws: InventoryFixture.Disconnected.self) {
            try await report(reporting, at: 0, installed: "2.2.1")
        }
        let beforeRetry = await sink.attempts
        let firstAttempt = try #require(beforeRetry.first)
        #expect(try await reporting.retryPending() == .refused)
        #expect(try await reporting.retryPending() == nil)
        let refused = await sink.retained
        #expect(refused.isEmpty)
        #expect(try await report(reporting, at: 60, installed: "2.2.2") == .committed)
        let attempts = await sink.attempts
        let later = try #require(attempts.last).body
        #expect(attempts.map(\.deviceID) == [deviceID, deviceID, deviceID])
        #expect(attempts.map(\.body) == [firstAttempt.body, firstAttempt.body, later])
        let retained = await sink.retained
        #expect(retained == [deviceID: ["1970-01-01T00:01:00.000Z": later]])
    }

    @Test func unavailableInventoryDoesNotSubmitButCompleteInventoryDoes() async throws {
        let sink = InventoryFixture()
        let reporting = makeReporting(sink)
        await #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
            try await reporting.report(
                at: Date(timeIntervalSince1970: 0),
                receiptTap: { _, _, _ in "homebrew/core" },
                run: { probe in
                    if case .formulaNames = probe { return Data("tree\nmissing\n".utf8) }
                    return probeOutput(probe, installed: "2.2.1")
                })
        }
        #expect(try await reporting.retryPending() == nil)
        let unavailable = await sink.attempts
        #expect(unavailable.isEmpty)
        #expect(try await report(reporting, at: 0, installed: "2.2.1") == .committed)
        let attempts = await sink.attempts
        let body = try #require(attempts.first).body
        #expect(attempts.map(\.deviceID) == [deviceID])
        let retained = await sink.retained
        #expect(retained == [deviceID: ["1970-01-01T00:00:00.000Z": body]])
    }
}

private let deviceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 64, 0, 128, 0, 0, 0, 0, 0, 0, 1))

private func makeReporting(_ sink: InventoryFixture) -> LinuxInventoryReporting {
    LinuxInventoryReporting(
        enrolledDeviceID: deviceID,
        send: { id, body in
            try await sink.deliver(deviceID: id, body: body)
        })
}

private func report(_ reporting: LinuxInventoryReporting, at seconds: TimeInterval, installed: String) async throws -> Reporter.Delivery {
    try await reporting.report(
        at: Date(timeIntervalSince1970: seconds),
        receiptTap: { _, _, _ in "homebrew/core" },
        run: { probe in
            probeOutput(probe, installed: installed)
        })
}

private func probeOutput(_ probe: LinuxHomebrewObservation.Probe, installed: String) -> Data {
    switch probe {
    case .version: Data("Homebrew 4.6.0\n".utf8)
    case .cellar: Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
    case .installed:
        Data(
            #"""
            {"formulae":[{"name":"tree","tap":"homebrew/core",
              "installed":[{"version":"\#(installed)","installed_on_request":true}],
              "linked_keg":"\#(installed)","keg_only":false,"pinned":false,"outdated":true}],
              "casks":[]}
            """#.utf8)
    case .catalogue:
        Data(
            #"""
            {"formulae":[{"name":"tree","tap":"homebrew/core","full_name":"tree","desc":"List a directory",
              "versions":{"stable":"2.2.4","bottle":true},"bottle":{"stable":{"files":{"arm64_linux":{},"x86_64_linux":{},"all":{}}}},
              "installed":[{"version":"\#(installed)","installed_on_request":true}],
              "linked_keg":"\#(installed)","keg_only":false,"pinned":false,"outdated":true}],
              "casks":[]}
            """#.utf8)
    case .formulaNames: Data("tree\n".utf8)
    case .outdated:
        Data(
            #"""
            {"formulae":[{"name":"tree","installed_versions":["\#(installed)"],"current_version":"2.2.4","pinned":false,"pinned_version":null}],"casks":[]}
            """#.utf8)
    }
}

/// In-memory receiver keyed by device and collection time. No network or control-plane calls.
private actor InventoryFixture {
    struct Disconnected: Error {}
    struct Attempt: Sendable {
        let deviceID: UUID
        let body: Data
    }

    enum Reply: Sendable {
        case normal, disconnectBeforeCommit, disconnectAfterCommit, refuse
        case cancelAfterCommit(ReplyPause, LinuxInventoryReportingTests.ReplyKnowledge)
    }

    private let replies: [Reply]
    private(set) var attempts: [Attempt] = []
    private(set) var retained: [UUID: [String: Data]] = [:]

    init(_ replies: [Reply] = []) {
        self.replies = replies
    }

    func deliver(deviceID: UUID, body: Data) async throws -> Reporter.Delivery {
        let attempt = attempts.count
        attempts.append(Attempt(deviceID: deviceID, body: body))
        let reply = attempt < replies.count ? replies[attempt] : .normal
        let observation = try HomebrewInventoryConformance.decodeSnapshotV2(from: body)
        let key = observation.collectedAt
        if case .disconnectBeforeCommit = reply { throw Disconnected() }
        if case .refuse = reply { return .refused }
        if let previous = retained[deviceID]?[key] {
            return previous == body ? .replayed : .refused
        }
        retained[deviceID, default: [:]][key] = body
        if case .disconnectAfterCommit = reply { throw Disconnected() }
        if case .cancelAfterCommit(let pause, let knowledge) = reply {
            await pause.park()
            #expect(Task.isCancelled)
            if knowledge == .unknown { try Task.checkCancellation() }
        }
        return .committed
    }
}

private actor ReplyPause {
    nonisolated let entered: AsyncStream<Void>
    private nonisolated let arrival: AsyncStream<Void>.Continuation
    private var parked: CheckedContinuation<Void, Never>?

    init() {
        let stream = AsyncStream<Void>.makeStream()
        entered = stream.stream
        arrival = stream.continuation
    }

    func park() async {
        await withCheckedContinuation { continuation in
            parked = continuation
            arrival.yield(())
        }
    }

    func release() {
        parked?.resume()
        parked = nil
    }

    nonisolated func finish() { arrival.finish() }
}
#endif
