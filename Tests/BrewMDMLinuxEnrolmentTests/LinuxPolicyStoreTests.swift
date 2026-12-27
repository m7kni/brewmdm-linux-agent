#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Foundation
import Glibc
import Testing

@Suite("Durable Linux policy and formula operation journal")
struct LinuxPolicyStoreTests {
    private typealias Refusal = LinuxPolicyStore.Refusal

    /// Only public binding bytes and an independent bootstrap cross the crash-test process boundary.
    struct Host: Codable, Sendable {
        let directory: String
        let binding: Data
        let bootstrap: Data

        init(_ machine: Machine, _ authority: PreviewAuthority) throws {
            directory = machine.state
            binding = try DeviceEnrollmentBindingProtocolV5.buildSignedBytes(authority.device)
            bootstrap = try authority.bootstrap()
        }

        func open() throws -> LinuxPolicyStore {
            try LinuxPolicyStore(
                files: LinuxBindingStore(directory: directory, isPersistent: { _ in true }),
                device: DeviceEnrollmentBindingProtocolV5.parseSignedBytes(binding), bootstrap: bootstrap)
        }

        @discardableResult
        func accept(_ policy: Data, checkpoint: AgentFiles.Publication? = nil, boundary: LinuxPolicyStore.Boundary = .state) throws -> LinuxPolicyStore {
            var store = try open()
            store.checkpoint = { if $0 == boundary && $1 == checkpoint { kill(getpid(), SIGKILL) } }
            let line = try LinuxReportTests().homebrew(installed: "2.2.1", at: now)
            let inventory = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
            try store.accept(policy, inventory: inventory, at: Date(timeIntervalSince1970: TimeInterval(now)))
            return store
        }

        func offer(
            _ operation: HomebrewPolicyOperationV1 = .install, kind: HomebrewPackageKindV1 = .formula,
            id: String = UUID().uuidString.lowercased(), formulaReader: Bool = false, lease: UInt64 = 1
        ) throws -> OperationOfferV1 {
            var store = try open()
            store.formulaReader = formulaReader
            let identity = try #require(try store.recover()?.floor.identity)
            return try buildOperationOfferV1(
                OperationOfferDraftV1(
                    operationId: id, deliveryAttemptId: UUID().uuidString.lowercased(), requestDigest: identity.authenticatedEnvelopeDigest,
                    targetBinding: store.binding, operation: operation,
                    target: HomebrewPackageReferenceV1(kind: kind, identity: kind == .formula ? "homebrew/core/tree" : "homebrew/cask/app"),
                    policyIdentity: identity, offeredAt: now, leaseExpiresAt: now + lease))
        }
    }

    @Test("Recovery waits for a writer descriptor held briefly after close")
    func inheritedWriter() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer(), request: testRequest)
        let authority = PreviewAuthority(device: device)
        var store = try Host(machine, authority).accept(authority.policy())

        // Model a duplicate held until exec without inheriting other tests' descriptors.
        let directory = try machine.store.openDirectory()
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            close(directory)
            throw Refusal.busy
        }
        let duplicate = dup(directory)
        close(directory)
        try #require(duplicate >= 0)
        // Release only after a real failed flock, without racing a second thread against the deadline.
        var released = false
        defer { if !released { close(duplicate) } }
        store.waitForWriter = {
            if !released {
                released = true
                #expect(close(duplicate) == 0)
            }
        }
        #expect(try store.recover() != nil)
        #expect(released)
    }

    @Test("The signed floor survives restart and rejects a replay, conflicting revision, downgrade or replacement root")
    func revisionFloor() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let device = try await machine.open(EnrolmentServer(), request: testRequest)
        var authority = PreviewAuthority(device: device)
        let host = try Host(machine, authority)
        #expect(try host.open().recover() == nil)
        let first = try authority.policy(version: 2)
        try host.accept(first)
        #expect(try host.open().recover()?.floor.identity == nil)
        authority.revision = 4
        try host.accept(authority.policy(version: 11))
        authority.revision = 5
        authority.baseline = 2
        let current = try authority.policy()
        try host.accept(current)
        #expect(throws: Refusal.rollback) { try host.accept(first) }
        #expect(throws: Refusal.replay) { try host.accept(current) }
        authority.allowsTree = true
        #expect(throws: Refusal.conflict) { try host.accept(authority.policy()) }
        authority.revision = 6
        #expect(throws: Refusal.rollback) { try host.accept(authority.policy(version: 11)) }
        authority.baseline = 1
        #expect(throws: Refusal.rollback) { try host.accept(authority.policy()) }
        authority.baseline = 2
        #expect(throws: (any Error).self) { try host.accept(authority.policy(issued: now - 7201)) }
        #expect(throws: (any Error).self) { try host.accept(authority.policy(cask: true)) }
        var other = PreviewAuthority(device: device)
        other.revision = 9
        #expect(throws: (any Error).self) { try Host(machine, other).accept(other.policy()) }
        #expect(throws: (any Error).self) { try host.accept(other.policy()) }
        #expect(try host.open().recover()?.floor.revision == 5)
        try host.accept(authority.policy())
        #expect(try host.open().recover()?.floor.identity?.effectiveRevision == 6)
    }

    @Test("Only reporting can reuse old terms, and a smaller envelope cannot lower the signed floor")
    func reportingFloor() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let line = try LinuxReportTests().homebrew(installed: "2.2.1", at: now)
        let inventory = try HomebrewInventoryConformance.decodeSnapshotV2(from: line)
        let clock = Date(timeIntervalSince1970: Double(now))
        authority.baseline = 2
        let store = try host.accept(authority.policy(version: 3))
        authority.revision = 4
        authority.baseline = 1
        let rollback = try authority.policy(version: 2)
        #expect(throws: Refusal.rollback) { try store.catalogueTerms(rollback, inventory: inventory, at: clock) }
        authority.baseline = 2
        let old = try authority.policy(version: 2, issued: now - 7201)
        var executor = try host.open()
        executor.formulaReader = true
        #expect(throws: (any Error).self) { try executor.catalogueTerms(old, inventory: inventory, at: clock) }
        #expect(try store.catalogueTerms(old, inventory: inventory, at: clock).revision == 4)
        #expect(try host.open().recover()?.floor.identity == nil)
        #expect(throws: (any Error).self) { try executor.catalogueTerms(old, inventory: inventory, at: clock) }
        #expect(throws: Refusal.replay) { try host.accept(old) }
    }

    @Test("Unreadable, truncated or lost state cannot reset a previously established floor")
    func damagedStore() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let policy = try authority.policy()
        try host.accept(policy)
        let file = URL(fileURLWithPath: machine.state + "/" + LinuxPolicyStore.name)
        try #require(chmod(file.path, 0o644) == 0)
        #expect(throws: (any Error).self) { try host.accept(policy) }
        try #require(chmod(file.path, 0o600) == 0)
        try Data("{}".utf8).write(to: file)
        #expect(throws: (any Error).self) { try host.accept(policy) }
        try FileManager.default.removeItem(at: file)
        #expect(throws: Refusal.unsafe) { try host.accept(policy) }
    }

    @Test("A policy change prevents a pending offer starting and only one operation owns the slot")
    func journal() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let store = try host.accept(authority.policy())
        let first = try host.offer()
        let proof = try OperationProof(first)
        let second = try host.offer(.upgrade)
        let cask = try host.offer(.uninstall, kind: .cask)
        #expect(throws: Refusal.conflict) { try store.record(cask, phase: .received, at: now) }
        let lock = try machine.store.openDirectory()
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: Refusal.busy) { try store.record(first, phase: .received, at: now) }
        try #require(flock(lock, LOCK_UN) == 0)
        try store.record(first, phase: .received, at: now)
        #expect(throws: Refusal.busy) { try host.open().record(second, phase: .received, at: now) }
        #expect(throws: Refusal.invalidTransition) { try store.record(first, phase: proof.start, at: now) }
        try store.record(first, phase: proof.preflight, at: now)
        let expired = try OperationProof(first, acknowledgedAt: first.leaseExpiresAt)
        #expect(throws: Refusal.conflict) { try store.record(first, phase: expired.ack, at: first.leaseExpiresAt) }
        try store.record(first, phase: proof.ack, at: now)
        authority.revision += 1
        try host.accept(authority.policy())
        #expect(throws: Refusal.conflict) { try store.record(first, phase: proof.start, at: now) }
        try store.record(first, phase: .resultPending(proof.failure), at: now + 60)
        try host.open().complete(first, receipt: proof.failureReceipt)
        let redelivery = try host.offer(id: first.operationId)
        #expect(throws: Refusal.conflict) { try store.record(redelivery, phase: .received, at: now) }
        let removal = try host.offer(.uninstall)
        try store.record(removal, phase: .received, at: now)
        #expect(try host.open().recover()?.pending?.offer == removal)
    }

    @Test("Killing the writer either side of rename leaves a whole floor and the same pending offer")
    func crashDuringPolicyUpdate() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        var authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let first = try authority.policy()
        let store = try host.accept(first)
        let offer = try host.offer()
        try store.record(offer, phase: .received, at: now)
        authority.revision += 1
        let next = try authority.policy()
        await #expect(processExitsWith: .signal(SIGKILL)) { [host = host as Host, next = next as Data] in
            try host.accept(next, checkpoint: .beforeRename)
        }
        #expect(try host.open().recover()?.floor.revision == 3)
        #expect(throws: Refusal.replay) { try host.accept(first) }
        await #expect(processExitsWith: .signal(SIGKILL)) { [host = host as Host, next = next as Data] in
            try host.accept(next, checkpoint: .afterRename)
        }
        let recovered = try #require(try host.open().recover())
        #expect(recovered.floor.revision == 4)
        #expect(recovered.pending?.offer == offer)
        #expect(throws: Refusal.rollback) { try host.accept(first) }
        #expect(throws: Refusal.replay) { try host.accept(next) }
    }

    @Test("After a crash at start, only reconciliation and result delivery can proceed")
    func crashAfterStart() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let store = try host.accept(authority.policy())
        let offer = try host.offer(.upgrade)
        let proof = try OperationProof(offer)
        try store.record(offer, phase: .received, at: now)
        try store.record(offer, phase: proof.preflight, at: now)
        try store.record(offer, phase: proof.ack, at: now)
        await #expect(processExitsWith: .signal(SIGKILL)) { [host = host as Host, offer = offer as OperationOfferV1] in
            try host.open().record(offer, phase: OperationProof(offer).start, at: now)
            kill(getpid(), SIGKILL)
        }
        let restarted = try host.open()
        #expect(try restarted.recover()?.pending?.phase == proof.start)
        #expect(throws: Refusal.invalidTransition) { try restarted.record(offer, phase: proof.start, at: now) }
        #expect(throws: Refusal.invalidTransition) { try restarted.complete(offer, receipt: proof.resultReceipt) }
        try restarted.record(offer, phase: .awaitingInventory, at: now + 60)
        try restarted.record(offer, phase: proof.observed, at: now + 75)
        try restarted.record(offer, phase: proof.result, at: now + 90)
        try host.open().complete(offer, receipt: proof.resultReceipt)
        #expect(try host.open().recover()?.pending == nil)
        #expect(throws: Refusal.conflict) { try store.record(offer, phase: .received, at: now) }
    }
}
#endif
