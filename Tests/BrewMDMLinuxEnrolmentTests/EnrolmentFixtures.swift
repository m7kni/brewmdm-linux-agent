#if os(Linux)
@testable import BrewMDMLinuxEnrolment
@testable import BrewMDMLinuxSigner
import BrewMDMDeviceProof
import BrewMDMEnrollmentCore
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc
import Synchronization
import Testing

let now: UInt64 = 1_785_751_200
let testToken = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: 7, count: 32))
let testRequest = EnrolmentRequest(token: testToken, deviceName: "Build host")

private struct EveryPeer: SignerPeerChecking {
    func admits(_: Int32) -> Bool { true }
}

/// The real signer service on a real socket, with a key in memory.
final class RunningSigner: Sendable {
    let path = NSTemporaryDirectory() + "/e-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
    private let listener: Int32
    private let isStopping = Mutex(false)
    private let ended = DispatchSemaphore(value: 0)

    init(key: Data = P256.Signing.PrivateKey().rawRepresentation) throws {
        listener = brewmdm_listen(path)
        try #require(listener >= 0)
        let signingKey = try P256.Signing.PrivateKey(rawRepresentation: key)
        Thread.detachNewThread { [self] in
            let service = SignerService(key: signingKey, peers: EveryPeer(), patienceMilliseconds: 1000)
            do {
                while !isStopping.withLock({ $0 }) { try service.serveNext(on: listener) }
            } catch { Issue.record(error) }
            ended.signal()
        }
    }

    func stop() {
        isStopping.withLock { $0 = true }
        // Wakes the thread, which waits for a connection.
        close(brewmdm_connect(path))
        ended.wait()
        close(listener)
        unlink(path)
    }
}

/// One machine: its state, its settings and its signer.
struct Machine {
    /// Set only for reports with a synthetic kernel security state.
    var security: LinuxKernelSecurity?
    let root = NSTemporaryDirectory() + "/brewmdm-machine-\(UUID().uuidString)"
    let signer: RunningSigner
    var state: String { root + "/state" }
    var binding: String { state + "/" + LinuxBindingStore.name }
    var origin: MachineOrigin? = MachineOrigin(machine: "fixture", addresses: ["adapter"])
    var store: LinuxBindingStore { LinuxBindingStore(directory: state, isPersistent: { _ in true }, machine: { origin }) }

    init(key: Data = P256.Signing.PrivateKey().rawRepresentation) throws {
        signer = try RunningSigner(key: key)
        try #require(mkdir(root, 0o700) == 0 && mkdir(state, 0o700) == 0 && mkdir(root + "/settings", 0o755) == 0)
        try use(server: "https://mdm.example.com")
    }

    func use(server: String) throws {
        try JSONEncoder().encode(AgentSettings(server: server)).write(to: URL(fileURLWithPath: root + "/settings/agent.json"))
        try #require(chmod(root + "/settings/agent.json", 0o644) == 0)
    }

    /// One start of the daemon. It returns the outcome that the process would exit with.
    func start(_ server: EnrolmentServer, request: EnrolmentRequest? = nil, trustsSigner: Bool = true) async throws -> AgentOutcome {
        do {
            _ = try await open(server, request: request, trustsSigner: trustsSigner)
            return .enrolled
        } catch let outcome as AgentOutcome {
            return outcome
        }
    }

    /// One start of the daemon that must end with an enrolment.
    func open(
        _ server: EnrolmentServer, request: EnrolmentRequest? = nil, trustsSigner: Bool = true
    ) async throws -> DeviceEnrollmentBindingV5 {
        try await run(server, request: request, trustsSigner: trustsSigner).device
    }

    func run(
        _ server: EnrolmentServer, request: EnrolmentRequest?, trustsSigner: Bool = true
    ) async throws -> LinuxEnrolment.Enrolled {
        let file = root + "/request"
        try (request.map { try JSONEncoder().encode($0) } ?? Data()).write(to: URL(fileURLWithPath: file))
        let descriptor = Glibc.open(file, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let enrolment = LinuxEnrolment(
            inputs: AgentInputs(settingsDirectory: root + "/settings", settingsOwner: geteuid(), request: descriptor),
            store: store, key: LinuxSignerClient(socketPath: signer.path, trusts: { _ in trustsSigner }),
            transport: { _ in server }, unixSeconds: { now }, pause: { _ in })
        return try await enrolment.run()
    }

    func remove() {
        signer.stop()
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// Answers as the server does for one token, and keeps what it was sent.
actor EnrolmentServer: EnrollmentHTTPTransport, LinuxBootstrapTransport {
    private(set) var bootstrapRequests = 0

    func policyBootstrap(_ credential: DeviceSessionCredential) async throws -> Data {
        bootstrapRequests += 1
        return Data("invalid bootstrap".utf8)
    }

    enum Step: CaseIterable { case claim, proof, challenge, completion }

    private(set) var claims = [Data]()
    private(set) var completions = [Data]()
    private(set) var completionKeys = [String]()
    private(set) var requestCount = 0
    private var unanswered: Set<Step>
    private let receiptChanges: [String: any Sendable]
    private var isUsed = false
    private var enrolledKeys = Set<String>()
    var unavailable = false
    func stopClaims() { unavailable = true }
    private var claimedKey = ""

    /// `losing` names the steps whose first answer is lost after the server has acted on the request.
    init(losing unanswered: Set<Step> = [], receipt changes: [String: any Sendable] = [:]) {
        self.unanswered = unanswered
        receiptChanges = changes
    }

    /// Another token for the same server, which remembers the keys it has enrolled.
    func issueToken() { isUsed = false }

    private func answer(_ step: Step, _ status: Int, _ fields: [String: Any]?) throws -> EnrollmentHTTPResponse {
        if unanswered.remove(step) != nil { throw EnrollmentHTTPTransportError.transportFailedPostDispatch }
        let body = try fields.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return EnrollmentHTTPResponse(statusCode: status, retryAfter: nil, body: body)
    }

    func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
        requestCount += 1
        claims.append(body)
        if unavailable { return try answer(.claim, 500, nil) }
        let claim = try PreauthorisedEnrollmentProtocolV2.decodeClaimInitiationV3(body)
        guard !isUsed, claim.preAuthorization == testToken else {
            return try answer(
                .claim, 403,
                ["messageType": "preauthorized-claim-refused", "protocolVersion": 2, "reason": "authorization-refused"])
        }
        claimedKey = claim.publicKey
        let digest = try PreauthorisedEnrollmentProtocolV2.claimProofDigestV3(
            claim,
            coordinates: PreauthorisedClaimCoordinatesV3(
                authorizationUseId: id(1), claimId: id(2), challengeId: id(3), deviceId: id(4), keyId: id(5)))
        return try answer(
            .claim, claims.count == 1 ? 201 : 200,
            [
                "messageType": "preauthorized-claim-created", "protocolVersion": 2, "instanceId": id(0), "claimId": id(2),
                "authorizationUseId": id(1), "claimSecret": encoded(1), "expiresAt": now + 600,
                "proofKind": "enrollment-key-possession", "challenge": encoded(2), "challengeId": id(3), "deviceId": id(4),
                "keyId": id(5), "method": "POST", "registeredRoute": "/agent/v1/enrollment/complete", "issuedAt": now,
                "challengeExpiresAt": now + 300, "bodyDigest": digest,
            ])
    }

    func provePreapproval(body _: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        requestCount += 1
        isUsed = true
        return try answer(.proof, 204, nil)
    }

    func claimChallenge(body: Data, claimID _: String, claimSecret _: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        requestCount += 1
        return try answer(
            .challenge, 200,
            row([
                "messageType": "enrollment-commitment-challenge", "protocolVersion": 2, "instanceId": id(0),
                "proofKind": "enrollment-commitment", "challenge": encoded(3), "challengeId": id(6), "deviceId": id(4),
                "keyId": id(5), "deviceAuthorityVersion": 1, "expectedPolicyKeyEpoch": 1, "method": "POST",
                "registeredRoute": "/agent/v1/enrollment/complete", "issuedAt": now, "expiresAt": now + 300,
                "bodyDigest": DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(SHA256.hash(data: body))),
            ]))
    }

    func completeEnrollment(
        body: Data, claimID _: String, claimSecret _: DeviceClaimSecret, idempotencyKey: String
    ) async throws -> EnrollmentHTTPResponse {
        requestCount += 1
        let isRepeat = completions.last == body && completionKeys.last == idempotencyKey
        completions.append(body)
        completionKeys.append(idempotencyKey)
        // An active device already holds this key.
        guard isRepeat || enrolledKeys.insert(claimedKey).inserted else { return try answer(.completion, 401, nil) }
        let receipt = row([
            "protocolVersion": 2, "instanceId": id(0), "claimId": id(2), "deviceId": id(4), "keyId": id(5), "sessionId": id(7),
            "deviceName": "Build host", "placement": NSNull(), "deviceAuthorityVersion": 1, "expectedPolicyKeyEpoch": 1,
            "enrolledAt": now, "sessionIdleExpiresAt": now + 300, "sessionAbsoluteExpiresAt": now + 900,
        ]).merging(receiptChanges) { _, new in new }
        if isRepeat { return try answer(.completion, 200, ["credentialState": "not-reissued", "receipt": receipt]) }
        let session: [String: Any] = [
            "messageType": "device-session", "protocolVersion": 2, "authorizationScheme": "Bearer", "sessionToken": encoded(4),
            "issuedAt": now, "idleExpiresAt": now + 300, "expiresAt": now + 900,
        ]
        return try answer(.completion, 200, ["credentialState": "issued", "receipt": receipt, "session": session])
    }

    private func row(_ fields: [String: Any]) -> [String: Any] {
        fields.merging([
            "platform": "linux", "deviceIdentityCustody": "root-key-file-root-signer/v1",
            "homebrewPrefix": "/home/linuxbrew/.linuxbrew",
        ]) { _, new in new }
    }

    private func id(_ number: Int) -> String { "123e4567-e89b-42d3-a456-42661417400\(number)" }

    private func encoded(_ byte: UInt8) -> String {
        DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(Data(repeating: byte, count: 32))
    }
}
#endif
