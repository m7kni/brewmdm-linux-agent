#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Crypto
import Foundation

package enum FormulaRoute: Sendable {
    case poll
    case acknowledge(String)
    case start(String)
    case containment
    case result(String)
    case failure(String)
}

/// A run holds one authenticated worker connection and its prefix lock. Only the stack frame
/// which first records a start receipt can hand a job to the worker.
struct FormulaExecutor {
    enum Step: CaseIterable, Sendable { case received, prepared, acknowledged, startRequested, startAccepted, launched, awaitingInventory, observed, resultPending }
    let store: LinuxPolicyStore
    let now: () -> UInt64
    let wait: () async throws -> Void
    let policy: () async throws -> Data
    let observe: () throws -> Data
    let resolve: (FormulaJob) throws -> FormulaJob.Candidate?
    let launch: (FormulaJob, FormulaJob.Candidate?, FormulaDeadline) throws -> Void
    let request: (FormulaRoute, Data) async throws -> Data
    var currentDate: (() -> Date)?
    let enabled: () -> Bool
    var bootTime: () throws -> UInt64 = FormulaDeadline.now
    var checkpoint: (Step) throws -> Void = { _ in }

    func run() async throws {
        guard store.formulaReader else { throw FormulaJob.Refusal.unavailable }
        if let pending = try store.recover()?.pending {
            switch pending.phase {
            case .resultPending(let bytes):
                return try await deliver(pending.offer, bytes)
            case .startAccepted, .awaitingInventory, .observed:
                return try await finish(pending, live: nil, exited: false)
            default:
                // A recovered offer has no live monotonic deadline. If a start
                // could have reached the server, replay just that request.
                if try store.execution()?.startRequest != nil {
                    return try await start(pending.offer, deadline: nil)
                }
                return try await refuse(pending.offer)
            }
        }
        guard enabled() else { return }
        let sentAt = try bootTime()
        let bytes = try await request(.poll, Data())
        guard !bytes.isEmpty else { return }
        let offer = try decodeOperationOfferV1(bytes)
        guard offer.targetBinding == store.binding, verifyOperationOfferDigestV1(offer) else {
            throw FormulaJob.Refusal.invalid
        }
        let deadline = try FormulaDeadline(expires: offer.leaseExpiresAt, serverTime: offer.offeredAt, sentAt: sentAt)
        guard try bootTime() < deadline.bootNanoseconds else { throw FormulaJob.Refusal.changed }
        _ = try await verify(offer, observation: observe(), deadline: deadline)
        try store.record(offer, phase: .received, at: now())
        try checkpoint(.received)
        try await prepare(offer, deadline: deadline)
    }

    private func entry() throws -> OperationEvidence {
        guard let value = try store.recover()?.pending else { throw FormulaJob.Refusal.unavailable }
        return value
    }

    private func verify(_ offer: OperationOfferV1, observation: Data, deadline: FormulaDeadline) async throws -> FormulaPlanInputs {
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: observation)
        let bytes = try await policy()
        let terms = try store.catalogueTerms(bytes, inventory: snapshot, at: currentDate?() ?? Date(timeIntervalSince1970: Double(now())))
        guard let floor = try store.recover()?.floor, (2...4).contains(floor.version), floor.identity == offer.policyIdentity,
            try bootTime() < deadline.bootNanoseconds
        else {
            throw FormulaJob.Refusal.changed
        }
        return FormulaPlanInputs(snapshot: snapshot, terms: terms)
    }

    private struct FormulaPlanInputs {
        let snapshot: HomebrewInventorySnapshotV2
        let terms: SignedPolicyPreview
    }

    private func inspect(_ offer: OperationOfferV1, _ observation: Data, deadline: FormulaDeadline) async throws -> FormulaPlan {
        let inputs = try await verify(offer, observation: observation, deadline: deadline)
        return try FormulaPlan(offer: offer, terms: inputs.terms, inventory: inputs.snapshot, resolve: resolve)
    }

    private func prepare(_ offer: OperationOfferV1, deadline: FormulaDeadline) async throws {
        guard enabled() else { return try await refuse(offer) }
        let bytes: Data
        let checked: FormulaPlan
        do {
            bytes = try observe()
            checked = try await inspect(offer, bytes, deadline: deadline)
        } catch { return try await refuse(offer) }
        let time = now()
        guard try bootTime() < deadline.bootNanoseconds else { return try await refuse(offer) }
        try store.record(
            offer, phase: .preflightAccepted(plan: LinuxPolicyStore.encoded(checked.plan), preState: bytes),
            at: time, execution: FormulaRecord(preparedAt: time, candidate: checked.candidate))
        try checkpoint(.prepared)

        let journal = try journalDigest(offer)
        let ack = OperationAcknowledgementRequestV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest, journalDigest: journal, acknowledgedAt: time)
        let bytesToSend = try wire(ack)
        let reply: Data
        let sentAt = try bootTime()
        guard sentAt < deadline.bootNanoseconds else { return try await refuse(offer) }
        do { reply = try await request(.acknowledge(offer.operationId), bytesToSend) } catch FormulaJob.Refusal.changed { return try await refuse(offer) }
        let receipt = try decodeOperationAcknowledgementReceiptV1(reply)
        guard receipt.journalDigest == journal else { throw FormulaJob.Refusal.invalid }
        let remaining = try FormulaDeadline(expires: offer.leaseExpiresAt, serverTime: receipt.acceptedAt, sentAt: sentAt)
        let launchDeadline = deadline.shortened(by: remaining)
        guard try bootTime() < launchDeadline.bootNanoseconds else { return try await refuse(offer) }
        try store.record(offer, phase: .startPending(acknowledgement: reply), at: now())
        try checkpoint(.acknowledged)
        try await start(offer, deadline: launchDeadline)
    }

    private func start(_ offer: OperationOfferV1, deadline: FormulaDeadline?) async throws {
        let value = try entry()
        guard let record = try store.execution(), value.events.count >= 2,
            case .preflightAccepted(let plan, let pre) = value.events[1]
        else { throw FormulaJob.Refusal.unavailable }
        let state = try FormulaPlan.state(HomebrewInventoryConformance.decodeSnapshotV2(from: pre))
        let journal = try journalDigest(offer)
        guard case .startPending(let ack) = value.phase else { throw FormulaJob.Refusal.invalid }
        let start = try OperationStartRequestV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId,
            offerDigest: offer.offerDigest, journalDigest: journal, policyIdentity: offer.policyIdentity,
            preStateDigest: digest(state.digest), requestedAt: decodeOperationAcknowledgementReceiptV1(ack).acceptedAt)
        let before: FormulaPlan?
        let startBytes = try wire(start)
        if let dispatched = record.startRequest {
            guard dispatched == startBytes else { throw FormulaJob.Refusal.changed }
            // A previous request may already have committed. Only the identical replay can tell.
            before = nil
        } else {
            guard let deadline else { return try await refuse(offer) }
            do {
                let fresh = try await inspect(offer, observe(), deadline: deadline)
                guard try LinuxPolicyStore.encoded(fresh.plan) == plan, fresh.preState == state, fresh.candidate == record.candidate,
                    try bootTime() < deadline.bootNanoseconds
                else { throw FormulaJob.Refusal.changed }
                before = fresh
            } catch { return try await refuse(offer) }
            guard enabled() else { return try await refuse(offer) }
            try store.reserveStart(offer, bytes: startBytes, deadline: deadline, bootTime: bootTime)
            try checkpoint(.startRequested)
        }
        let receipt: Data
        do { receipt = try await request(.start(offer.operationId), startBytes) } catch FormulaJob.Refusal.changed { return try await refuse(offer) }
        try store.record(offer, phase: .startAccepted(receipt: receipt), at: now())
        try checkpoint(.startAccepted)
        guard let deadline, let before else {
            return try await finish(entry(), live: nil, exited: false)
        }
        var live: FormulaPlan?
        var exited = false
        do {
            guard enabled() else { throw FormulaJob.Refusal.changed }
            let fresh = try await inspect(offer, observe(), deadline: deadline)
            guard try LinuxPolicyStore.encoded(fresh.plan) == plan, fresh.preState == state, fresh.candidate == record.candidate,
                try bootTime() < deadline.bootNanoseconds
            else { throw FormulaJob.Refusal.changed }
            if let mutation = before.mutation {
                try mutation.recheckAfterStart(state: fresh.preState, policy: fresh.policy, prediction: fresh.plan)
            }
            // Resolution can use the network. Check the server head once more before handoff.
            _ = try await verify(offer, observation: pre, deadline: deadline)
            live = fresh
            if !fresh.satisfied { try launch(fresh.job, fresh.candidate, deadline) }
            exited = true
        } catch {
            // A lost worker reply cannot establish failure or success.
            live = nil
        }
        try checkpoint(.launched)
        try await finish(entry(), live: live, exited: exited)
    }

    private func finish(_ pending: OperationEvidence, live: FormulaPlan?, exited: Bool) async throws {
        let offer = pending.offer
        guard var record = try store.execution(), case .preflightAccepted(let planBytes, let pre) = pending.events[1] else { throw FormulaJob.Refusal.invalid }
        if case .startAccepted = pending.phase {
            try store.record(offer, phase: .awaitingInventory, at: now())
            try checkpoint(.awaitingInventory)
        }
        let post: Data
        if case .observed(let saved) = pending.phase {
            post = saved
        } else {
            post = try await postLaunchInventory(offer)
            try checkpoint(.observed)
        }
        let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: post)
        let state = try FormulaPlan.state(snapshot)
        let before = try FormulaPlan.state(HomebrewInventoryConformance.decodeSnapshotV2(from: pre))
        let plan = try JSONDecoder().decode(HomebrewDependencyPlanV2.self, from: planBytes)
        let planDigest = try hashHomebrewDependencyPlanV2(operation: plan.operation, target: plan.target, references: plan.references)
        let reconciliation = try live.flatMap { try $0.mutation?.reconcile(policy: $0.policy, postState: state, completion: $0.completion(snapshot, exited: exited)) }
        let unchanged = live?.satisfied == true && exited && state == before
        let outcome: HomebrewContainmentOutcomeV1 = unchanged ? .executedContained : reconciliation?.outcome ?? .containmentUnknown
        let report = HomebrewContainmentReportV1(
            executionId: offer.operationId, operation: offer.operation, target: offer.target,
            effectiveRevision: offer.policyIdentity.effectiveRevision, authenticatedEnvelopeDigest: offer.policyIdentity.authenticatedEnvelopeDigest,
            planDigest: digest(planDigest), preStateDigest: digest(before.digest), postStateDigest: outcome == .containmentUnknown ? nil : digest(state.digest),
            outcome: outcome, unexpectedChanges: reconciliation?.unexpectedChanges ?? [])
        // The wire schema requires an explicit null for an uncertain observation.
        guard var object = try JSONSerialization.jsonObject(with: wire(report)) as? [String: Any] else { throw FormulaJob.Refusal.invalid }
        if report.postStateDigest == nil { object["postStateDigest"] = NSNull() }
        let reportBytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        _ = try decodeHomebrewContainmentReportV1(reportBytes)
        record.report = reportBytes
        let manifest = OperationOutputManifestV1(disposition: "not-captured", chunkDigests: [], aggregateDigest: digest(Data(SHA256.hash(data: Data()))), redactedBytes: 0, truncated: false)
        let result = try OperationResultV1(
            operationId: offer.operationId, deliveryAttemptId: offer.deliveryAttemptId, offerDigest: offer.offerDigest,
            journalDigest: journalDigest(offer), postStateDigest: report.postStateDigest, containmentReportDigest: digest(hashHomebrewContainmentReportV1(report)),
            outputManifest: manifest, completedAt: now())
        let bytes = try wire(result)
        try store.record(offer, phase: .resultPending(bytes), at: now(), execution: record)
        try checkpoint(.resultPending)
        try await deliver(offer, bytes)
    }

    private func postLaunchInventory(_ offer: OperationOfferV1) async throws -> Data {
        try await wait()
        let first = try observe()
        let finished = now()
        do {
            try store.record(offer, phase: .observed(first), at: finished)
            return first
        } catch LinuxPolicyStore.Refusal.conflict {
            // The journal permits a new marker only if the clock moved behind the old one.
            // An unrelated conflict must not widen the observation window.
            do {
                try store.record(offer, phase: .awaitingInventory, at: finished)
            } catch LinuxPolicyStore.Refusal.invalidTransition {
                throw LinuxPolicyStore.Refusal.conflict
            }
        }
        try checkpoint(.awaitingInventory)
        // Retry once. Another correction leaves the marker for the next report.
        try await wait()
        let fresh = try observe()
        try store.record(offer, phase: .observed(fresh), at: now())
        return fresh
    }

    private func refuse(_ offer: OperationOfferV1) async throws {
        let bytes =
            try JSONSerialization.data(
                withJSONObject: [
                    "schemaId": OperationSchemaIDsV1.operation_failure_request, "protocolVersion": 1,
                    "operationId": offer.operationId, "deliveryAttemptId": offer.deliveryAttemptId, "offerDigest": offer.offerDigest,
                    "journalDigest": journalDigest(offer), "stage": "prelaunch", "failureReason": "authoritative-state-unavailable", "failedAt": now(),
                ], options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        try store.record(offer, phase: .resultPending(bytes), at: now())
        try await deliver(offer, bytes)
    }

    private func deliver(_ offer: OperationOfferV1, _ bytes: Data) async throws {
        let receipt: Data
        var removalVerified = false
        if let report = try store.execution()?.report {
            let expected = try decodeHomebrewContainmentReportV1(report)
            let answer = try await request(.containment, report)
            guard let object = try JSONSerialization.jsonObject(with: answer) as? [String: Any],
                let status = object["status"] as? String, ["committed", "replayed"].contains(status),
                let response = object["receipt"] as? [String: Any], response["executionId"] as? String == offer.operationId,
                response["outcome"] as? String == expected.outcome.rawValue
            else { throw FormulaJob.Refusal.invalid }
            receipt = try await request(.result(offer.operationId), bytes)
            removalVerified = expected.operation == .uninstall && expected.outcome == .executedContained
        } else {
            _ = try decodeOperationFailureRequestV1(bytes)
            receipt = try await request(.failure(offer.operationId), bytes)
        }
        try store.complete(offer, receipt: receipt)
        if removalVerified {
            FileHandle.standardError.write(Data("Removal verified. No installed versions of the requested formula remain.\n".utf8))
        }
    }

    private func wire(_ message: some Encodable) throws -> Data { try LinuxPolicyStore.encoded(message) + Data("\n".utf8) }
    private func digest(_ bytes: Data) -> String { DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes) }
    private func journalDigest(_ offer: OperationOfferV1) throws -> String { try digest(Data(SHA256.hash(data: LinuxPolicyStore.encoded(offer)))) }
}
#endif
