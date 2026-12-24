#if os(Linux)
import BrewMDMEnrollmentCore
import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// What the daemon asks of its HTTP client: the enrolment messages, and those of an enrolled device.
package typealias AgentHTTPTransport = EnrollmentHTTPTransport & LinuxReportTransport

/// The network-facing service. Each start does its work once and ends.
///
/// The signer answers any process in this service's control group, so nothing here may start another
/// program. Homebrew in particular runs in services of its own.
package enum LinuxAgentService {
    /// Call this first, before the process has a second thread or reads any input.
    package static func start() throws(AgentOutcome) {
        guard geteuid() != 0, brewmdm_started_protected() == 1, brewmdm_protect_memory() == 0, SignerHost.hasHostView(),
            // Read after the memory rule, so that no tracer can attach between the two.
            let status = SignerFiles.text("/proc/self/status"), SignerHost.field("TracerPid", in: status) == "0",
            brewmdm_refuse_programs() == 0
        else { throw .unsafeStart }
        umask(0o077)
    }

    package static func run(transport: @escaping (EnrollmentOrigin) -> any AgentHTTPTransport) async -> AgentOutcome {
        let enrolment = LinuxEnrolment(
            inputs: AgentInputs(), store: LinuxBindingStore(), key: LinuxSignerClient(),
            transport: { transport($0) })
        do {
            let enrolled = try await enrolment.run()
            // The start that enrols has nothing to report yet, and its command must not wait for a report.
            // Every later start is for a report: no command starts the service of an enrolled device.
            if !enrolled.isNew {
                if !enrolment.store.hasMarker {
                    FileHandle.standardError.write(Data((LinuxBindingStore.legacyWarning + "\n").utf8))
                }
                try await LinuxReport(key: LinuxSignerClient(), transport: transport(enrolled.origin)).send(for: enrolled.device)
            }
            return .enrolled
        } catch {
            return error
        }
    }

    package static func end(_ outcome: AgentOutcome) -> Never {
        FileHandle.standardError.write(Data("\(outcome.explanation)\n".utf8))
        exit(outcome.rawValue)
    }
}
#endif
