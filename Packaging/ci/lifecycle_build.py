"""Add fault injection and evidence to an unpacked, disposable source archive only."""

from pathlib import Path
import sys


root = Path(sys.argv[1]).resolve()
if root == Path(__file__).resolve().parents[2] or (root / ".git").exists():
    sys.exit("The proof needs a separate source archive")
source = root / "Sources/BrewMDMLinuxEnrolment"


def replace(file, before, after):
    text = file.read_text()
    if text.count(before) != 1:
        sys.exit(f"Check the qualification hook in {file.name}")
    file.write_text(text.replace(before, after))


# Obtain the entitlement once with the enrolment session. The host checks this against
# the server database before the guest administrator installs the root-owned copy.
enrol = source / "LinuxEnrolment.swift"
replace(enrol, "struct LinuxEnrolment {", """package protocol BootstrapProbe {
    func bootstrap(_ credential: DeviceSessionCredential) async throws
}
struct LinuxEnrolment {""")
replace(enrol, "        guard let binding = result.localBinding,", """        if let session = result.sessionCredential,
           let probe = transport(origin) as? any BootstrapProbe {
            try? await probe.bootstrap(session)
        }
        guard let binding = result.localBinding,""")
http = source.parent / "BrewMDMLinuxEnrolmentHTTP/EnrolmentHTTPClient.swift"
replace(http, "extension EnrolmentHTTPClient: FormulaTransport {", """extension EnrolmentHTTPClient: FormulaTransport, BootstrapProbe {
    package func bootstrap(_ credential: DeviceSessionCredential) async throws {
        var request = URLRequest(url: URL(string: base.absoluteString + "/agent/v1/policy/trust-bootstrap")!)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = Self.authority(credential)
        let answer = try await exchange(request, responseLimit: EffectivePolicyV2Generated.outerIngressBytes)
        guard answer.statusCode == 200 else { throw AgentHTTPTransportError.invalidRequest }
        try answer.body.write(to: URL(fileURLWithPath: "/var/lib/brewmdm/proof-bootstrap"))
    }
""")

# The systemd witness needs just the enrolment probe, never the qualified executor.
if sys.argv[2:] == ["bootstrap"]:
    sys.exit(0)

runtime = source / "FormulaRuntime.swift"
if "static let released = true" not in runtime.read_text():
    replace(runtime, "static let released = false", "static let released = true")

# Count handoffs, not visits to the checkpoint (it can also follow a refusal).
executor = source / "FormulaExecutor.swift"
replace(executor, "import Foundation", "import Foundation\nimport Glibc")
replace(executor, "if !fresh.satisfied { try launch", r'''if !fresh.satisfied {
                FileHandle.standardError.write(Data("PROOF launch\n".utf8))
                try launch''')
replace(executor, "        try checkpoint(.resultPending)", r'''        try checkpoint(.resultPending)
        let tree = FormulaPlan.formula(snapshot, "homebrew/core/tree")
        let versions = tree?.installed.map(\.version).sorted().joined(separator: ",") ?? ""
        let line = "PROOF inspected " + offer.operation.rawValue + " " + versions + "\n"
        FileHandle.standardError.write(Data(line.utf8))
        if offer.operation == .upgrade { exit(77) }''')
replace(runtime, "                return answer.body\n            }, currentDate:", r'''                if case .result = route {
                    let saved = URL(fileURLWithPath: "/var/lib/brewmdm/proof-first-result")
                    if !FileManager.default.fileExists(atPath: saved.path) {
                        try body.write(to: saved)
                        FileHandle.standardError.write(Data("PROOF discarded committed result reply\n".utf8))
                        throw FormulaJob.Refusal.unavailable
                    }
                    if try Data(contentsOf: saved) == body {
                        FileHandle.standardError.write(Data("PROOF identical retry\n".utf8))
                    }
                }
                return answer.body
            }, currentDate:''')
