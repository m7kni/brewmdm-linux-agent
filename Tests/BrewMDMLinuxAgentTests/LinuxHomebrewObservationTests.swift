#if os(Linux)
@testable import BrewMDMLinuxAgent
import BrewMDMProtocol
import Foundation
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
#endif
