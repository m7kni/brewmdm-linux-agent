#if os(Linux)
@testable import BrewMDMLinuxAgent
import BrewMDMProtocol
import Foundation
import Testing

struct LinuxFormulaListTests {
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
#endif
