#if os(Linux)
@testable import BrewMDMLinuxAgent
import BrewMDMProtocol
import Foundation
import Synchronization
import Testing

@Test("captures installed formula facts in a conformant JSON snapshot", arguments: ["homebrew/core", "fixture_owner/local.tap+tools"])
func observesInstalledFormula(tap: String) throws {
    let installed = Data(
        """
        {"formulae":[{"name":"tree","tap":"\(tap)",
          "installed":[{"version":"2.2.1","installed_on_request":true}],
          "linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":false,
          "license":"GPL-2.0-only"}],"casks":[]}
        """.utf8)
    let snapshot = try LinuxHomebrewObservation.collect(
        at: Date(timeIntervalSince1970: 0), receiptTap: { _, _, _ in tap },
        run: { probe in
            switch probe {
            case .version: Data("Homebrew 4.6.0\n".utf8)
            case .formulaNames: Data("tree\n".utf8)
            case .cellar: Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
            case .installed: installed
            case .catalogue(let names) where names == ["\(tap)/tree"]: installed
            case .outdated, .catalogue: throw LinuxHomebrewObservation.Unavailable.inventory
            }
        })
    let output = try LinuxHomebrewObservation.encodeLine(snapshot)
    let decoded = try HomebrewInventoryConformance.decodeSnapshot(from: output)
    let formula = try #require(decoded.content.formulae.first)

    #expect(decoded.collectedAt == "1970-01-01T00:00:00.000Z")
    #expect(decoded.sourceVersions.homebrewVersion == "4.6.0")
    #expect(decoded.content.formulae.count == 1)
    #expect(formula.identity.tap == tap)
    #expect(formula.identity.token == "tree")
    #expect(formula.installed == [.init(version: "2.2.1", installedOnRequest: true)])
    #expect(decoded.content.casks.isEmpty)
}

@Test("a blank result and a missing formula are not treated the same")
func distinguishesEmptyFromIncompleteInventory() throws {
    func collect(list: String) throws -> HomebrewInventorySnapshotV1 {
        try LinuxHomebrewObservation.collect(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt) { probe in
            switch probe {
            case .version: Data("Homebrew 4.6.0\n".utf8)
            case .formulaNames: Data(list.utf8)
            case .outdated, .cellar: throw LinuxHomebrewObservation.Unavailable.inventory
            case .installed, .catalogue: Data(#"{"formulae":[],"casks":[]}"#.utf8)
            }
        }
    }
    let empty = try collect(list: "")
    #expect(empty.content.formulae.isEmpty)
    #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
        try collect(list: "tree\n")
    }
}

@Test("unreadable version and inventory evidence are reported as unavailable")
func refusesMalformedFacts() {
    #expect(throws: LinuxHomebrewObservation.Unavailable.version) {
        try LinuxHomebrewObservation.collect(at: Date(), receiptTap: missingReceipt) { _ in Data() }
    }
    #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
        try LinuxHomebrewObservation.collect(at: Date(), receiptTap: missingReceipt) { probe in
            switch probe {
            case .version: Data("Homebrew 4.6.0\n".utf8)
            case .formulaNames, .installed, .outdated, .cellar, .catalogue: Data()
            }
        }
    }
}

private func missingReceipt(_: String, _: String, _: String) throws -> String {
    throw LinuxHomebrewObservation.Unavailable.inventory
}

@Test("structured timing records every probe for both v1 and v2 paths, including failures")
func recordsStructuredTimings() throws {
    let installed = Data(
        """
        {"formulae":[{"name":"tree","tap":"homebrew/core",
          "installed":[{"version":"2.2.1","installed_on_request":true}],
          "linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":true,
          "license":"GPL-2.0-only"}],"casks":[]}
        """.utf8)
    let outdated = Data(
        """
        {"formulae":[{"name":"tree","installed_versions":["2.2.1"],"current_version":"2.2.4",
          "pinned":false,"pinned_version":null}],"casks":[]}
        """.utf8)
    let stub: @Sendable (LinuxHomebrewObservation.Probe) throws -> Data = { probe in
        switch probe {
        case .version: Data("Homebrew 4.6.0\n".utf8)
        case .formulaNames: Data("tree\n".utf8)
        case .cellar: Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
        case .installed, .catalogue: installed
        case .outdated: outdated
        }
    }

    var v1Timings: LinuxHomebrewObservation.ObservationTimings?
    _ = try LinuxHomebrewObservation.collect(
        at: Date(timeIntervalSince1970: 0),
        receiptTap: { _, _, _ in "homebrew/core" },
        onTimings: { v1Timings = $0 },
        run: stub
    )
    let recordedV1 = try #require(v1Timings)
    #expect(recordedV1.format == "v1")
    #expect(recordedV1.mode == "parallel")
    #expect(recordedV1.totalMilliseconds >= 0)
    #expect(recordedV1.probes.map(\.probe) == ["version", "installed", "formulaNames", "cellar", "catalogue"])
    #expect(recordedV1.probes.map(\.wave) == [1, 1, 1, 1, 2])
    #expect(recordedV1.probes.allSatisfy { $0.succeeded && $0.outputBytes != nil && $0.durationMilliseconds >= 0 })

    var v2Timings: LinuxHomebrewObservation.ObservationTimings?
    _ = try LinuxHomebrewObservation.collectSnapshot(
        at: Date(timeIntervalSince1970: 0),
        receiptTap: { _, _, _ in "homebrew/core" },
        onTimings: { v2Timings = $0 },
        run: stub
    )
    let recordedV2 = try #require(v2Timings)
    #expect(recordedV2.format == "v2")
    #expect(recordedV2.mode == "parallel")
    #expect(recordedV2.totalMilliseconds >= 0)
    #expect(recordedV2.probes.map(\.probe) == ["version", "installed", "outdated", "formulaNames", "cellar", "catalogue"])
    #expect(recordedV2.probes.map(\.wave) == [1, 1, 1, 1, 1, 2])
    #expect(recordedV2.probes.allSatisfy { $0.succeeded && $0.outputBytes != nil && $0.durationMilliseconds >= 0 })

    var failedTimings: LinuxHomebrewObservation.ObservationTimings?
    #expect(throws: LinuxHomebrewObservation.Unavailable.version) {
        try LinuxHomebrewObservation.collectSnapshot(
            at: Date(timeIntervalSince1970: 0),
            receiptTap: missingReceipt,
            onTimings: { failedTimings = $0 },
            run: { _ in throw LinuxHomebrewObservation.Unavailable.version }
        )
    }
    let recordedFailure = try #require(failedTimings)
    #expect(recordedFailure.probes.contains { $0.probe == "version" && !$0.succeeded && $0.outputBytes == nil })
}

@Test("probe environment preserves read-only sandbox and disables bootsnap")
func preservesReadOnlyEnvironment() {
    let environment = LinuxHomebrewObservation.probeEnvironment()
    #expect(environment["HOME"] == "/nonexistent")
    #expect(environment["PATH"] == "/usr/bin:/bin")
    #expect(environment["LC_ALL"] == "C.UTF-8")
    #expect(environment["HOMEBREW_NO_ANALYTICS"] == "1")
    #expect(environment["HOMEBREW_NO_ASK"] == "1")
    #expect(environment["HOMEBREW_NO_AUTO_UPDATE"] == "1")
    #expect(environment["HOMEBREW_NO_BOOTSNAP"] == "1")
}

private final class ProbeBarrier: Sendable {
    private struct State: Sendable {
        var arrived = 0
        var timedOut = false
    }

    private let expected: Int
    private let state = Mutex(State())
    private let gate = DispatchSemaphore(value: 0)

    init(expected: Int) {
        self.expected = expected
    }

    func enterWave1() -> Bool {
        let shouldRelease = state.withLock { current in
            current.arrived += 1
            return current.arrived == expected
        }
        if shouldRelease {
            for _ in 0..<expected {
                gate.signal()
            }
        }
        if gate.wait(timeout: .now() + .seconds(5)) == .timedOut {
            state.withLock { $0.timedOut = true }
            return false
        }
        return true
    }

    var arrivedCount: Int { state.withLock { $0.arrived } }
    var didTimeOut: Bool { state.withLock { $0.timedOut } }
}

private let fixtureInstalled = Data(
    """
    {"formulae":[{"name":"tree","tap":"homebrew/core",
      "installed":[{"version":"2.2.1","installed_on_request":true}],
      "linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":true,
      "license":"GPL-2.0-only"}],"casks":[]}
    """.utf8)

private let fixtureOutdated = Data(
    """
    {"formulae":[{"name":"tree","installed_versions":["2.2.1"],"current_version":"2.2.4",
      "pinned":false,"pinned_version":null}],"casks":[]}
    """.utf8)

@Test("wave 1 probes overlap concurrently before catalogue wave 2 for v1 and v2")
func wave1ProbesOverlapConcurrently() throws {
    let v1Barrier = ProbeBarrier(expected: 4)
    let v1Snapshot = try LinuxHomebrewObservation.collect(
        at: Date(timeIntervalSince1970: 0),
        receiptTap: { _, _, _ in "homebrew/core" },
        run: { probe in
            switch probe {
            case .version:
                #expect(v1Barrier.enterWave1())
                return Data("Homebrew 4.6.0\n".utf8)
            case .installed:
                #expect(v1Barrier.enterWave1())
                return fixtureInstalled
            case .formulaNames:
                #expect(v1Barrier.enterWave1())
                return Data("tree\n".utf8)
            case .cellar:
                #expect(v1Barrier.enterWave1())
                return Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
            case .catalogue(let names):
                #expect(names == ["homebrew/core/tree"])
                #expect(v1Barrier.arrivedCount == 4)
                return fixtureInstalled
            case .outdated:
                throw LinuxHomebrewObservation.Unavailable.inventory
            }
        }
    )
    #expect(!v1Barrier.didTimeOut)
    #expect(v1Barrier.arrivedCount == 4)
    #expect(v1Snapshot.content.formulae.map(\.identity.token) == ["tree"])

    let v2Barrier = ProbeBarrier(expected: 5)
    let v2Body = try LinuxHomebrewObservation.collectSnapshot(
        at: Date(timeIntervalSince1970: 0),
        receiptTap: { _, _, _ in "homebrew/core" },
        run: { probe in
            switch probe {
            case .version:
                #expect(v2Barrier.enterWave1())
                return Data("Homebrew 4.6.0\n".utf8)
            case .installed:
                #expect(v2Barrier.enterWave1())
                return fixtureInstalled
            case .outdated:
                #expect(v2Barrier.enterWave1())
                return fixtureOutdated
            case .formulaNames:
                #expect(v2Barrier.enterWave1())
                return Data("tree\n".utf8)
            case .cellar:
                #expect(v2Barrier.enterWave1())
                return Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
            case .catalogue(let names):
                #expect(names == ["homebrew/core/tree"])
                #expect(v2Barrier.arrivedCount == 5)
                return fixtureInstalled
            }
        }
    )
    #expect(!v2Barrier.didTimeOut)
    #expect(v2Barrier.arrivedCount == 5)
    let decodedV2 = try HomebrewInventoryConformance.decodeSnapshotV2(from: v2Body)
    #expect(decodedV2.content.installed == v1Snapshot.content)
}

private struct ArbitraryFailure: Error {}

@Test("version failure takes precedence over inventory failures in both v1 and v2")
func versionErrorPrecedesInventoryErrors() {
    let invalidBytesOrThrow: [@Sendable (LinuxHomebrewObservation.Probe) throws -> Data] = [
        { probe in
            switch probe {
            case .version: Data("not-a-version\n".utf8)
            default: throw LinuxHomebrewObservation.Unavailable.inventory
            }
        },
        { probe in
            switch probe {
            case .version: throw ArbitraryFailure()
            default: throw LinuxHomebrewObservation.Unavailable.inventory
            }
        },
    ]
    for stub in invalidBytesOrThrow {
        #expect(throws: LinuxHomebrewObservation.Unavailable.version) {
            try LinuxHomebrewObservation.collect(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: stub)
        }
        #expect(throws: LinuxHomebrewObservation.Unavailable.version) {
            try LinuxHomebrewObservation.collectSnapshot(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: stub)
        }
    }

    let missingHomebrew: @Sendable (LinuxHomebrewObservation.Probe) throws -> Data = { probe in
        switch probe {
        case .version: throw LinuxHomebrewObservation.Unavailable.homebrew
        default: throw LinuxHomebrewObservation.Unavailable.inventory
        }
    }
    #expect(throws: LinuxHomebrewObservation.Unavailable.homebrew) {
        try LinuxHomebrewObservation.collect(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: missingHomebrew)
    }
    #expect(throws: LinuxHomebrewObservation.Unavailable.homebrew) {
        try LinuxHomebrewObservation.collectSnapshot(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: missingHomebrew)
    }
}

@Test("empty inventory skips receipt and catalogue checks in both v1 and v2 even when cellar fails")
func emptyInventoryParityAcrossV1AndV2() throws {
    let emptyJSON = Data(#"{"formulae":[],"casks":[]}"#.utf8)
    let catalogueCalled = Mutex(false)
    let stub: @Sendable (LinuxHomebrewObservation.Probe) throws -> Data = { probe in
        switch probe {
        case .version: return Data("Homebrew 4.6.0\n".utf8)
        case .installed, .outdated: return emptyJSON
        case .formulaNames: return Data()
        case .cellar: throw LinuxHomebrewObservation.Unavailable.inventory
        case .catalogue:
            catalogueCalled.withLock { $0 = true }
            return emptyJSON
        }
    }

    let v1Snapshot = try LinuxHomebrewObservation.collect(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: stub)
    let v2Body = try LinuxHomebrewObservation.collectSnapshot(at: Date(timeIntervalSince1970: 0), receiptTap: missingReceipt, run: stub)
    let v2Snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: v2Body)

    #expect(v1Snapshot.content.formulae.isEmpty)
    #expect(v2Snapshot.content.installed == v1Snapshot.content)
    #expect(v2Snapshot.sourceVersions == v1Snapshot.sourceVersions)
    #expect(!catalogueCalled.withLock { $0 })
}

@Test("receipt and cellar checks protect both v1 and v2 and match output on valid inventory")
func receiptChecksAndOutputParity() throws {
    let catalogueCalled = Mutex(false)
    let stub: @Sendable (LinuxHomebrewObservation.Probe) throws -> Data = { probe in
        switch probe {
        case .version: return Data("Homebrew 4.6.0\n".utf8)
        case .installed: return fixtureInstalled
        case .outdated: return fixtureOutdated
        case .formulaNames: return Data("tree\n".utf8)
        case .cellar: return Data("/home/linuxbrew/.linuxbrew/Cellar\n".utf8)
        case .catalogue:
            catalogueCalled.withLock { $0 = true }
            return fixtureInstalled
        }
    }

    #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
        try LinuxHomebrewObservation.collect(at: Date(timeIntervalSince1970: 0), receiptTap: { _, _, _ in "other/tap" }, run: stub)
    }
    #expect(throws: LinuxHomebrewObservation.Unavailable.inventory) {
        try LinuxHomebrewObservation.collectSnapshot(at: Date(timeIntervalSince1970: 0), receiptTap: { _, _, _ in "other/tap" }, run: stub)
    }
    #expect(!catalogueCalled.withLock { $0 })

    let date = Date(timeIntervalSince1970: 1_000)
    let v1 = try LinuxHomebrewObservation.collect(at: date, receiptTap: { _, _, _ in "homebrew/core" }, run: stub)
    let v2Body = try LinuxHomebrewObservation.collectSnapshot(at: date, receiptTap: { _, _, _ in "homebrew/core" }, run: stub)
    let v2 = try HomebrewInventoryConformance.decodeSnapshotV2(from: v2Body)

    #expect(v1.collectedAt == v2.collectedAt)
    #expect(v1.sourceVersions == v2.sourceVersions)
    #expect(v1.content == v2.content.installed)
}
#endif
