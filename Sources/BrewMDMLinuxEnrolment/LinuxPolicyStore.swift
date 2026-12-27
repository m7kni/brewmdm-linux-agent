#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Crypto
import Foundation
import Glibc

/// One durable record per enrolment. The signed envelope is the floor. No unsigned revision
/// counter, local preview or journal transition can confer authority to run a program.
struct LinuxPolicyStore {
    typealias Entry = OperationEvidence
    typealias Event = OperationEvidence.Event

    enum Refusal: Error { case unsafe, rollback, replay, conflict, busy, invalidTransition }

    struct Floor {
        let version: UInt64
        let baseline: UInt64
        let revision: UInt64
        // A display-only v2 read does not opt into the operation reader.
        let identity: PolicyIdentityV1?
    }

    private struct Anchor: Codable {
        let root: String
        let committed: Data?
        let proposed: Data?
    }

    private struct State: Codable {
        var format: Int?
        let binding: TargetBindingV1
        var policy: Data
        var pending: Entry?
        var execution: FormulaRecord?
        var completed: [String] = []
    }

    static let name = "policy-state.v1"
    static let anchor = "policy-root.v1"
    private static let limit = 2 * EffectivePolicyV2Generated.outerIngressBytes + 3 * HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes
    private let files: LinuxBindingStore
    private let device: DeviceEnrollmentBindingV5
    private let bootstrap: Data
    private let pinned: PolicyPinnedTrustV2
    let binding: TargetBindingV1
    var formulaReader = false
    var waitForWriter: () -> Void = { usleep(2_000) }
    enum Boundary: String, Codable { case prepare, state, commit }
    var checkpoint: (Boundary, AgentFiles.Publication) -> Void = { _, _ in }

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
        case 2 where formulaReader, 3, 4:
            let value = try VerifiedOperationPolicy.authenticate(bytes, pinned: pinned, now: header.issuedAt)
            return Floor(version: value.protocolVersion, baseline: value.baselineRevision, revision: value.identity.effectiveRevision, identity: value.identity)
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
        try locked { _, state, floor, _ in floor.map { ($0, state?.pending) } }
    }

    @discardableResult
    func accept(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date) throws -> SignedPolicyPreview {
        try update(policy, inventory: inventory, at: now, displayCurrent: false)
    }

    /// Repeated GETs may display the same signed terms. The executor still requires fresh policy.
    func catalogueTerms(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date) throws -> SignedPolicyPreview {
        try update(policy, inventory: inventory, at: now, displayCurrent: true)
    }

    private func update(_ policy: Data, inventory: HomebrewInventorySnapshotV2, at now: Date, displayCurrent: Bool) throws -> SignedPolicyPreview {
        try locked { directory, state, previous, digest in
            let repeated = state?.policy == policy
            guard !repeated || displayCurrent else { throw Refusal.replay }
            let terms = try FormulaPreview.verifiedTerms(
                policy, bootstrap: bootstrap, device: device, inventory: inventory, at: now, reportingOnly: displayCurrent && !formulaReader)
            if repeated { return terms }
            let next = try floor(policy)
            if let previous {
                // The ordinary envelope shrinks when optional terms such as a device lock disappear.
                let ordinaryProjection = (displayCurrent || formulaReader) && previous.version <= 4
                guard next.version >= previous.version || ordinaryProjection, next.baseline >= previous.baseline, next.revision >= previous.revision else {
                    throw Refusal.rollback
                }
                guard next.revision > previous.revision else { throw Refusal.conflict }
            }
            var updated = state ?? State(binding: binding, policy: policy)
            updated.policy = policy
            try save(updated, replacing: digest, in: directory)
            return terms
        }
    }

    /// A journal records evidence only. The caller must obtain the server decision and check
    /// current effective policy and containment separately before recording a start.
    func reserveStart(_ offer: OperationOfferV1, bytes: Data, deadline: FormulaDeadline, bootTime: () throws -> UInt64) throws {
        try locked { directory, state, floor, digest in
            guard var state, let pending = state.pending, pending.offer == offer, case .startPending = pending.phase,
                var record = state.execution, record.startRequest == nil, floor?.identity == offer.policyIdentity,
                try bootTime() < deadline.bootNanoseconds
            else { throw Refusal.conflict }
            record.startRequest = bytes
            state.execution = record
            try save(state, replacing: digest, in: directory)
        }
    }

    func execution() throws -> FormulaRecord? {
        try locked { _, state, _, _ in state?.execution }
    }

    func record(_ offer: OperationOfferV1, phase: Event, at now: UInt64, execution: FormulaRecord? = nil) throws {
        try locked { directory, state, floor, digest in
            guard var state, offer.targetBinding == binding, !state.completed.contains(offer.operationId) else { throw Refusal.conflict }
            let initial = try Entry(offer: offer)
            var entry = state.pending ?? initial
            guard entry.offer == offer else { throw Refusal.busy }
            // A changed head can only retain a late receipt for an already dispatched start.
            if case .startAccepted = phase, floor?.identity != offer.policyIdentity, state.execution?.startRequest == nil {
                throw Refusal.conflict
            }
            try entry.append(phase, at: now, currentPolicy: floor?.identity)
            state.pending = entry
            if let execution { state.execution = execution }
            try save(state, replacing: digest, in: directory)
        }
    }

    func complete(_ offer: OperationOfferV1, receipt: Data) throws {
        try locked { directory, state, _, digest in
            guard var state, let entry = state.pending, entry.offer == offer else { throw Refusal.invalidTransition }
            try entry.checkCompletion(receipt)
            state.completed.append(offer.operationId)
            state.pending = nil
            state.execution = nil
            try save(state, replacing: digest, in: directory)
        }
    }

    private func locked<Result>(_ body: (Int32, State?, Floor?, Data?) throws -> Result) throws -> Result {
        do {
            return try withLockedState(body)
        } catch let refusal as OperationEvidence.Refusal {
            switch refusal {
            case .unsafe: throw Refusal.unsafe
            case .conflict: throw Refusal.conflict
            case .invalidTransition: throw Refusal.invalidTransition
            }
        }
    }

    private func withLockedState<Result>(_ body: (Int32, State?, Floor?, Data?) throws -> Result) throws -> Result {
        let directory = try files.openDirectory()
        defer { close(directory) }
        // A killed writer cannot unlock explicitly. A concurrent fork can keep its
        // duplicate until exec, even with O_CLOEXEC. Bound the wait for a live writer.
        var deadline: ContinuousClock.Instant?
        while flock(directory, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Refusal.busy }
            if let deadline {
                guard ContinuousClock.now < deadline else { throw Refusal.busy }
            } else {
                deadline = ContinuousClock.now + .milliseconds(100)
            }
            waitForWriter()
        }
        defer { _ = flock(directory, LOCK_UN) }
        let marker = try AgentFiles.read(Self.anchor, in: directory, owner: files.owner, forbidden: 0o7177, limit: 512)
        let bytes = try AgentFiles.read(Self.name, in: directory, owner: files.owner, forbidden: 0o7177, limit: Self.limit)
        guard let marker else {
            guard bytes == nil else { throw Refusal.unsafe }
            return try body(directory, nil, nil, nil)
        }
        let digest = bytes.map { Data(SHA256.hash(data: $0)) }
        let legacy = marker == Data(pinned.policyRootFingerprint.utf8)
        var unfinished = legacy
        if !legacy {
            let head = try JSONDecoder().decode(Anchor.self, from: marker)
            guard head.root == pinned.policyRootFingerprint, try Self.encoded(head) == marker,
                head.proposed?.count == 32 || head.proposed == nil,
                head.committed?.count == 32 || (head.committed == nil && head.proposed != nil)
            else { throw Refusal.unsafe }
            guard digest == head.committed || (digest != nil && digest == head.proposed) else { throw Refusal.unsafe }
            unfinished = head.proposed != nil
        }
        guard let bytes, let digest else {
            // Only an interrupted first publication can have a proposal with no committed floor.
            guard !legacy else { throw Refusal.unsafe }
            return try body(directory, nil, nil, nil)
        }
        let state = try JSONDecoder().decode(State.self, from: bytes)
        guard state.binding == binding, try Self.encoded(state) == bytes,
            state.format == nil || (!legacy && state.format == 2)
        else { throw Refusal.unsafe }
        if let pending = state.pending {
            guard pending.offer.targetBinding == binding, !state.completed.contains(pending.offer.operationId) else { throw Refusal.unsafe }
        }
        let current = try floor(state.policy)
        // A killed writer may have renamed either file without syncing the directory.
        guard fsync(directory) == 0 else { throw Refusal.unsafe }
        if unfinished { try anchor(digest, in: directory) }
        return try body(directory, state, current, digest)
    }

    static func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= Self.limit else { throw Refusal.unsafe }
        return bytes
    }

    /// Prepare the only two acceptable images, publish one, then retire the old digest
    /// before returning. A crash can leave either complete image while the intent is open.
    private func save(_ state: State, replacing previous: Data?, in directory: Int32) throws {
        var next = state
        next.format = 2
        let bytes = try Self.encoded(next)
        let digest = Data(SHA256.hash(data: bytes))
        try anchor(previous, proposing: digest, in: directory)
        guard AgentFiles.publish(bytes, as: Self.name, in: directory, mode: 0o600, replacing: true, checkpoint: { checkpoint(.state, $0) }) else {
            throw Refusal.unsafe
        }
        try anchor(digest, in: directory)
    }

    private func anchor(_ committed: Data?, proposing proposed: Data? = nil, in directory: Int32) throws {
        let marker = Anchor(root: pinned.policyRootFingerprint, committed: committed, proposed: proposed)
        guard
            AgentFiles.publish(
                try Self.encoded(marker), as: Self.anchor, in: directory, mode: 0o600, replacing: true,
                checkpoint: { checkpoint(proposed == nil ? .commit : .prepare, $0) })
        else { throw Refusal.unsafe }
    }
}
#endif
