#if os(Linux)
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Crypto
import Foundation

/// Additional local evidence is committed in the same publication as the shared journal event.
struct FormulaRecord: Codable {
    let preparedAt: UInt64
    let candidate: FormulaJob.Candidate?
    var startRequest: Data?
    var report: Data?
}

struct FormulaPlan {
    let mutation: OperationPlan?
    let plan: HomebrewDependencyPlanV2
    let preState: OperationPackageState
    let policy: OperationPolicy
    let job: FormulaJob
    let candidate: FormulaJob.Candidate?
    let satisfied: Bool

    init(offer: OperationOfferV1, terms: SignedPolicyPreview, inventory: HomebrewInventorySnapshotV2, resolve: (FormulaJob) throws -> FormulaJob.Candidate?) throws {
        let target = offer.target.identity
        let installed = Self.formula(inventory, target)
        job = try FormulaJob(
            operation: offer.operation, target: offer.target,
            removeAllVersions: offer.operation == .uninstall && (installed?.installed.count ?? 0) > 1)
        let payload = EffectivePolicyPayloadV2(
            formulae: terms.formulae, casks: terms.casks,
            forbiddenLicences: terms.forbiddenLicences.isEmpty ? nil : terms.forbiddenLicences,
            forbiddenPackages: terms.forbiddenPackages.isEmpty ? nil : terms.forbiddenPackages,
            allowedTaps: terms.allowedTaps, upgradeSafety: terms.upgradeSafety)
        policy = try OperationPolicy(identity: offer.policyIdentity, authenticatedPayload: payload)
        guard terms.versionLockAssignment == nil, policy.allowsTap("homebrew/core"), policy.admits(offer.target) else { throw FormulaJob.Refusal.invalid }
        preState = try Self.state(inventory)
        switch offer.operation {
        case .tapAdd: throw FormulaJob.Refusal.invalid
        case .install:
            satisfied = installed != nil
            candidate = satisfied ? nil : try resolve(job)
        case .upgrade:
            guard let installed, !installed.pinned, let linked = installed.linkedVersion,
                installed.installed.contains(where: { $0.version == linked }), terms.upgradeSafety == nil,
                let wanted = try resolve(job)
            else { throw FormulaJob.Refusal.invalid }
            // The current keg may be retained while an older one is linked.
            satisfied = !installed.outdated && linked == wanted.version
            guard satisfied || installed.outdated else { throw FormulaJob.Refusal.invalid }
            candidate = wanted
        case .uninstall:
            guard !terms.formulae.required.contains(target), installed?.pinned != true else { throw FormulaJob.Refusal.invalid }
            satisfied = installed == nil
            // Removal has no bottle, but resolution checks dependants and binds the job to this connection.
            candidate = satisfied ? nil : try resolve(job)
        }
        if !satisfied && offer.operation != .uninstall {
            guard let candidate, !policy.requiresCandidateLicenceEvidence,
                !terms.versionCeilings.contains(where: { $0.package.identity == target }),
                installed?.installed.contains(where: { $0.version == candidate.version }) != true
            else { throw FormulaJob.Refusal.invalid }
        }
        plan = HomebrewDependencyPlanV2(operation: offer.operation, target: offer.target, references: [offer.target])
        // A current installation needs no upgrade. A mutation plan must never admit that case.
        mutation = satisfied ? nil : try OperationPlan(offer: offer, policy: policy, state: preState, prediction: plan)
    }

    /// Homebrew can retain older kegs. An unlinked set has no unambiguous current version.
    private static func activeVersion(_ formula: HomebrewInventoryFormulaV1) -> String? {
        if let linked = formula.linkedVersion {
            return formula.installed.contains { $0.version == linked } ? linked : nil
        }
        return formula.installed.count == 1 ? formula.installed.first?.version : nil
    }

    static func formula(_ snapshot: HomebrewInventorySnapshotV2, _ identity: String) -> HomebrewInventoryFormulaV1? {
        snapshot.content.installed.formulae.first { ($0.identity.tap ?? "") + "/" + $0.identity.token == identity }
    }

    static func state(_ snapshot: HomebrewInventorySnapshotV2) throws -> OperationPackageState {
        guard snapshot.content.installed.casks.isEmpty, snapshot.content.outdated.casks.isEmpty else { throw FormulaJob.Refusal.invalid }
        return try OperationPackageState(
            entries: snapshot.content.installed.formulae.map { formula in
                guard let tap = formula.identity.tap, !formula.installed.isEmpty else { throw FormulaJob.Refusal.invalid }
                let reference = HomebrewPackageReferenceV1(kind: .formula, identity: tap + "/" + formula.identity.token)
                let digest = try Data(SHA256.hash(data: LinuxPolicyStore.encoded(formula)))
                return OperationPackageState.Entry(reference: reference, contentDigest: digest, isOutdated: formula.outdated)
            })
    }

    func completion(_ post: HomebrewInventorySnapshotV2, exited: Bool) -> OperationPlan.Completion {
        guard exited else { return .failed }
        if job.operation == .uninstall && Self.formula(post, job.target.identity) != nil { return .failed }
        if let candidate {
            guard let installed = Self.formula(post, job.target.identity),
                (job.operation == .upgrade ? installed.linkedVersion : Self.activeVersion(installed)) == candidate.version, !installed.outdated
            else { return .failed }
        }
        return .succeeded
    }
}
#endif
