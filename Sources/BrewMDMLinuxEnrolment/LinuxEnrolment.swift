#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMEnrollmentCore
import BrewMDMProtocol
import Foundation

/// Opens the enrolment this device has, or makes the one that an administrator asked for.
///
/// The server does not give a completed enrolment to a new process, so one run repeats each step for
/// as long as an answer may still come.
struct LinuxEnrolment {
    private static let claimWaits: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    private static let completionWaits = claimWaits + [.seconds(15), .seconds(30), .seconds(30), .seconds(30), .seconds(30)]

    let inputs: AgentInputs
    let store: LinuxBindingStore
    let key: any DeviceIdentitySigningKey
    let transport: (EnrollmentOrigin) -> any EnrollmentHTTPTransport
    var unixSeconds: @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970)) }
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// Returns only when this device has a verified enrolment. Every other outcome is thrown.
    @discardableResult
    func run() async throws(AgentOutcome) -> (device: DeviceEnrollmentBindingV5, origin: EnrollmentOrigin) {
        let record = try store.read()
        let settings = try inputs.readSettings()
        if let record {
            // The record alone cannot say which server it should name.
            guard let settings else { throw .unusableSettings }
            return try await verify(record, origin: try settings.origin())
        }
        guard let settings, let request = try inputs.readRequest() else { throw .notEnrolled }
        let origin = try settings.origin()
        let binding = try await enrol(request, origin: origin)
        try store.create(binding)
        // Report only what a later start will find.
        guard let stored = try store.read() else { throw .enrolmentNotStored }
        return try await verify(stored, origin: origin)
    }

    private func verify(
        _ record: Data, origin: EnrollmentOrigin
    ) async throws(AgentOutcome) -> (device: DeviceEnrollmentBindingV5, origin: EnrollmentOrigin) {
        let publicKey = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(try await publicPoint())
        do {
            let context = try EnrollmentDeclaredCustody.linuxRootSigner.bindingContext(origin: origin)
            let device = try DeviceEnrollmentBindingProtocolV5.openRecord(record, publicKey: publicKey, context: context)
            return (device, origin)
        } catch {
            throw .damagedEnrolment
        }
    }

    /// Returns the signed binding. The shared client gives one only after the receipt matched the claim.
    private func enrol(_ request: EnrolmentRequest, origin: EnrollmentOrigin) async throws(AgentOutcome) -> Data {
        guard let token = EnrolmentRequest.tokenBytes(request.token) else { throw .tokenRefused }
        // The shared client reports a missing signer like a refusal, so ask here first.
        _ = try await publicPoint()
        let client = InteractiveDeviceEnrollmentClient(
            origin: origin, signingKey: key, custody: .linuxRootSigner, transport: transport(origin),
            platformPrefixValidator: LinuxHomebrewPrefix(), unixSeconds: unixSeconds,
            idempotencyKey: { UUID().uuidString.lowercased() })
        let result: EnrollmentResult
        do {
            let pending = try await repeating(Self.claimWaits) {
                try await client.beginManaged(token: token, proposedDeviceName: request.deviceName)
            }
            try await repeating(Self.completionWaits) { try await pending.provePreapproval() }
            result = try await repeating(Self.completionWaits) { try await pending.complete() }
        } catch {
            throw Self.outcome(of: error)
        }
        guard let binding = result.localBinding,
            let record = try? await DeviceIdentityProofBuilder(signingKey: key).makeBindingRecord(binding)
        else { throw .enrolmentNotStored }
        return record
    }

    private func publicPoint() async throws(AgentOutcome) -> Data {
        do {
            return try await key.publicKeyX963()
        } catch {
            throw .signerUnavailable
        }
    }

    /// Repeats a step only when the shared client says that a repeat is safe.
    private func repeating<Value: Sendable>(
        _ waits: [Duration], _ step: @Sendable () async throws -> Value
    ) async throws -> Value {
        for wait in waits {
            do {
                return try await step()
            } catch EnrollmentTransportError.retryable {
                try await pause(wait)
            }
        }
        return try await step()
    }

    private static func outcome(of error: any Error) -> AgentOutcome {
        guard let error = error as? EnrollmentTransportError else { return .serverRefused }
        switch error {
        case .tokenRefused: return .tokenRefused
        case .retryable: return .unreachable
        case .blocked: return .nameInUse
        case .invalidInput: return .unusableSettings
        default: return .serverRefused
        }
    }
}

/// Homebrew has one supported place on Linux. The daemon cannot see it, and does not need to.
private struct LinuxHomebrewPrefix: EnrollmentPlatformPrefixValidationProviding {
    func beginValidation() throws -> EnrollmentPlatformPrefixValidation {
        let binding = try EnrollmentPlatformPrefixBinding(platform: "linux", homebrewPrefix: "/home/linuxbrew/.linuxbrew")
        return EnrollmentPlatformPrefixValidation(
            binding: binding, canonicalProposal: try binding.canonicalProposalData(), recheck: {})
    }
}
#endif
