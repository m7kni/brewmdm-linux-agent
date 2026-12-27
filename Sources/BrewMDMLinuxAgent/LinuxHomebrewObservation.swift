#if os(Linux)
import BrewMDMBuild
import BrewMDMProtocol
import Foundation
import Glibc
import Synchronization

/// Reads the default Linux Homebrew installation without enrolling or uploading.
public enum LinuxHomebrewObservation {
    private static let agentVersion: String = {
        // Read the version installed alongside the private runtime, not a caller-provided setting.
        let path = "/usr/lib/brewmdm/version"
        let release = #"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z"#
        guard let version = (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .newlines),
            version.utf8.count <= HomebrewInventoryLimits.maximumStringUTF8Bytes,
            version.range(of: release, options: .regularExpression) != nil
        else { return "0.0.0-dev" }
        return version
    }()

    private static let prefix = "/home/linuxbrew/.linuxbrew"
    private static let stagedCache = "/var/cache/brewmdm/homebrew"
    // Homebrew's own default age limit for its API metadata.
    private static let maximumMetadataAge: TimeInterval = 7 * 24 * 60 * 60

    typealias ReceiptTap = (_ cellar: String, _ formula: String, _ version: String) throws -> String

    /// Returns a verified snapshot, or throws when the local facts are unavailable.
    public static func collect() throws -> HomebrewInventorySnapshotV1 {
        try collect(onTimings: { _ in })
    }

    package static func collectTimed(onTimings: (ObservationTimings) -> Void) throws -> HomebrewInventorySnapshotV1 {
        try collect(onTimings: onTimings)
    }

    private static func collect(onTimings: (ObservationTimings) -> Void) throws -> HomebrewInventorySnapshotV1 {
        guard geteuid() != 0 else { throw Unavailable.rootAccount }
        try requireInstallation(at: Date())
        let environment = probeEnvironment()
        return try collect(at: Date(), receiptTap: readReceiptTap, onTimings: onTimings) { try capture($0, environment: environment) }
    }

    /// Returns validated v2 wire bytes without a trailing newline. Does not send or store them.
    public static func collectSnapshot() throws -> Data {
        try collectSnapshot(onTimings: { _ in })
    }

    package static func collectSnapshotLine() throws -> Data {
        try snapshotLine(from: try collectSnapshot())
    }

    package static func collectSnapshotLineTimed(onTimings: (ObservationTimings) -> Void) throws -> Data {
        try snapshotLine(from: try collectSnapshot(onTimings: onTimings))
    }

    private static func collectSnapshot(onTimings: (ObservationTimings) -> Void) throws -> Data {
        guard geteuid() != 0 else { throw Unavailable.rootAccount }
        try requireInstallation(at: Date())
        let environment = probeEnvironment()
        return try collectSnapshot(at: Date(), receiptTap: readReceiptTap, onTimings: onTimings) { try capture($0, environment: environment) }
    }

    private static func snapshotLine(from body: Data) throws -> Data {
        var line = body
        guard line.count < HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes else { throw Unavailable.output }
        line.append(0x0A)
        return line
    }

    package static func formulaList(outdatedOnly: Bool) throws -> Data {
        let snapshot = try JSONDecoder().decode(HomebrewInventorySnapshotV2.self, from: collectSnapshot())
        return try Data(LinuxFormulaList.render(snapshot.content, outdatedOnly: outdatedOnly).utf8)
    }

    package static func encodeLine(_ snapshot: HomebrewInventorySnapshotV1) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var data = try encoder.encode(snapshot)
        guard data.count < HomebrewInventoryLimits.maximumSnapshotEncodedBytes else { throw Unavailable.output }
        data.append(0x0A)
        return data
    }

    package struct ProbeTiming: Codable, Equatable, Sendable {
        package let probe: String
        package let wave: Int
        package let durationMilliseconds: Double
        package let outputBytes: Int?
        package let succeeded: Bool
    }

    package struct ObservationTimings: Codable, Equatable, Sendable {
        package let format: String
        package let mode: String
        package let totalMilliseconds: Double
        package let probes: [ProbeTiming]
    }

    enum Probe: Equatable, Sendable {
        case version, installed, formulaNames, outdated, cellar
        case catalogue([String])

        var name: String {
            switch self {
            case .version: "version"
            case .installed: "installed"
            case .formulaNames: "formulaNames"
            case .outdated: "outdated"
            case .cellar: "cellar"
            case .catalogue: "catalogue"
            }
        }

        var arguments: [String] {
            switch self {
            case .version: ["--version"]
            case .installed: ["info", "--json=v2", "--installed"]
            case .formulaNames: ["list", "--formula", "-1"]
            case .outdated: ["outdated", "--json=v2"]
            case .cellar: ["--cellar"]
            case .catalogue(let names): ["info", "--json=v2", "--formula", "--"] + names
            }
        }

        var maximumBytes: Int {
            switch self {
            case .version, .cellar: 64 * 1024
            case .installed, .outdated, .catalogue: 64 * 1024 * 1024
            case .formulaNames: HomebrewInventoryLimits.maximumContentEncodedBytes
            }
        }
    }

    enum Unavailable: Error, Equatable, CustomStringConvertible {
        case rootAccount, homebrew, staleMetadata, futureMetadata, version, inventory, output

        var description: String {
            switch self {
            case .rootAccount: "observation must run as an unprivileged account"
            case .homebrew: "Homebrew is not executable at the default Linux prefix"
            case .futureMetadata: "staged Homebrew metadata is dated in the future"
            case .staleMetadata: "staged Homebrew metadata is more than seven days old"
            case .version: "Homebrew version could not be read"
            case .inventory: "Homebrew inventory could not be read or was incomplete"
            case .output: "inventory did not fit the snapshot wire limits"
            }
        }
    }

    static func collect(
        at date: Date,
        receiptTap: ReceiptTap,
        onTimings: (ObservationTimings) -> Void = { _ in },
        run: @escaping @Sendable (Probe) throws -> Data
    ) throws -> HomebrewInventorySnapshotV1 {
        let clock = ContinuousClock()
        let started = clock.now
        var probeTimings: [ProbeTiming] = []
        defer {
            let total = milliseconds(started.duration(to: clock.now))
            onTimings(ObservationTimings(format: "v1", mode: "parallel", totalMilliseconds: total, probes: probeTimings))
        }

        let wave1 = runWave([.version, .installed, .formulaNames, .cellar], wave: 1, run: run)
        probeTimings.append(contentsOf: wave1.timings)
        let versions = try validatedVersion(wave1.results[0]).versions

        do {
            let content = try LinuxAgentCore.InventorySource.decodeAndProject(try wave1.results[1].get())
            _ = try verifiedCatalogue(
                content,
                probes: (formulaNames: wave1.results[2], cellar: wave1.results[3]),
                receiptTap: receiptTap,
                timings: &probeTimings,
                run: run
            )
            let snapshot = HomebrewInventorySnapshotV1(
                collectedAt: collectionTime(date),
                agentVersion: agentVersion,
                sourceVersions: versions,
                content: content,
                contentHash: try HomebrewInventoryConformance.contentHash(for: content)
            )
            try HomebrewInventoryConformance.verify(snapshot)
            return snapshot
        } catch {
            throw Unavailable.inventory
        }
    }

    static func collectSnapshot(
        at date: Date,
        receiptTap: ReceiptTap,
        onTimings: (ObservationTimings) -> Void = { _ in },
        run: @escaping @Sendable (Probe) throws -> Data
    ) throws -> Data {
        let clock = ContinuousClock()
        let started = clock.now
        var probeTimings: [ProbeTiming] = []
        defer {
            let total = milliseconds(started.duration(to: clock.now))
            onTimings(ObservationTimings(format: "v2", mode: "parallel", totalMilliseconds: total, probes: probeTimings))
        }

        let wave1 = runWave([.version, .installed, .outdated, .formulaNames, .cellar], wave: 1, run: run)
        probeTimings.append(contentsOf: wave1.timings)
        let versionOutput = try validatedVersion(wave1.results[0]).output
        do {
            let body = try LinuxAgentCore.InventorySource.encodeSnapshot(
                installedJSON: try wave1.results[1].get(),
                outdatedJSON: try wave1.results[2].get(),
                versionOutput: versionOutput,
                collectedAt: collectionTime(date),
                agentVersion: agentVersion,
                endpointUpdateVariant: BrewMDMAgentBuild.variant.endpointUpdateVariant
            )
            // Reuse the pinned encoder's installed projection for the Linux completeness checks.
            var snapshot = try JSONDecoder().decode(HomebrewInventorySnapshotV2.self, from: body)
            guard
                let catalogue = try verifiedCatalogue(
                    snapshot.content.installed,
                    probes: (formulaNames: wave1.results[3], cellar: wave1.results[4]),
                    receiptTap: receiptTap,
                    timings: &probeTimings,
                    run: run
                )
            else { return body }
            // The lookup used the receipt's tap. A bare token or the installed keg's recipe alone
            // cannot establish the version and bottle that this host's catalogue offers.
            let details = try LinuxAgentCore.InventorySource.decodeCatalogueMetadata(catalogue)
            snapshot.content.catalogueMetadata = details.filter { entry in
                guard entry.kind == .formula, let version = entry.availableVersion, !version.isEmpty else { return false }
                // Some installed taps are valid in Homebrew but outside the policy identity grammar.
                return (try? canonicalizeHomebrewPackageReferencesV1([.init(kind: .formula, identity: entry.identity)])) != nil
            }
            guard !snapshot.content.catalogueMetadata.isEmpty else { return body }
            // Optional presentation fields can exceed the protocol limits. In that case keep the
            // original verified installed and outdated evidence, without a partial catalogue.
            guard let hash = try? HomebrewInventoryConformance.contentHash(for: snapshot.content) else { return body }
            snapshot.contentHash = hash
            let enriched = try JSONEncoder().encode(snapshot)
            guard enriched.count < HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes,
                (try? HomebrewInventoryConformance.decodeSnapshotV2(from: enriched)) != nil
            else { return body }
            return enriched
        } catch {
            throw Unavailable.inventory
        }
    }

    private static func validatedVersion(_ result: Result<Data, Error>) throws -> (output: Data, versions: HomebrewInventorySourceVersionsV1) {
        do {
            let output = try result.get()
            // Keep the version diagnostic ahead of inventory probes, as for v1.
            let versions = try LinuxAgentCore.InventorySource.parseVersions(output)
            return (output, versions)
        } catch let error as Unavailable {
            throw error
        } catch {
            throw Unavailable.version
        }
    }

    private static func runWave(
        _ probes: [Probe],
        wave: Int,
        run: @escaping @Sendable (Probe) throws -> Data
    ) -> (results: [Result<Data, Error>], timings: [ProbeTiming]) {
        guard !probes.isEmpty else { return ([], []) }
        if probes.count == 1 {
            let outcome = timedOutcome(probes[0], wave: wave, run: run)
            return ([outcome.result], [outcome.timing])
        }
        let slots = Mutex<[(result: Result<Data, Error>, timing: ProbeTiming)?]>(Array(repeating: nil, count: probes.count))
        let done = DispatchSemaphore(value: 0)
        for index in 1..<probes.count {
            let probe = probes[index]
            Thread.detachNewThread {
                let outcome = timedOutcome(probe, wave: wave, run: run)
                slots.withLock { $0[index] = outcome }
                done.signal()
            }
        }
        let firstOutcome = timedOutcome(probes[0], wave: wave, run: run)
        slots.withLock { $0[0] = firstOutcome }
        for _ in 1..<probes.count {
            done.wait()
        }
        let completed = slots.withLock { $0.compactMap { $0 } }
        return (completed.map(\.result), completed.map(\.timing))
    }

    private static func timedOutcome(
        _ probe: Probe,
        wave: Int,
        run: @Sendable (Probe) throws -> Data
    ) -> (result: Result<Data, Error>, timing: ProbeTiming) {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let data = try run(probe)
            let elapsed = milliseconds(started.duration(to: clock.now))
            return (
                .success(data),
                ProbeTiming(probe: probe.name, wave: wave, durationMilliseconds: elapsed, outputBytes: data.count, succeeded: true)
            )
        } catch {
            let elapsed = milliseconds(started.duration(to: clock.now))
            return (
                .failure(error),
                ProbeTiming(probe: probe.name, wave: wave, durationMilliseconds: elapsed, outputBytes: nil, succeeded: false)
            )
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1_000_000_000_000_000.0
    }

    private static func verifiedCatalogue(
        _ content: HomebrewInventoryContentV1,
        probes: (formulaNames: Result<Data, Error>, cellar: Result<Data, Error>),
        receiptTap: ReceiptTap,
        timings: inout [ProbeTiming],
        run: @escaping @Sendable (Probe) throws -> Data
    ) throws -> Data? {
        // `info --installed` can omit a rack. `list` can enumerate racks without metadata.
        guard content.casks.isEmpty,
            let names = String(data: try probes.formulaNames.get(), encoding: .utf8),
            names.split(separator: "\n").map(String.init).sorted() == content.formulae.map(\.identity.token).sorted()
        else { throw Unavailable.inventory }
        guard !content.formulae.isEmpty else { return nil }

        // Use Homebrew's default Cellar locations only. A namesake from another tap can match
        // the rack and outdated probes, so confirm each keg's original tap before querying.
        let location = try probes.cellar.get()
        let defaultCellars = ["\(prefix)/Cellar", "\(prefix)/Homebrew/Cellar"]
        guard let cellar = defaultCellars.first(where: { Data("\($0)\n".utf8) == location }) else { throw Unavailable.inventory }
        let qualifiedNames = try content.formulae.map { formula in
            try catalogueName(for: formula, cellar: cellar, receiptTap: receiptTap)
        }
        let wave2 = runWave([.catalogue(qualifiedNames)], wave: 2, run: run)
        timings.append(contentsOf: wave2.timings)
        let catalogue = try wave2.results[0].get()
        guard try LinuxAgentCore.InventorySource.decodeAndProject(catalogue) == content else { throw Unavailable.inventory }
        return catalogue
    }

    private static func catalogueName(
        for formula: HomebrewInventoryFormulaV1,
        cellar: String,
        receiptTap: ReceiptTap
    ) throws -> String {
        let token = formula.identity.token
        guard let tap = formula.identity.tap, !formula.installed.isEmpty else { throw Unavailable.inventory }
        let name = "\(tap)/\(token)"
        // Older Homebrew accepts '+' in a checkout repository name. Validate the local
        // components here; the receipt and Homebrew's named lookup still have to agree.
        guard name.range(of: #"\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.+-]+/[A-Za-z0-9_+@.-]+\z"#, options: .regularExpression) != nil,
            !name.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Unavailable.inventory }
        for keg in formula.installed {
            let version = keg.version
            guard version != ".", version != "..", !version.utf8.contains(0), !version.contains("/"),
                try receiptTap(cellar, token, version).utf8.elementsEqual(tap.utf8)
            else { throw Unavailable.inventory }
        }
        return name
    }

    private static func readReceiptTap(cellar: String, formula: String, version: String) throws -> String {
        let dirFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        // The administrator may place the Cellar on another filesystem. Do not follow links
        // from racks, kegs or receipts within that trusted Cellar.
        let cellarFD = open(cellar, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard cellarFD >= 0 else { throw Unavailable.inventory }
        defer { close(cellarFD) }
        let rackFD = openat(cellarFD, formula, dirFlags)
        guard rackFD >= 0 else { throw Unavailable.inventory }
        defer { close(rackFD) }
        let kegFD = openat(rackFD, version, dirFlags)
        guard kegFD >= 0 else { throw Unavailable.inventory }
        defer { close(kegFD) }
        let receiptFD = openat(kegFD, "INSTALL_RECEIPT.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard receiptFD >= 0 else { throw Unavailable.inventory }
        let receipt = FileHandle(fileDescriptor: receiptFD, closeOnDealloc: true)
        defer { try? receipt.close() }

        let limit = 4 * 1024 * 1024
        var info = stat()
        guard fstat(receiptFD, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size <= limit
        else { throw Unavailable.inventory }
        var data = Data()
        while let chunk = try receipt.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            guard chunk.count <= limit - data.count else { throw Unavailable.inventory }
            data.append(chunk)
        }
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let source = document["source"] as? [String: Any], let tap = source["tap"] as? String
        else { throw Unavailable.inventory }
        return tap
    }

    private static func collectionTime(_ date: Date) -> String {
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return clock.string(from: date)
    }

    static func probeEnvironment() -> [String: String] {
        var environment = [
            "HOME": "/nonexistent",
            "PATH": "/usr/bin:/bin",
            "LC_ALL": "C.UTF-8",
            "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_ASK": "1",
            "HOMEBREW_NO_AUTO_UPDATE": "1",
            // Homebrew's Ruby load cache writes under its cache directory, which the observer cannot.
            "HOMEBREW_NO_BOOTSNAP": "1",
        ]
        // Homebrew 7 can omit an untrusted tap from both installed and outdated JSON.
        // Only use a separately provisioned observer grant, never the caller's profile.
        let config = "/etc/brewmdm"
        let directory = "\(config)/homebrew"
        if protected(config, type: mode_t(S_IFDIR)), protected(directory, type: mode_t(S_IFDIR)),
            protected("\(directory)/trust.json", type: mode_t(S_IFREG))
        {
            environment["XDG_CONFIG_HOME"] = config
        }
        let cache = stagedCache
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: "\(cache)/api", isDirectory: &isDirectory), isDirectory.boolValue {
            environment["HOMEBREW_CACHE"] = cache
        } else {
            environment["HOMEBREW_NO_INSTALL_FROM_API"] = "1"
        }
        return environment
    }

    private static func protected(_ path: String, type: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == type
            && info.st_uid == 0 && info.st_mode & 0o022 == 0
    }

    private static func requireInstallation(at date: Date) throws {
        let files = FileManager.default
        // Staged metadata can outlive the installation. Check the prerequisite first.
        guard files.isExecutableFile(atPath: "\(prefix)/bin/brew") else { throw Unavailable.homebrew }
        // Old metadata would report outdated formulae as current. Homebrew keeps the download
        // time as the file's modification time. Without the file, the probes decide.
        let directory = "\(stagedCache)/api/internal"
        // A refresh for another architecture says nothing about the index Homebrew uses.
        #if arch(arm64)
        let native = "packages.arm64_linux.jws.json"
        #else
        let native = "packages.x86_64_linux.jws.json"
        #endif
        let indexes = ((try? files.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.hasPrefix("packages.") && $0.hasSuffix(".jws.json") }
        // For an unfamiliar naming scheme require every candidate to be fresh.
        let dates = (indexes.contains(native) ? [native] : indexes)
            .compactMap { (try? files.attributesOfItem(atPath: "\(directory)/\($0)"))?[.modificationDate] as? Date }
        if dates.contains(where: { date.timeIntervalSince($0) > maximumMetadataAge }) { throw Unavailable.staleMetadata }
        if dates.contains(where: { $0 > date }) { throw Unavailable.futureMetadata }
    }

    private static func capture(_ probe: Probe, environment: [String: String]) throws -> Data {
        let brew = "\(prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else { throw Unavailable.homebrew }
        let failure: Unavailable = probe == .version ? .version : .inventory
        let process = Process()
        let stdout = Pipe()
        let reader = stdout.fileHandleForReading
        defer { try? reader.close() }
        process.executableURL = URL(fileURLWithPath: brew)
        process.arguments = probe.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            var output = Data()
            while let chunk = try reader.read(upToCount: min(64 * 1024, probe.maximumBytes + 1 - output.count)),
                !chunk.isEmpty
            {
                guard chunk.count <= probe.maximumBytes - output.count else { throw failure }
                output.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw failure }
            return output
        } catch {
            if process.isRunning { process.terminate() }
            throw failure
        }
    }
}
#endif
