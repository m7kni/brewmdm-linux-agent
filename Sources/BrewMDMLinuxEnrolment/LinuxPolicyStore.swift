#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

/// One durable record per enrolment. The signed envelope is the floor. No unsigned revision
/// counter, local preview or journal transition can confer authority to run a program.
struct LinuxPolicyStore {
    enum Refusal: Error { case unsafe, rollback, replay, conflict, busy, invalidTransition }

    struct Floor {
        let version: UInt64
        let baseline: UInt64
        let revision: UInt64
        // The legacy display format has no operation identity.
        let identity: PolicyIdentityV1?
    }

    struct Entry: Codable, Equatable {
        enum Phase: String, Codable {
            case received, preflightAccepted, startAccepted, awaitingInventory, resultPending
        }

        let offer: OperationOfferV1
        var phase: Phase
    }

    private struct State: Codable {
        let binding: TargetBindingV1
        var policy: Data
        var pending: Entry?
        var completed: [String] = []
    }

    static let name = "policy-state.v1"
    private static let anchor = "policy-root.v1"
    private static let limit = 2 * EffectivePolicyV2Generated.outerIngressBytes
    private let files: LinuxBindingStore
    private let device: DeviceEnrollmentBindingV5
    private let bootstrap: Data
    private let pinned: PolicyPinnedTrustV2
    let binding: TargetBindingV1
    var checkpoint: (AgentFiles.Publication) -> Void = { _ in }

    init(files: LinuxBindingStore, device: DeviceEnrollmentBindingV5, bootstrap: Data) throws {
        guard device.platform == "linux", let epoch = device.expectedPolicyKeyEpoch, epoch > 0 else { throw Refusal.unsafe }
        self.files = files
        self.device = device
        self.bootstrap = bootstrap
        binding = TargetBindingV1(
            endpointId: device.deviceId, deviceKeyId: device.keyId, deviceKeyFingerprint: device.deviceKeyFingerprint,
            authorityVersion: device.deviceAuthorityVersion)
        pinned = try EffectivePolicyProtocolV2.verifyBootstrap(
            EffectivePolicyProtocolV2.decodeBootstrap(from: bootstrap),
            context: PolicyTrustBootstrapContextV2(
                instanceId: device.instanceId, deviceId: device.deviceId, activeDeviceKeyFingerprint: device.deviceKeyFingerprint,
                deviceAuthorityVersion: device.deviceAuthorityVersion, canonicalOrigin: device.origin, expectedPolicyKeyEpoch: epoch))
    }

    /// Authenticate the stored floor even when it is too old to use. Only verifiedTerms can
    /// admit new bytes or display terms. The protocol computes the identity used by offers.
    private func floor(_ bytes: Data) throws -> Floor {
        struct Header: Decodable {
            let protocolVersion: UInt64
            let issuedAt: UInt64
        }
        let header = try JSONDecoder().decode(Header.self, from: bytes)
        switch header.protocolVersion {
        case 2:
            let value = try EffectivePolicyProtocolV2.decodeEffectivePolicyEnvelope(from: bytes)
            guard try EffectivePolicyProtocolV2.verifyEffectivePolicy(value, pinned: pinned) else { throw Refusal.unsafe }
            return Floor(version: 2, baseline: value.baselineRevision, revision: value.effectiveRevision, identity: nil)
        case 11:
            let (value, identity) = try EffectivePolicyProtocolV11.authenticate(
                bytes, capabilities: ScriptAuthorityV3.readerSet, pinned: pinned, now: header.issuedAt)
            return Floor(version: 11, baseline: value.baselineRevision, revision: value.effectiveRevision, identity: identity)
        case 12:
            let (value, identity) = try EffectivePolicyProtocolV12.authenticate(
                bytes, capabilities: CombinedPolicyV12.readerSet, pinned: pinned, now: header.issuedAt)
            return Floor(version: 12, baseline: value.baselineRevision, revision: value.effectiveRevision, identity: identity)
        default: throw Refusal.unsafe
        }
    }

    func recover() throws -> (floor: Floor, pending: Entry?)? {
        try locked { _, state, floor in floor.map { ($0, state?.pending) } }
    }

    @discardableResult
    func accept(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date) throws -> SignedPolicyPreview {
        try update(policy, inventory: inventory, at: now, displayCurrent: false)
    }

    /// Repeated GETs may display the same still-fresh stored terms. They never renew or replace them.
    func catalogueTerms(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date) throws -> SignedPolicyPreview {
        try update(policy, inventory: inventory, at: now, displayCurrent: true)
    }

    private func update(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date, displayCurrent: Bool) throws -> SignedPolicyPreview {
        try locked { directory, state, previous in
            if let state, state.policy == policy {
                guard displayCurrent else { throw Refusal.replay }
                return try FormulaPreview.verifiedTerms(state.policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now)
            }
            let terms = try FormulaPreview.verifiedTerms(policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now)
            let next = try floor(policy)
            if let previous {
                guard next.version >= previous.version, next.baseline >= previous.baseline, next.revision >= previous.revision else {
                    throw Refusal.rollback
                }
                guard next.revision > previous.revision else { throw Refusal.conflict }
            }
            var updated = state ?? State(binding: binding, policy: policy)
            updated.policy = policy
            try save(updated, in: directory)
            return terms
        }
    }

    /// A journal records evidence only. The caller must obtain the server decision and check
    /// current effective policy and containment separately before recording a start.
    func record(_ offer: OperationOfferV1, phase: Entry.Phase, at now: UInt64) throws {
        try locked { directory, state, floor in
            guard var state, valid(offer), !state.completed.contains(offer.operationId) else { throw Refusal.conflict }
            if let pending = state.pending, pending.offer != offer { throw Refusal.busy }
            switch (state.pending?.phase, phase) {
            case (nil, .received), (.received, .preflightAccepted), (.preflightAccepted, .startAccepted):
                guard floor?.identity == offer.policyIdentity, offer.offeredAt <= now, now < offer.leaseExpiresAt else { throw Refusal.conflict }
            case (.startAccepted, .awaitingInventory), (.awaitingInventory, .resultPending),
                (.received, .resultPending), (.preflightAccepted, .resultPending):
                // An expired or superseded offer can still be reconciled or refused.
                break
            default: throw Refusal.invalidTransition
            }
            state.pending = Entry(offer: offer, phase: phase)
            try save(state, in: directory)
        }
    }

    /// Only after acknowledgement of the result. Keep the operation ID across delivery attempts.
    func complete(_ offer: OperationOfferV1) throws {
        try locked { directory, state, _ in
            guard var state, state.pending == Entry(offer: offer, phase: .resultPending) else { throw Refusal.invalidTransition }
            state.completed.append(offer.operationId)
            state.pending = nil
            try save(state, in: directory)
        }
    }

    private func valid(_ offer: OperationOfferV1) -> Bool {
        offer.targetBinding == binding && offer.target.kind == .formula && verifyOperationOfferDigestV1(offer)
    }

    private func locked<Result>(_ body: (Int32, State?, Floor?) throws -> Result) throws -> Result {
        let directory = try files.openDirectory()
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Refusal.busy }
        let root = try AgentFiles.read(Self.anchor, in: directory, owner: files.owner, forbidden: 0o7177, limit: 128)
        guard let bytes = try AgentFiles.read(Self.name, in: directory, owner: files.owner, forbidden: 0o7177, limit: Self.limit) else {
            guard root == nil else { throw Refusal.unsafe }
            return try body(directory, nil, nil)
        }
        let state = try JSONDecoder().decode(State.self, from: bytes)
        guard state.binding == binding, try encoded(state) == bytes else { throw Refusal.unsafe }
        if let pending = state.pending {
            guard valid(pending.offer), !state.completed.contains(pending.offer.operationId) else { throw Refusal.unsafe }
        }
        let current = try floor(state.policy)
        try anchor(root, in: directory)
        // A previous writer may have died after rename but before syncing the directory.
        guard fsync(directory) == 0 else { throw Refusal.unsafe }
        return try body(directory, state, current)
    }

    private func encoded(_ state: State) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(state)
        guard bytes.count <= Self.limit else { throw Refusal.unsafe }
        return bytes
    }

    private func save(_ state: State, in directory: Int32) throws {
        guard AgentFiles.publish(try encoded(state), as: Self.name, in: directory, mode: 0o600, replacing: true, checkpoint: checkpoint) else {
            throw Refusal.unsafe
        }
        if AgentFiles.isAbsent(Self.anchor, in: directory) { try anchor(nil, in: directory) }
    }

    /// Once initialised, losing the state file must never look like first use. A crash between
    /// the two publications leaves a signed floor from which the anchor can be finished.
    private func anchor(_ root: Data?, in directory: Int32) throws {
        let fingerprint = Data(pinned.policyRootFingerprint.utf8)
        if let root {
            guard root == fingerprint else { throw Refusal.unsafe }
        } else {
            guard AgentFiles.publish(fingerprint, as: Self.anchor, in: directory, mode: 0o600, replacing: true) else { throw Refusal.unsafe }
        }
    }
}
#endif
