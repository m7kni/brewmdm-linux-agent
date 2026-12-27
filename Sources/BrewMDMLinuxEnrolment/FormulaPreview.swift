#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

private typealias Refusal = EnrolmentCommand.Problem

/// Fixed local inputs. The policy on standard input cannot supply its own trust root or select a prefix.
struct PreviewFiles {
    var root = "/"
    var report = LinuxReport.directory
    var clock: () -> Date = { Date() }

    func compare(_ policy: Data, device: DeviceEnrollmentBindingV5, settings: String, service: uid_t) throws -> String {
        guard device.platform == "linux", device.deviceIdentityCustody == "root-key-file-root-signer/v1",
            device.homebrewPrefix == "/home/linuxbrew/.linuxbrew"
        else { throw Refusal(text: "The enrolment does not name the Linux signer and standard Homebrew prefix.") }
        guard ownsPrefix(service: service) || (root == "/" && FormulaRole.worker.user.map { ownsPrefix(service: $0) } == true) else {
            throw Refusal(text: "The observer or dedicated formula service must own the standard prefix. Check its parent directories, links and write permissions.")
        }
        let trust = try Self.bootstrap(in: settings)
        guard let snapshot = try? LinuxReport.readSnapshot(directory: report, owner: 0) else {
            throw Refusal(text: "The local report snapshot is missing, unsafe or invalid.")
        }
        return try FormulaPreview.compare(policy, bootstrap: trust, device: device, inventory: snapshot, at: clock()) {
            let directory = AgentFiles.openDirectory(settings)
            guard directory >= 0 else { throw Refusal(text: "Cannot open the lock directory.") }
            defer { close(directory) }
            guard
                let bytes = try? AgentFiles.read(
                    "version-lock.json", in: directory, owner: 0, forbidden: 0o7022, limit: Int(VersionLockVisibilityLimitsV1.manifestIngressBytes))
            else { throw Refusal(text: "The assigned lock requires a readable, root-owned version-lock.json in the settings directory.") }
            return bytes
        }
    }

    static func bootstrap(in settings: String) throws -> Data {
        let directory = AgentFiles.openDirectory(settings)
        guard directory >= 0 else { throw Refusal(text: "The policy trust directory cannot be opened.") }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
            let trust = try? AgentFiles.read(
                "policy-bootstrap.json", in: directory, owner: 0, forbidden: 0o7022, limit: EffectivePolicyV2Generated.outerIngressBytes)
        else { throw Refusal(text: "The root-owned policy bootstrap is missing, unreadable or unsafe.") }
        return trust
    }

    /// Walk from / without following even an intermediate link. Another account must not be able to replace the prefix.
    func ownsPrefix(service: uid_t) -> Bool {
        guard service != 0, service != uid_t.max else { return false }
        var directory = AgentFiles.openDirectory(root)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        for name in ["home", "linuxbrew", ".linuxbrew"] {
            let next = openat(directory, name, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard next >= 0 else { return false }
            close(directory)
            directory = next
            guard fstat(directory, &info) == 0, info.st_uid == 0 || info.st_uid == service, info.st_mode & 0o022 == 0 else { return false }
        }
        return info.st_uid == service
    }
}

/// Only the signed formula terms are compared. A preview never establishes a revision floor or authorises a write.
enum FormulaPreview {
    private static let maximumAge: TimeInterval = 2 * 60 * 60

    static func verifiedTerms(
        _ policy: Data, bootstrap: Data, device: DeviceEnrollmentBindingV5, inventory: HomebrewInventorySnapshotV2, at now: Date, reportingOnly: Bool = false
    ) throws -> SignedPolicyPreview {
        guard inventory.content.installed.casks.isEmpty, inventory.content.outdated.casks.isEmpty,
            !inventory.content.catalogueMetadata.contains(where: { $0.kind == .cask })
        else { throw Refusal(text: "Linux inventory cannot include casks.") }
        let terms: SignedPolicyPreview
        do {
            if reportingOnly {
                terms = try SignedPolicyPreview(
                    reportingPolicy: policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now, maximumInventoryAge: maximumAge)
            } else {
                terms = try SignedPolicyPreview(
                    policy: policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now, maximumAge: maximumAge)
            }
        } catch {
            throw Refusal(text: reason(error))
        }
        let safety = terms.upgradeSafety?.packages ?? []
        guard terms.casks == EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: []),
            !terms.forbiddenPackages.contains(where: { $0.kind == .cask }), !safety.contains(where: { $0.package.kind == .cask }),
            !terms.versionCeilings.contains(where: { $0.package.kind == .cask })
        else { throw Refusal(text: "Linux cannot preview a policy with cask terms.") }
        return terms
    }

    static func compare(
        _ policy: Data, bootstrap: Data, device: DeviceEnrollmentBindingV5, inventory: HomebrewInventorySnapshotV2, at now: Date,
        manifest: () throws -> Data = { throw Refusal(text: "The assigned lock manifest is missing.") }
    ) throws -> String {
        let terms = try verifiedTerms(policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now)
        let rules = terms.formulae
        var lines = [
            "Offline formula preview for revision \(terms.revision). No changes made. The server may have a newer policy.",
            "Inventory collected at \(inventory.collectedAt). Formula admission is \(rules.admission.rawValue).",
        ]
        func show(_ label: String, _ names: [String]) {
            for name in names { lines.append("\(label) \(name) (\(terms.installedFormulae.contains(name) ? "installed" : "absent"))") }
        }
        show("Required", rules.required)
        show("Allowed", rules.allowed)
        show("Prohibited", rules.prohibited)
        show("Forbidden", terms.forbiddenPackages.map(\.identity))
        for limit in terms.versionCeilings { lines.append("Maximum version for \(limit.package.identity) is \(limit.maximumVersion)") }
        if let taps = terms.allowedTaps { lines.append("Allowed taps [\(taps.joined(separator: ", "))]") }
        for licence in terms.forbiddenLicences { lines.append("Forbidden licence \(licence)") }
        if let assignment = terms.versionLockAssignment {
            lines.append(try LinuxLockPreview.render(manifest(), assignment: assignment))
        }
        lines.append("Presence only. This does not check installability, upgrades, scripts or compliance.")
        return lines.joined(separator: "\n")
    }

    private static func reason(_ error: SignedPolicyPreview.Refusal) -> String {
        switch error {
        case .missingKeyEpoch: "The enrolment has no policy key epoch."
        case .invalidBootstrap: "The bootstrap signature or binding to this enrolment is invalid."
        case .inventoryTime: "Inventory is dated in the future or more than two hours old."
        case .policyTime: "Policy is dated in the future or more than two hours old."
        case .unsupportedVersion: "Unsupported policy version. Supply a signed v2, v11 or v12 envelope."
        case .invalidTrust: "The policy does not match this device, server, key epoch or validity period."
        case .invalidSignature: "The policy signature is invalid."
        case .invalidPolicy: "The signed policy is malformed or its content does not match its digest."
        case .missingTap: "An installed formula has no verified tap."
        }
    }
}
#endif
