#if os(Linux)
import BrewMDMEnrollmentCore
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Glibc

/// Evaluates the local host switch and stop file under `/etc/brewmdm`.
package enum UbuntuUpdaterSwitch {
    package static let enableMarkerName = "enable-ubuntu-security-updates"
    package static let stopFileName = "disable-ubuntu-security-updates"

    package static func evaluate(settingsDirectory: String = "/etc/brewmdm", rootOwner: uid_t = 0) -> String {
        let directory = UbuntuUpdaterFiles.openDirectory(settingsDirectory)
        guard directory >= 0 else { return UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == rootOwner, info.st_mode & 0o022 == 0 else {
            return UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted
        }
        if !UbuntuUpdaterFiles.isAbsent(stopFileName, in: directory) {
            return UbuntuSecurityUpdateVocabularyV1.switchStateDisabledStopFile
        }
        do {
            guard
                let marker = try UbuntuUpdaterFiles.readRegular(
                    enableMarkerName, in: directory, owner: rootOwner, forbidden: 0o7022, limit: 0),
                marker.isEmpty
            else {
                return UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted
            }
            return UbuntuSecurityUpdateVocabularyV1.switchStateEnabled
        } catch {
            return UbuntuSecurityUpdateVocabularyV1.switchStateDisabledNotGranted
        }
    }
}

/// Active verified host enrolment identity used to scope retained update results.
package struct UbuntuUpdaterEnrolmentIdentity: Equatable, Sendable {
    package var instanceId: String
    package var deviceId: String
    package var deviceKeySha256: String

    package init(instanceId: String, deviceId: String, deviceKeySha256: String) {
        self.instanceId = instanceId
        self.deviceId = deviceId
        self.deviceKeySha256 = deviceKeySha256
    }

    package func matches(_ result: UbuntuSecurityUpdateResultV1) -> Bool {
        result.instanceId == instanceId
            && result.deviceId == deviceId
            && result.deviceKeySha256 == deviceKeySha256
    }
}

/// Resolved server signing key and host identity trust anchor for the root updater.
package struct UbuntuUpdaterTrustSnapshot: Equatable, Sendable {
    package var trustState: String
    package var trust: UbuntuSecurityUpdateTrustV1?
    package var keyFingerprint: String?
    package var identity: UbuntuUpdaterEnrolmentIdentity?

    package init(
        trustState: String,
        trust: UbuntuSecurityUpdateTrustV1? = nil,
        keyFingerprint: String? = nil,
        identity: UbuntuUpdaterEnrolmentIdentity? = nil
    ) {
        self.trustState = trustState
        self.trust = trust
        self.keyFingerprint = keyFingerprint
        self.identity = identity
    }
}

/// Loads host identity and root-pinned server signing key without trusting the unprivileged daemon.
package struct UbuntuUpdaterTrustLoader: Sendable {
    package static let policyRootName = "policy-root.json"
    package static let policyBootstrapName = "policy-bootstrap.json"
    package static let agentSettingsName = "agent.json"
    package static let publicKeyName = "device-key.public.v1"
    package static let bindingName = "enrolment-binding.v5"
    private static let publicPointBytes = 65
    private static let settingsLimit = 4096

    package var settingsDirectory = "/etc/brewmdm"
    package var identityDirectory = "/var/lib/brewmdm-identity"
    package var enrolmentDirectory = "/var/lib/brewmdm"
    package var osReleasePath = "/etc/os-release"
    package var rootOwner: uid_t = 0
    package var daemonOwner: uid_t?

    package init(
        settingsDirectory: String = "/etc/brewmdm",
        identityDirectory: String = "/var/lib/brewmdm-identity",
        enrolmentDirectory: String = "/var/lib/brewmdm",
        osReleasePath: String = "/etc/os-release",
        rootOwner: uid_t = 0,
        daemonOwner: uid_t? = nil
    ) {
        self.settingsDirectory = settingsDirectory
        self.identityDirectory = identityDirectory
        self.enrolmentDirectory = enrolmentDirectory
        self.osReleasePath = osReleasePath
        self.rootOwner = rootOwner
        self.daemonOwner = daemonOwner
    }

    package func load() -> UbuntuUpdaterTrustSnapshot {
        guard UbuntuUpdaterFiles.isSupportedHost(osReleasePath: osReleasePath) else {
            return UbuntuUpdaterTrustSnapshot(trustState: UbuntuSecurityUpdateVocabularyV1.trustStateUnsupportedHost)
        }
        let settingsFD = UbuntuUpdaterFiles.openDirectory(settingsDirectory)
        guard settingsFD >= 0 else {
            return UbuntuUpdaterTrustSnapshot(trustState: UbuntuSecurityUpdateVocabularyV1.trustStateIdentityUnavailable)
        }
        defer { close(settingsFD) }
        var settingsStat = stat()
        guard fstat(settingsFD, &settingsStat) == 0, settingsStat.st_uid == rootOwner, settingsStat.st_mode & 0o022 == 0 else {
            return UbuntuUpdaterTrustSnapshot(trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid)
        }
        guard let identity = loadIdentity(settingsFD: settingsFD) else {
            return UbuntuUpdaterTrustSnapshot(trustState: UbuntuSecurityUpdateVocabularyV1.trustStateIdentityUnavailable)
        }
        return loadServerKey(settingsFD: settingsFD, identity: identity)
    }

    private struct VerifiedIdentity {
        let origin: EnrollmentOrigin
        let device: DeviceEnrollmentBindingV5
        let deviceKeySha256: String
    }

    private struct SettingsPayload: Decodable {
        let server: String
    }

    private func loadIdentity(settingsFD: Int32) -> VerifiedIdentity? {
        guard
            let settingsBytes = try? UbuntuUpdaterFiles.readRegular(
                Self.agentSettingsName, in: settingsFD, owner: rootOwner, forbidden: 0o022, limit: Self.settingsLimit),
            let settings = try? JSONDecoder().decode(SettingsPayload.self, from: settingsBytes),
            let url = URL(string: settings.server),
            let origin = try? EnrollmentOrigin(url),
            origin.url.absoluteString == settings.server,
            let context = try? EnrollmentDeclaredCustody.linuxRootSigner.bindingContext(origin: origin)
        else { return nil }

        let identityFD = UbuntuUpdaterFiles.openDirectory(identityDirectory)
        guard identityFD >= 0 else { return nil }
        defer { close(identityFD) }
        var identityStat = stat()
        guard fstat(identityFD, &identityStat) == 0, identityStat.st_uid == rootOwner, identityStat.st_mode & 0o077 == 0,
            let publicPoint = try? UbuntuUpdaterFiles.readRegular(
                Self.publicKeyName, in: identityFD, owner: rootOwner, forbidden: 0o7177, limit: Self.publicPointBytes),
            publicPoint.count == Self.publicPointBytes
        else { return nil }

        let publicKeyB64 = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(publicPoint)
        guard let deviceKeySha256 = try? UbuntuSecurityUpdateProtocolV1.deviceKeySHA256(publicKey: publicKeyB64) else {
            return nil
        }

        let bindingOwner = resolvedDaemonOwner()
        guard let bindingOwner else { return nil }
        let enrolmentFD = UbuntuUpdaterFiles.openDirectory(enrolmentDirectory)
        guard enrolmentFD >= 0 else { return nil }
        defer { close(enrolmentFD) }
        guard
            let recordBytes = try? UbuntuUpdaterFiles.readRegular(
                Self.bindingName, in: enrolmentFD, owner: bindingOwner, forbidden: 0o7177,
                limit: DeviceEnrollmentBindingV5Limits.recordBytes),
            let device = try? DeviceEnrollmentBindingProtocolV5.openRecord(
                recordBytes, publicKey: publicKeyB64, context: context),
            device.platform == "linux",
            device.deviceKeyFingerprint == deviceKeySha256
        else { return nil }

        return VerifiedIdentity(origin: origin, device: device, deviceKeySha256: deviceKeySha256)
    }

    private func loadServerKey(settingsFD: Int32, identity: VerifiedIdentity) -> UbuntuUpdaterTrustSnapshot {
        // Primary anchor: policy-root.json. Never fall back when it exists and is unsafe or invalid.
        var rootInfo = stat()
        let rootExists = fstatat(settingsFD, Self.policyRootName, &rootInfo, AT_SYMLINK_NOFOLLOW) == 0
        let rootAbsent = !rootExists && errno == ENOENT
        if !rootAbsent {
            return loadPolicyRoot(settingsFD: settingsFD, identity: identity)
        }
        // Fallback ONLY when policy-root.json returned ENOENT.
        return loadPolicyBootstrap(settingsFD: settingsFD, identity: identity)
    }

    private func loadPolicyRoot(settingsFD: Int32, identity: VerifiedIdentity) -> UbuntuUpdaterTrustSnapshot {
        let enrolmentIdentity = UbuntuUpdaterEnrolmentIdentity(
            instanceId: identity.device.instanceId,
            deviceId: identity.device.deviceId,
            deviceKeySha256: identity.deviceKeySha256
        )
        do {
            guard
                let bytes = try UbuntuUpdaterFiles.readRegular(
                    Self.policyRootName, in: settingsFD, owner: rootOwner, forbidden: 0o7022,
                    limit: Int(ScriptWorkLimitsV1.policyRootBytes))
            else {
                return UbuntuUpdaterTrustSnapshot(
                    trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid,
                    identity: enrolmentIdentity)
            }
            let root = try ScriptWorkProtocolV1.decodePolicyRoot(bytes)
            guard root.signingKeyEpoch >= 1,
                root.origin == identity.origin.url.absoluteString,
                root.instanceId == identity.device.instanceId
            else {
                return UbuntuUpdaterTrustSnapshot(
                    trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid,
                    identity: enrolmentIdentity)
            }
            let fingerprint = try UbuntuSecurityUpdateProtocolV1.deviceKeySHA256(publicKey: root.publicKey)
            let trust = UbuntuSecurityUpdateTrustV1(
                instanceId: root.instanceId,
                signingKeyEpoch: root.signingKeyEpoch,
                publicKey: root.publicKey,
                deviceId: identity.device.deviceId,
                deviceKeySha256: identity.deviceKeySha256
            )
            return UbuntuUpdaterTrustSnapshot(
                trustState: UbuntuSecurityUpdateVocabularyV1.trustStateReady,
                trust: trust,
                keyFingerprint: fingerprint,
                identity: enrolmentIdentity
            )
        } catch {
            return UbuntuUpdaterTrustSnapshot(
                trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid,
                identity: enrolmentIdentity)
        }
    }

    private func loadPolicyBootstrap(settingsFD: Int32, identity: VerifiedIdentity) -> UbuntuUpdaterTrustSnapshot {
        let enrolmentIdentity = UbuntuUpdaterEnrolmentIdentity(
            instanceId: identity.device.instanceId,
            deviceId: identity.device.deviceId,
            deviceKeySha256: identity.deviceKeySha256
        )
        do {
            guard
                let bytes = try UbuntuUpdaterFiles.readRegular(
                    Self.policyBootstrapName, in: settingsFD, owner: rootOwner, forbidden: 0o7022,
                    limit: EffectivePolicyV2Generated.outerIngressBytes)
            else {
                return UbuntuUpdaterTrustSnapshot(
                    trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyMissing,
                    identity: enrolmentIdentity)
            }
            guard let expectedEpoch = identity.device.expectedPolicyKeyEpoch, expectedEpoch >= 1 else {
                return UbuntuUpdaterTrustSnapshot(
                    trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid,
                    identity: enrolmentIdentity)
            }
            let decoded = try EffectivePolicyProtocolV2.decodeBootstrap(from: bytes)
            let context = PolicyTrustBootstrapContextV2(
                instanceId: identity.device.instanceId,
                deviceId: identity.device.deviceId,
                activeDeviceKeyFingerprint: identity.deviceKeySha256,
                deviceAuthorityVersion: identity.device.deviceAuthorityVersion,
                canonicalOrigin: identity.origin.url.absoluteString,
                expectedPolicyKeyEpoch: expectedEpoch
            )
            let pinned = try EffectivePolicyProtocolV2.verifyBootstrap(decoded, context: context)
            let fingerprint = try UbuntuSecurityUpdateProtocolV1.deviceKeySHA256(publicKey: pinned.policyRootPublicKey)
            let trust = UbuntuSecurityUpdateTrustV1(
                instanceId: pinned.instanceId,
                signingKeyEpoch: pinned.policyKeyEpoch,
                publicKey: pinned.policyRootPublicKey,
                deviceId: identity.device.deviceId,
                deviceKeySha256: identity.deviceKeySha256
            )
            return UbuntuUpdaterTrustSnapshot(
                trustState: UbuntuSecurityUpdateVocabularyV1.trustStateReady,
                trust: trust,
                keyFingerprint: fingerprint,
                identity: enrolmentIdentity
            )
        } catch {
            return UbuntuUpdaterTrustSnapshot(
                trustState: UbuntuSecurityUpdateVocabularyV1.trustStateKeyInvalid,
                identity: enrolmentIdentity)
        }
    }

    private func resolvedDaemonOwner() -> uid_t? {
        if let daemonOwner { return daemonOwner }
        guard let accounts = SignerFiles.text("/etc/passwd") else { return nil }
        return SignerHost.account("brewmdm", in: accounts)?.user
    }
}

/// Offline read-only status summary for `sudo brewmdm status --ubuntu-updates`.
package struct UbuntuUpdaterHostInspector: Sendable {
    package var trustLoader: UbuntuUpdaterTrustLoader
    package var socketPath: String
    package var rebootRequiredPath: String

    package init(
        trustLoader: UbuntuUpdaterTrustLoader = UbuntuUpdaterTrustLoader(),
        socketPath: String = UbuntuUpdateFraming.socketPath,
        rebootRequiredPath: String = "/run/reboot-required"
    ) {
        self.trustLoader = trustLoader
        self.socketPath = socketPath
        self.rebootRequiredPath = rebootRequiredPath
    }

    package func render(socketState: String? = nil) -> String {
        let switchState = UbuntuUpdaterSwitch.evaluate(
            settingsDirectory: trustLoader.settingsDirectory,
            rootOwner: trustLoader.rootOwner
        )
        let trust = trustLoader.load()
        let socketReady = Self.socketExists(socketPath)
        let reboot = UbuntuUpdaterFiles.readRebootRequired(path: rebootRequiredPath)

        var lines: [String] = []
        switch switchState {
        case UbuntuSecurityUpdateVocabularyV1.switchStateEnabled:
            lines.append("Local switch: enabled (\(trustLoader.settingsDirectory)/\(UbuntuUpdaterSwitch.enableMarkerName))")
        case UbuntuSecurityUpdateVocabularyV1.switchStateDisabledStopFile:
            lines.append("Local switch: disabled by stop file (\(trustLoader.settingsDirectory)/\(UbuntuUpdaterSwitch.stopFileName))")
        default:
            lines.append("Local switch: disabled (not granted)")
        }

        if let pinned = trust.trust, let fingerprint = trust.keyFingerprint,
            trust.trustState == UbuntuSecurityUpdateVocabularyV1.trustStateReady
        {
            lines.append("Server signing key: ready (epoch \(pinned.signingKeyEpoch), fingerprint \(fingerprint))")
        } else {
            lines.append("Server signing key: \(trust.trustState)")
        }

        if let socketState, !socketState.isEmpty {
            lines.append("Updater socket: \(socketReady ? "present" : "absent") (systemd: \(socketState))")
        } else {
            lines.append("Updater socket: \(socketReady ? "present" : "absent")")
        }

        let rebootLabel: String =
            switch reboot {
            case .some(true): "yes"
            case .some(false): "no"
            case .none: "unknown"
            }
        lines.append("Reboot required: \(rebootLabel)")
        return lines.joined(separator: "\n")
    }

    private static func socketExists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
    }
}
#endif
