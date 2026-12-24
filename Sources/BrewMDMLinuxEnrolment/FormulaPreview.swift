#if os(Linux)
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
        guard ownsPrefix(service: service) else {
            throw Refusal(text: "The brewmdm service must own the standard prefix. Check its parent directories, links and write permissions.")
        }
        let directory = AgentFiles.openDirectory(settings)
        guard directory >= 0 else { throw Refusal(text: "The policy trust directory cannot be opened.") }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
            let trust = try? AgentFiles.read(
                "policy-bootstrap.json", in: directory, owner: 0, forbidden: 0o7022, limit: EffectivePolicyV2Generated.outerIngressBytes)
        else { throw Refusal(text: "The root-owned policy bootstrap is missing, unreadable or unsafe.") }
        guard let snapshot = try? LinuxReport.readSnapshot(directory: report, owner: 0) else {
            throw Refusal(text: "The local report snapshot is missing, unsafe or invalid.")
        }
        return try FormulaPreview.compare(policy, bootstrap: trust, device: device, inventory: snapshot, at: clock())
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
struct FormulaPreview {
    private let revision: UInt64
    private let issued: UInt64
    private let terms: EffectivePolicyPayloadV2
    private let ceilings: [VersionCeilingV1]
    private static let maximumAge: TimeInterval = 2 * 60 * 60

    static func compare(
        _ policy: Data, bootstrap: Data, device: DeviceEnrollmentBindingV5, inventory: HomebrewInventorySnapshotV2, at now: Date
    ) throws -> String {
        guard let epoch = device.expectedPolicyKeyEpoch, epoch > 0 else { throw Refusal(text: "The enrolment has no policy key epoch.") }
        let context = PolicyTrustBootstrapContextV2(
            instanceId: device.instanceId, deviceId: device.deviceId, activeDeviceKeyFingerprint: device.deviceKeyFingerprint,
            deviceAuthorityVersion: device.deviceAuthorityVersion, canonicalOrigin: device.origin, expectedPolicyKeyEpoch: epoch)
        guard let value = try? EffectivePolicyProtocolV2.decodeBootstrap(from: bootstrap),
            let pinned = try? EffectivePolicyProtocolV2.verifyBootstrap(value, context: context)
        else { throw Refusal(text: "The bootstrap signature or binding to this enrolment is invalid.") }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let collected = format.date(from: inventory.collectedAt), (0...maximumAge).contains(now.timeIntervalSince(collected)) else {
            throw Refusal(text: "Inventory is dated in the future or more than two hours old.")
        }
        guard inventory.content.installed.casks.isEmpty, inventory.content.outdated.casks.isEmpty,
            !inventory.content.catalogueMetadata.contains(where: { $0.kind == .cask })
        else { throw Refusal(text: "Linux inventory cannot include casks.") }
        let verified = try authenticate(policy, pinned: pinned, now: UInt64(max(0, now.timeIntervalSince1970)))
        guard (0...maximumAge).contains(now.timeIntervalSince1970 - TimeInterval(verified.issued)) else {
            throw Refusal(text: "Policy is dated in the future or more than two hours old.")
        }
        return try verified.describe(inventory)
    }

    private static func authenticate(_ bytes: Data, pinned: PolicyPinnedTrustV2, now: UInt64) throws -> Self {
        do {
            // Dispatch only. Each protocol decoder validates the original bytes, including duplicate keys.
            struct Header: Decodable { let protocolVersion: UInt64 }
            switch try JSONDecoder().decode(Header.self, from: bytes).protocolVersion {
            case 2:
                let envelope = try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(from: bytes)
                guard try EffectivePolicyProtocolV2.verifyEffectivePolicy(envelope, pinned: pinned) else {
                    throw EffectivePolicyProtocolError.invalidSignature
                }
                return Self(revision: envelope.effectiveRevision, issued: envelope.issuedAt, terms: envelope.payload, ceilings: [])
            case 11:
                let envelope = try EffectivePolicyProtocolV11.authenticate(bytes, capabilities: ScriptAuthorityV3.readerSet, pinned: pinned, now: now).envelope
                let payload = envelope.payload
                return Self(
                    revision: envelope.effectiveRevision, issued: envelope.issuedAt,
                    terms: .init(
                        formulae: payload.formulae, casks: payload.casks, forbiddenLicences: payload.forbiddenLicences,
                        forbiddenPackages: payload.forbiddenPackages, allowedTaps: payload.allowedTaps, upgradeSafety: payload.upgradeSafety),
                    ceilings: payload.versionCeilings ?? [])
            case 12:
                let envelope = try EffectivePolicyProtocolV12.authenticate(bytes, capabilities: CombinedPolicyV12.readerSet, pinned: pinned, now: now).envelope
                let payload = envelope.payload
                return Self(
                    revision: envelope.effectiveRevision, issued: envelope.issuedAt,
                    terms: .init(
                        formulae: payload.formulae, casks: payload.casks, forbiddenLicences: payload.forbiddenLicences,
                        forbiddenPackages: payload.forbiddenPackages, allowedTaps: payload.allowedTaps, upgradeSafety: payload.upgradeSafety),
                    ceilings: payload.versionCeilings ?? [])
            default: throw Refusal(text: "Unsupported policy version. Supply a signed v2, v11 or v12 envelope.")
            }
        } catch let problem as Refusal {
            throw problem
        } catch EffectivePolicyProtocolError.invalidTrust {
            throw Refusal(text: "The policy does not match this device, server, key epoch or validity period.")
        } catch EffectivePolicyProtocolError.invalidSignature {
            throw Refusal(text: "The policy signature is invalid.")
        } catch {
            throw Refusal(text: "The signed policy is malformed or its content does not match its digest.")
        }
    }

    private func describe(_ snapshot: HomebrewInventorySnapshotV2) throws -> String {
        let forbidden = terms.forbiddenPackages ?? []
        let safety = terms.upgradeSafety?.packages ?? []
        guard terms.casks == EffectivePolicyRulesV2(admission: .open, allowed: [], required: [], prohibited: []),
            !forbidden.contains(where: { $0.kind == .cask }), !safety.contains(where: { $0.package.kind == .cask }),
            !ceilings.contains(where: { $0.package.kind == .cask })
        else { throw Refusal(text: "Linux cannot preview a policy with cask terms.") }
        let installed = try Set(
            snapshot.content.installed.formulae.map { formula in
                guard let tap = formula.identity.tap else { throw Refusal(text: "An installed formula has no verified tap.") }
                return "\(tap)/\(formula.identity.token)"
            })
        let rules = terms.formulae
        var lines = [
            "Offline formula preview for revision \(revision). No changes made. The server may have a newer policy.",
            "Inventory collected at \(snapshot.collectedAt). Formula admission is \(rules.admission.rawValue).",
        ]
        func show(_ label: String, _ names: [String]) {
            for name in names { lines.append("\(label) \(name) (\(installed.contains(name) ? "installed" : "absent"))") }
        }
        show("Required", rules.required)
        show("Allowed", rules.allowed)
        show("Prohibited", rules.prohibited)
        show("Forbidden", forbidden.map(\.identity))
        for limit in ceilings { lines.append("Maximum version for \(limit.package.identity) is \(limit.maximumVersion)") }
        if let taps = terms.allowedTaps { lines.append("Allowed taps [\(taps.joined(separator: ", "))]") }
        for licence in terms.forbiddenLicences ?? [] { lines.append("Forbidden licence \(licence)") }
        lines.append("Presence only. This does not check installability, upgrades, version locks, scripts or compliance.")
        return lines.joined(separator: "\n")
    }
}
#endif
