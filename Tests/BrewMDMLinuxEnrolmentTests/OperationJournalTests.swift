#if os(Linux)
@testable import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Foundation
import Glibc
import Testing

struct OperationProof {
    typealias Event = LinuxPolicyStore.Event
    let preflight: Event
    let ack: Event
    let start: Event
    let observed: Event
    let result: Event
    let resultReceipt: Data
    let failure: Data
    let failureReceipt: Data

    init(_ offer: OperationOfferV1, acknowledgedAt: UInt64 = now) throws {
        func message(_ schema: String, _ fields: [String: Any]) throws -> Data {
            var object = fields
            object["schemaId"] = schema
            object["protocolVersion"] = 1
            object["operationId"] = offer.operationId
            object["deliveryAttemptId"] = offer.deliveryAttemptId
            object["offerDigest"] = offer.offerDigest
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data("\n".utf8)
        }

        let plan = HomebrewDependencyPlanV2(operation: offer.operation, target: offer.target, references: [offer.target])
        let pre = try LinuxReportTests().homebrew(installed: "2.2.1", at: now)
        preflight = .preflightAccepted(plan: try LinuxPolicyStore.encoded(plan), preState: pre)
        ack = .startPending(
            acknowledgement: try message(
                OperationSchemaIDsV1.operation_acknowledgement_receipt, ["acceptedAt": acknowledgedAt, "state": "acknowledged", "journalDigest": offer.requestDigest]))
        let policy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(offer.policyIdentity))
        start = .startAccepted(receipt: try message(OperationSchemaIDsV1.operation_start_receipt, ["acceptedAt": now, "state": "running", "policyIdentity": policy]))
        observed = .observed(try LinuxReportTests().homebrew(installed: "2.2.3", at: now + 75))
        let manifest = OperationOutputManifestV1(
            disposition: "not-captured", chunkDigests: [], aggregateDigest: "47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU", redactedBytes: 0, truncated: false)
        let response = OperationResultV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId, offerDigest: offer.offerDigest,
            journalDigest: offer.requestDigest, postStateDigest: offer.requestDigest, containmentReportDigest: offer.requestDigest,
            outputManifest: manifest, completedAt: now + 90)
        result = .resultPending(try LinuxPolicyStore.encoded(response) + Data("\n".utf8))
        let digest = try DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(hashOperationV1(.outputManifest(manifest)))
        resultReceipt = try message(
            OperationSchemaIDsV1.operation_result_receipt,
            ["acceptedAt": now + 91, "containmentReportDigest": offer.requestDigest, "outputManifestDigest": digest, "targetState": "succeeded"])
        let refusal: [String: Any] = ["journalDigest": offer.requestDigest, "stage": "prelaunch", "failureReason": "policy-changed"]
        failure = try message(OperationSchemaIDsV1.operation_failure_request, refusal.merging(["failedAt": now + 60]) { _, new in new })
        failureReceipt = try message(
            OperationSchemaIDsV1.operation_failure_receipt, refusal.merging(["acceptedAt": now + 61, "targetState": "failed"]) { _, new in new })
    }
}

@Suite("Recovering formula operation evidence")
struct OperationJournalTests {
    typealias Store = LinuxPolicyStore
    typealias Host = LinuxPolicyStoreTests.Host

    struct Crash: Codable, Sendable {
        let boundary: Store.Boundary
        let point: AgentFiles.Publication

        var advanced: Bool { boundary == .commit || (boundary == .state && point == .afterRename) }
    }

    @Test("A different attempt, a stale observation or a broken message cannot advance or clear the journal")
    func evidence() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let store = try host.accept(authority.policy())
        let offer = try host.offer(.upgrade)
        let proof = try OperationProof(offer)
        let other = try OperationProof(host.offer(.upgrade, id: offer.operationId))
        try store.record(offer, phase: .received, at: now)
        let wrong = try OperationProof(host.offer(.uninstall))
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: wrong.preflight, at: now) }
        try store.record(offer, phase: proof.preflight, at: now)
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: other.ack, at: now) }
        try store.record(offer, phase: proof.ack, at: now)
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: other.start, at: now) }
        try store.record(offer, phase: proof.start, at: now)
        try store.record(offer, phase: .awaitingInventory, at: now + 1)
        let stale = try LinuxReportTests().homebrew(installed: "2.2.1", at: now)
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: .observed(stale), at: now + 75) }
        #expect(throws: (any Error).self) { try store.record(offer, phase: proof.result, at: now + 90) }
        try store.record(offer, phase: proof.observed, at: now + 75)
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: other.result, at: now + 90) }
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: .resultPending(proof.failure), at: now + 90) }
        try store.record(offer, phase: proof.result, at: now + 90)
        #expect(throws: (any Error).self) { try store.complete(offer, receipt: proof.resultReceipt.dropLast(2)) }
        #expect(throws: Store.Refusal.conflict) { try store.complete(offer, receipt: other.resultReceipt) }
        #expect(try host.open().recover()?.pending?.phase == proof.result)
        try store.complete(offer, receipt: proof.resultReceipt)
    }

    @Test("Old, truncated, linked and foreign files cannot reset journal history")
    func damagedJournal() async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let store = try host.accept(authority.policy())
        let offer = try host.offer()
        let file = URL(fileURLWithPath: machine.state + "/" + Store.name)
        let anchor = URL(fileURLWithPath: machine.state + "/" + Store.anchor)
        let previous = try Data(contentsOf: file)
        // The first store format had a signed floor and a fingerprint-only marker.
        var legacy = try #require(try JSONSerialization.jsonObject(with: previous) as? [String: Any])
        legacy.removeValue(forKey: "format")
        let old = try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys, .withoutEscapingSlashes])
        try old.write(to: file)
        let root = try EffectivePolicyProtocolV2.decodeBootstrap(from: host.bootstrap).policyRootFingerprint
        try Data(root.utf8).write(to: anchor)
        #expect(try host.open().recover()?.floor.identity == offer.policyIdentity)
        let priorAnchor = try Data(contentsOf: anchor)
        try store.record(offer, phase: .received, at: now)
        for (url, rollback) in [(file, old), (anchor, priorAnchor)] {
            let current = try Data(contentsOf: url)
            for bad in [rollback, current.dropLast(), Data()] {
                try bad.write(to: url)
                #expect(throws: (any Error).self) { try host.open().recover() }
            }
            try current.write(to: url)
            let alias = url.path + ".alias"
            try #require(link(url.path, alias) == 0)
            #expect(throws: (any Error).self) { try host.open().recover() }
            try #require(unlink(url.path) == 0)
            #expect(throws: (any Error).self) { try host.open().recover() }
            try #require(symlink(alias, url.path) == 0)
            #expect(throws: (any Error).self) { try host.open().recover() }
            try #require(rename(alias, url.path) == 0)
            #expect(try host.open().recover()?.pending?.offer == offer)
        }
        let second = try Machine()
        defer { second.remove() }
        let other = try await PreviewAuthority(device: second.open(EnrolmentServer(), request: testRequest))
        try Host(second, other).accept(other.policy())
        for url in [file, anchor] {
            try Data(contentsOf: URL(fileURLWithPath: second.state + "/" + url.lastPathComponent)).write(to: url)
            #expect(throws: (any Error).self) { try host.open().recover() }
        }
    }

    @Test(
        "Every publication recovers all old or all new bytes and cannot repeat a completed operation",
        arguments: [Store.Boundary.prepare, .state, .commit], [AgentFiles.Publication.beforeRename, .afterRename])
    func crash(_ boundary: Store.Boundary, _ point: AgentFiles.Publication) async throws {
        let machine = try Machine()
        defer { machine.remove() }
        let authority = try await PreviewAuthority(device: machine.open(EnrolmentServer(), request: testRequest))
        let host = try Host(machine, authority)
        let policy = try authority.policy()
        let crash = Crash(boundary: boundary, point: point)
        await #expect(processExitsWith: .signal(SIGKILL)) { [host = host as Host, policy = policy as Data, crash = crash as Crash] in
            try host.accept(policy, checkpoint: crash.point, boundary: crash.boundary)
        }
        #expect(try (host.open().recover() != nil) == crash.advanced)
        if !crash.advanced { try host.accept(policy) }
        let store = try host.open()
        let offer = try host.offer(.upgrade)
        let proof = try OperationProof(offer)
        var expected = try Store.Entry(offer: offer)
        let events: [Store.Event?] = [.received, proof.preflight, proof.ack, proof.start, .awaitingInventory, proof.observed, proof.result, nil]
        for event in events {
            let before = try host.open().recover()?.pending
            let time: UInt64
            switch event {
            case .awaitingInventory: time = now + 60
            case .observed: time = now + 75
            case .resultPending: time = now + 90
            default: time = now
            }
            await #expect(processExitsWith: .signal(SIGKILL)) {
                [host = host as Host, offer = offer as OperationOfferV1, crash = crash as Crash, event = event as Store.Event?, time = time as UInt64] in
                var child = try host.open()
                child.checkpoint = { if $0 == crash.boundary && $1 == crash.point { kill(getpid(), SIGKILL) } }
                if let event { try child.record(offer, phase: event, at: time) } else { try child.complete(offer, receipt: OperationProof(offer).resultReceipt) }
            }
            if let event { try expected.append(event, at: time, currentPolicy: offer.policyIdentity) }
            let after = event == nil ? nil : expected
            #expect(try host.open().recover()?.pending == (crash.advanced ? after : before))
            if !crash.advanced {
                if let event { try store.record(offer, phase: event, at: time) } else { try store.complete(offer, receipt: proof.resultReceipt) }
            }
            #expect(try host.open().recover()?.pending == after)
        }
        #expect(throws: Store.Refusal.conflict) { try store.record(offer, phase: .received, at: now) }
    }
}
#endif
