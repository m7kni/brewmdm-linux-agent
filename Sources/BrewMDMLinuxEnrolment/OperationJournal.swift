#if os(Linux)
import BrewMDMProtocol
import Foundation

extension LinuxPolicyStore {
    /// Retain the original bytes. A restart must never rebuild a message from a newer
    /// observation or assume it can repeat an accepted start.
    enum Event: Codable, Equatable, Sendable {
        case received
        case preflightAccepted(plan: Data, preState: Data)
        case startPending(acknowledgement: Data)
        case startAccepted(receipt: Data)
        case awaitingInventory
        case observed(Data)
        case resultPending(Data)

        var requiresCurrentPolicy: Bool {
            switch self {
            case .received, .preflightAccepted, .startPending, .startAccepted: true
            case .awaitingInventory, .observed, .resultPending: false
            }
        }
    }

    struct Step: Codable, Equatable {
        let event: Event
        let at: UInt64
    }

    struct Entry: Codable, Equatable {
        let offer: OperationOfferV1
        private(set) var steps: [Step] = []
        var phase: Event? { steps.last?.event }

        func validate() throws {
            guard !steps.isEmpty else { throw Refusal.unsafe }
            var copy = Entry(offer: offer)
            for step in steps { try copy.append(step.event, at: step.at) }
        }

        mutating func append(_ event: Event, at now: UInt64) throws {
            let previous = steps.last?.at ?? offer.offeredAt
            guard now >= previous, !event.requiresCurrentPolicy || now < offer.leaseExpiresAt else { throw Refusal.conflict }
            switch (phase, event) {
            case (nil, .received), (.startAccepted, .awaitingInventory): break
            case (.received, .preflightAccepted(let bytes, let preState)):
                guard bytes.count <= OperationTransportLimitsV1.messageIngressBytes else { throw Refusal.unsafe }
                let plan = try JSONDecoder().decode(HomebrewDependencyPlanV2.self, from: bytes)
                guard try LinuxPolicyStore.encoded(plan) == bytes, plan.operation == offer.operation, plan.target == offer.target,
                    plan.references.allSatisfy({ $0.kind == .formula })
                else { throw Refusal.conflict }
                _ = try buildHomebrewDependencyPlanBytesV2(operation: plan.operation, target: plan.target, references: plan.references)
                try checkInventory(preState, after: previous, at: now, preflight: true)
            case (.preflightAccepted, .startPending(let bytes)):
                let ack = try decodeOperationAcknowledgementReceiptV1(bytes)
                try match(ack.operationId, ack.deliveryAttemptId, ack.offerDigest, ack.acceptedAt, previous...now)
            case (.startPending, .startAccepted(let bytes)):
                let receipt = try decodeOperationStartReceiptV1(bytes)
                guard receipt.policyIdentity == offer.policyIdentity else { throw Refusal.conflict }
                try match(receipt.operationId, receipt.deliveryAttemptId, receipt.offerDigest, receipt.acceptedAt, previous...now)
            case (.awaitingInventory, .observed(let bytes)):
                try checkInventory(bytes, after: previous, at: now, preflight: false)
            case (_, .resultPending(let bytes)):
                try checkResult(bytes, times: previous...now)
            default: throw Refusal.invalidTransition
            }
            steps.append(Step(event: event, at: now))
        }

        private func checkResult(_ bytes: Data, times: ClosedRange<UInt64>) throws {
            let stage: String
            switch phase {
            case .received, .preflightAccepted, .startPending: stage = "prelaunch"
            case .startAccepted, .awaitingInventory: stage = "post-start"
            case .observed:
                if let result = try? decodeOperationResultV1(bytes) {
                    return try match(result.operationId, result.deliveryAttemptId, result.offerDigest, result.completedAt, times)
                }
                stage = "post-start"
            default: throw Refusal.invalidTransition
            }
            let failure = try decodeOperationFailureRequestV1(bytes)
            guard failure.stage == stage else { throw Refusal.conflict }
            try match(failure.operationId, failure.deliveryAttemptId, failure.offerDigest, failure.failedAt, times)
        }

        func checkCompletion(_ bytes: Data) throws {
            guard case .resultPending(let pending) = phase else { throw Refusal.invalidTransition }
            if let result = try? decodeOperationResultV1(pending) {
                let receipt = try decodeOperationResultReceiptV1(bytes)
                let digest = try hashOperationV1(.outputManifest(result.outputManifest))
                guard receipt.containmentReportDigest == result.containmentReportDigest,
                    receipt.outputManifestDigest == DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(digest)
                else { throw Refusal.conflict }
                try match(receipt.operationId, receipt.deliveryAttemptId, receipt.offerDigest, receipt.acceptedAt, result.completedAt...UInt64.max)
            } else {
                let failure = try decodeOperationFailureRequestV1(pending)
                let receipt = try decodeOperationFailureReceiptV1(bytes)
                guard receipt.journalDigest == failure.journalDigest, receipt.stage == failure.stage, receipt.failureReason == failure.failureReason else {
                    throw Refusal.conflict
                }
                try match(receipt.operationId, receipt.deliveryAttemptId, receipt.offerDigest, receipt.acceptedAt, failure.failedAt...UInt64.max)
            }
        }

        private func match(_ operation: String, _ attempt: String, _ digest: String, _ at: UInt64, _ times: ClosedRange<UInt64>) throws {
            guard operation == offer.operationId, attempt == offer.deliveryAttemptId, digest == offer.offerDigest, times.contains(at) else { throw Refusal.conflict }
        }

        private func checkInventory(_ bytes: Data, after previous: UInt64, at now: UInt64, preflight: Bool) throws {
            let snapshot = try HomebrewInventoryConformance.decodeSnapshotV2(from: bytes)
            let clock = ISO8601DateFormatter()
            clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard snapshot.content.installed.casks.isEmpty, snapshot.content.outdated.casks.isEmpty,
                let time = clock.date(from: snapshot.collectedAt)?.timeIntervalSince1970,
                time < Double(now) + 1, time >= Double(previous) + (preflight ? 0 : 1)
            else { throw Refusal.conflict }
        }
    }
}
#endif
