#if os(Linux)
import BrewMDMProtocol
import Foundation

/// A local view of the same observation sent by the report service. Availability is evidence
/// about a bottle on this architecture. It grants no permission to change a package.
enum LinuxFormulaList {
    static func render(_ content: HomebrewInventoryContentV2, outdatedOnly: Bool) throws -> String {
        let offers = Dictionary(uniqueKeysWithValues: content.catalogueMetadata.map { ($0.identity, $0) })
        let updates = Dictionary(
            uniqueKeysWithValues: content.outdated.formulae.map { ("\($0.identity.tap ?? "")/\($0.identity.token)", $0.currentVersion) })
        var rows = ["FORMULA\tINSTALLED\tAVAILABLE\tSTATE\tBOTTLE"]
        for formula in content.installed.formulae where !outdatedOnly || formula.outdated {
            guard let tap = formula.identity.tap else { throw LinuxHomebrewObservation.Unavailable.inventory }
            let name = "\(tap)/\(formula.identity.token)"
            let installed = formula.installed.map { printable($0.version) }.joined(separator: ", ")
            let detail = offers[name]
            let available = updates[name] ?? detail?.availableVersion
            let state = (formula.outdated ? "outdated" : "current") + (formula.pinned ? ", pinned" : "")
            let bottle = detail.map { $0.availability.bottleTag ?? "none" } ?? "unknown"
            rows.append([name, installed, available.map(printable) ?? "unknown", state, bottle].joined(separator: "\t"))
        }
        if rows.count == 1 { return outdatedOnly ? "No outdated formulae.\n" : "No installed formulae.\n" }
        return rows.joined(separator: "\n") + "\n"
    }

    // Homebrew versions are opaque strings. Do not let controls add columns, rows or terminal escapes.
    private static func printable(_ text: String) -> String {
        text.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: "?")
    }
}
#endif
