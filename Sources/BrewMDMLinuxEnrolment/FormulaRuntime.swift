#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

/// Construct this before selecting the session reader. A missing service, unreadable store,
/// personal prefix or missing independent bootstrap leaves ordinary inventory available.
struct FormulaRuntime {
    // Enable only after the packaged services have passed the release qualification.
    static let released = true
    enum Unreleased: Error { case build, unsupported, reportingOnly }

    // A bootstrap can also belong to a reporting-only installation. Upgrading the package
    // must not advertise the operation reader on its behalf.
    static func enabled(in settings: String, owner: uid_t = 0) -> Bool {
        let directory = AgentFiles.openDirectory(settings)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == owner, info.st_mode & 0o022 == 0,
            AgentFiles.isAbsent("disable-formula-operations", in: directory),
            let marker = try? AgentFiles.read("enable-formula-operations", in: directory, owner: owner, forbidden: 0o7022, limit: 0)
        else { return false }
        return marker.isEmpty
    }

    let channel: FormulaChannel
    let store: LinuxPolicyStore
    let transport: any FormulaTransport
    let report: LinuxReport
    let binding: Data
    let bootstrap: Data

    static func supports(_ device: DeviceEnrollmentBindingV5, archiveProblem: String?) -> Bool {
        archiveProblem == nil && device.platform == "linux" && device.deviceIdentityCustody == "root-key-file-root-signer/v1"
            && device.homebrewPrefix == "/home/linuxbrew/.linuxbrew"
    }

    init(report: LinuxReport, device: DeviceEnrollmentBindingV5) throws {
        guard Self.released else { throw Unreleased.build }
        // Reporting-only devices do not need the worker tools. An existing journal
        // can still need reconciliation after a local stop.
        let enabled = Self.enabled(in: report.settings)
        if !enabled {
            guard Self.supports(device, archiveProblem: nil) else { throw Unreleased.unsupported }
            let directory = try report.state.openDirectory()
            defer { close(directory) }
            guard !AgentFiles.isAbsent(LinuxPolicyStore.name, in: directory) else { throw Unreleased.reportingOnly }
        }
        let archiveProblem = FormulaArchive.problem()
        if let problem = archiveProblem {
            FileHandle.standardError.write(Data((problem + "\n").utf8))
        }
        guard Self.supports(device, archiveProblem: archiveProblem) else { throw Unreleased.unsupported }
        guard let transport = report.transport as? any FormulaTransport,
            let binding = try report.state.read()
        else { throw FormulaJob.Refusal.unavailable }
        bootstrap = try PreviewFiles.bootstrap(in: report.settings)
        var store = try LinuxPolicyStore(files: report.state, device: device, bootstrap: bootstrap)
        store.formulaReader = true
        let pending = try store.recover()?.pending
        guard pending != nil || Self.enabled(in: report.settings) else { throw Unreleased.reportingOnly }
        channel = try FormulaChannel()
        self.store = store
        self.transport = transport
        self.report = report
        self.binding = binding
    }

    private func currentBinding() throws {
        guard try report.state.read() == binding, try PreviewFiles.bootstrap(in: report.settings) == bootstrap else { throw FormulaJob.Refusal.changed }
    }

    func run(session: KeptSession) async throws {
        let driver = FormulaExecutor(
            store: store, now: { UInt64(max(0, report.now().timeIntervalSince1970)) }, wait: { try await report.pause(1.1) },
            policy: {
                try currentBinding()
                let answer = try await transport.effectivePolicy(credential: session.acquireSession())
                guard answer.statusCode == 200 else { throw FormulaJob.Refusal.unavailable }
                return answer.body
            }, observe: channel.observe, resolve: channel.resolve,
            launch: { job, candidate, expires in
                try currentBinding()
                guard Self.enabled(in: report.settings) else { throw FormulaJob.Refusal.changed }
                try channel.launch(job, candidate, expires)
            },
            request: { route, body in
                let answer = try await transport.formula(route, body: body, credential: session.acquireSession())
                if case .poll = route, answer.statusCode == 204 { return Data() }
                if answer.statusCode == 409 { throw FormulaJob.Refusal.changed }
                guard answer.statusCode == 200, !answer.body.isEmpty else { throw FormulaJob.Refusal.unavailable }
                return answer.body
            }, currentDate: report.now, enabled: { Self.enabled(in: report.settings) })
        try await driver.run()
    }
}
#endif
