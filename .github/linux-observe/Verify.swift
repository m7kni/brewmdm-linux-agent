import BrewMDMProtocol
import Foundation
import Glibc

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(status)
}

let args = CommandLine.arguments
guard args.count == 4 || (args.count == 5 && args[4] == "v2"), let before = Int64(args[2]), let after = Int64(args[3]), before <= after else {
    fail("Invalid observation verifier invocation")
}

do {
    let frame = try Data(contentsOf: URL(fileURLWithPath: args[1]))
    guard frame.count > 1, frame.last == 0x0A,
        !frame.dropLast().contains(0x0A), !frame.contains(0x0D)
    else {
        fail("Missing or invalid observation stdout frame", status: 42)
    }

    let content: HomebrewInventoryContentV1
    let versions: HomebrewInventorySourceVersionsV1
    let collectedAt: String
    if args.count == 5 {
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: frame)
        let outdated = snapshot.content.outdated
        guard outdated.formulae.count == 1, let formula = outdated.formulae.first,
            formula.identity.kind == .formula, formula.identity.tap == "fixture_owner/local.tap",
            formula.identity.token == "tree", formula.installedVersions == ["2.2.1"],
            formula.currentVersion == "2.2.2", outdated.casks.isEmpty,
            snapshot.content.catalogueMetadata.isEmpty
        else {
            fail("Unexpected outdated or catalogue fixture inventory")
        }
        content = snapshot.content.installed
        versions = snapshot.sourceVersions
        collectedAt = snapshot.collectedAt
    } else {
        let snapshot = try HomebrewInventoryConformance.decodeSnapshot(from: frame)
        content = snapshot.content
        versions = snapshot.sourceVersions
        collectedAt = snapshot.collectedAt
    }
    guard versions.homebrewVersion == "4.6.0", content.casks.isEmpty,
        content.formulae.count == 1, let formula = content.formulae.first,
        formula.identity.tap == "fixture_owner/local.tap", formula.identity.token == "tree",
        formula.installed == [.init(version: "2.2.1", installedOnRequest: true)]
    else {
        fail("Unexpected observation fixture inventory")
    }

    let clock = ISO8601DateFormatter()
    clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let date = clock.date(from: collectedAt),
        (before...after).contains(Int64((date.timeIntervalSince1970 * 1_000).rounded()))
    else {
        fail("Observation collection time outside invocation window")
    }
} catch {
    fail("Observation stdout could not be decoded and verified: \(error)")
}
