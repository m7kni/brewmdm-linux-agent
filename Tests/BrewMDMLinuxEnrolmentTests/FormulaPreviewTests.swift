#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Crypto
import Foundation
import Glibc
import Testing

/// An independent, temporary policy authority for the enrolled test device.
struct PreviewAuthority {
    let device: DeviceEnrollmentBindingV5
    let key = P256.Signing.PrivateKey()
    var allowsTree = false
    var requiresTree = false
    var revision: UInt64 = 3
    var baseline: UInt64 = 1

    private func sign(_ data: Data) throws -> String {
        try DeviceAuthenticationProtocolV2.normalizeP1363Signature(
            EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.signature(for: data).rawRepresentation))
    }

    func bootstrap() throws -> Data {
        let point = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(key.publicKey.x963Representation)
        var value = PolicyTrustBootstrapV2(
            instanceId: device.instanceId, deviceId: device.deviceId, deviceKeyFingerprint: device.deviceKeyFingerprint,
            deviceAuthorityVersion: device.deviceAuthorityVersion, canonicalOrigin: device.origin, policyKeyEpoch: 1,
            policyRootPublicKey: point, policyRootFingerprint: try EffectivePolicyProtocolV2.keyFingerprint(point),
            signature: try sign(Data()))
        value.signature = try sign(EffectivePolicyProtocolV2.buildBootstrapBytes(value))
        return try JSONEncoder().encode(value)
    }

    func policy(version: Int = 12, issued: UInt64 = now, target: String? = nil, cask: Bool = false, indirect: Bool = false) throws -> Data {
        let rules = EffectivePolicyRulesV2(
            admission: allowsTree ? .allowlist : .open, allowed: allowsTree ? ["homebrew/core/git", "homebrew/core/tree"] : [],
            required: requiresTree ? ["homebrew/core/tree"] : ["homebrew/core/git"],
            prohibited: allowsTree ? [] : ["homebrew/core/tree"])
        let empty = EffectivePolicyRulesV2(admission: .open, allowed: [], required: cask ? ["homebrew/cask/app"] : [], prohibited: [])
        let terms = EffectivePolicyPayloadV2(
            formulae: rules, casks: empty, forbiddenPackages: indirect ? [.init(kind: .cask, identity: "homebrew/cask/other")] : nil)
        let data = try EffectivePolicyProtocolV2.canonicalPayloadBytes(terms)
        var envelope = EffectivePolicyEnvelopeV2(
            instanceId: device.instanceId, deviceId: target ?? device.deviceId, baselineRevision: baseline, effectiveRevision: revision,
            signingKeyEpoch: 1, issuedAt: issued, payload: terms,
            canonicalPayloadSha256: EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: data))),
            canonicalPayloadLength: UInt64(data.count), signatures: [.init(epoch: 1, signature: try sign(Data()))])
        if version == 2 {
            envelope.signatures[0].signature = try sign(EffectivePolicyProtocolV2.buildSignedBytes(envelope))
            return try JSONEncoder().encode(envelope)
        }
        let encoded = try JSONEncoder().encode(envelope)
        var fields = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var payload = try #require(fields["payload"] as? [String: Any])
        payload["schemaRevision"] = "brewmdm.effective-policy/v\(version)"
        if version == 12 {
            payload["tapTrust"] = []
            payload["versionLockProjection"] = "none"
        }
        fields["payload"] = payload
        fields["schemaId"] = "urn:brewmdm:protocol:effective-policy:v\(version)"
        fields["protocolVersion"] = version
        if version == 3 {
            var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV3.self, from: JSONSerialization.data(withJSONObject: fields))
            let bytes = try VersionLockProtocolV1.canonicalEffectivePolicyPayloadV3(value.payload)
            value.canonicalPayloadLength = UInt64(bytes.count)
            value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
            value.signatures[0].signature = try sign(VersionLockProtocolV1.buildEffectivePolicySignedBytesV3(value, capabilities: []))
            return try JSONEncoder().encode(value)
        }
        fields["signatures"] = []
        let raw = try JSONSerialization.data(withJSONObject: fields)
        if version == 11 {
            var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV11.self, from: raw)
            let bytes = try EffectivePolicyProtocolV11.canonicalPayload(value.payload)
            value.canonicalPayloadLength = UInt64(bytes.count)
            value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
            let signed = try EffectivePolicyProtocolV11.signingInput(value, capabilities: ScriptAuthorityV3.readerSet)
            value.signatures = [.init(epoch: 1, signature: try sign(signed))]
            return try EffectivePolicyProtocolV11.encode(value, capabilities: ScriptAuthorityV3.readerSet)
        }
        var value = try JSONDecoder().decode(EffectivePolicyEnvelopeV12.self, from: raw)
        let bytes = try EffectivePolicyProtocolV12.canonicalPayload(value.payload)
        value.canonicalPayloadLength = UInt64(bytes.count)
        value.canonicalPayloadSha256 = EffectivePolicyProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: bytes)))
        let signed = try EffectivePolicyProtocolV12.signingInput(value, capabilities: CombinedPolicyV12.readerSet)
        value.signatures = [.init(epoch: 1, signature: try sign(signed))]
        return try EffectivePolicyProtocolV12.encode(value, capabilities: CombinedPolicyV12.readerSet)
    }
}

struct FormulaPreviewTests {
    @Test("Signed formulae are compared with the service observation for the enrolled device")
    func verifiedTerms() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer(), request: testRequest)
        let authority = PreviewAuthority(device: device)
        let bootstrap = try authority.bootstrap()
        func compare(_ policy: Data, trust: Data? = nil, observed: UInt64 = now) throws -> String {
            let line = try LinuxReportTests().homebrew(installed: "2.2.1", at: observed)
            return try FormulaPreview.compare(
                policy, bootstrap: trust ?? bootstrap, device: device,
                inventory: HomebrewInventoryConformance.decodeSnapshotV2(from: line), at: Date(timeIntervalSince1970: TimeInterval(now)))
        }
        for version in [2, 11, 12] {
            let text = try compare(authority.policy(version: version))
            #expect(text.contains("Required homebrew/core/git (absent)"))
            #expect(text.contains("Prohibited homebrew/core/tree (installed)"))
        }
        func refusal(_ policy: Data, trust: Data? = nil, observed: UInt64 = now) throws -> String {
            do { return try compare(policy, trust: trust, observed: observed) } catch let reason as EnrolmentCommand.Problem { return reason.text }
        }
        let policy = try authority.policy()
        #expect(try refusal(policy, observed: now + 1).contains("Inventory"))
        #expect(try refusal(policy, observed: now - 7201).contains("Inventory"))
        #expect(try refusal(authority.policy(issued: now - 7201)).contains("two hours"))
        #expect(try refusal(authority.policy(issued: now + 1)).contains("validity"))
        #expect(try refusal(authority.policy(target: device.keyId)).contains("device"))
        #expect(try refusal(authority.policy(cask: true)).contains("cask"))
        #expect(try refusal(authority.policy(indirect: true)).contains("cask"))
        #expect(try refusal(policy, trust: PreviewAuthority(device: device).bootstrap()).contains("signature"))
        let other = try Machine()
        defer { other.remove() }
        let different = try await other.open(EnrolmentServer(), request: testRequest)
        #expect(try refusal(policy, trust: PreviewAuthority(device: different).bootstrap()).contains("bootstrap"))
        var changed = try JSONDecoder().decode(EffectivePolicyEnvelopeV12.self, from: policy)
        changed.payload.formulae.required = []
        #expect(try refusal(JSONEncoder().encode(changed)).contains("digest"))
    }
}
#endif
