#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMEnrollmentCore
import BrewMDMLinuxEnrolment
import BrewMDMProtocol
import Foundation
import FoundationNetworking

/// Sends the enrolment messages, and the reports of an enrolled device, to the one server in the
/// settings. It never follows a redirect.
///
/// It has a module of its own so that only the daemon links the network library. The other commands
/// must not load it: some systems print a warning when they do.
package struct EnrolmentHTTPClient: EnrollmentHTTPTransport {
    private static let claimsPath = "/agent/v1/enrollment/claims"
    private static let challengesPath = "/agent/v1/enrollment/challenges"
    private static let completionPath = "/agent/v1/enrollment/complete"
    private static let bodyLimit = Int(DeviceAuthenticationV2Limits.enrollmentIngressBytes)

    /// An origin that the caller has already checked.
    let base: URL
    var patienceSeconds: TimeInterval = 30
    var diagnostic: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    // Never send a URL, response body, proxy configuration or error description to the journal.
    static func hint(for error: any Error) -> String {
        switch (error as? URLError)?.code {
        case .cannotFindHost, .dnsLookupFailed:
            "DNS lookup failed. Check the server name and the resolver used by the agent service."
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
            .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired:
            "TLS verification failed. Check the clock, certificate chain and system trust store."
        case .timedOut, .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost:
            "The connection failed. Check network reachability and the HTTPS proxy settings of brewmdm-agent.service."
        default:
            "The secure request failed. Check DNS, the HTTPS proxy, system clock and TLS trust."
        }
    }

    package init(base: URL) { self.base = base }

    package func createClaim(body: Data) async throws -> EnrollmentHTTPResponse {
        try await post(body, to: Self.claimsPath)
    }

    package func provePreapproval(body: Data, claimID: String, claimSecret: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        try await post(body, to: Self.completionPath, headers: Self.authority(claimID, claimSecret))
    }

    package func claimChallenge(body: Data, claimID: String, claimSecret: DeviceClaimSecret) async throws -> EnrollmentHTTPResponse {
        try await post(body, to: Self.challengesPath, headers: Self.authority(claimID, claimSecret))
    }

    package func completeEnrollment(
        body: Data, claimID: String, claimSecret: DeviceClaimSecret, idempotencyKey: String
    ) async throws -> EnrollmentHTTPResponse {
        var headers = Self.authority(claimID, claimSecret)
        headers["Idempotency-Key"] = idempotencyKey
        return try await post(body, to: Self.completionPath, headers: headers)
    }

    private static func authority(_ claimID: String, _ secret: DeviceClaimSecret) -> [String: String] {
        let bytes = secret.withUnsafeBytes { Data($0) }
        return [
            "BrewMDM-Claim-Id": claimID,
            "Authorization": "BrewMDM-Claim \(DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes))",
        ]
    }

    private func post(
        _ body: Data, to path: String, headers: [String: String] = [:], limit: Int = Self.bodyLimit
    ) async throws -> EnrollmentHTTPResponse {
        guard body.count <= limit else { throw EnrollmentHTTPTransportError.requestTooLarge }
        guard let url = URL(string: base.absoluteString + path) else { throw EnrollmentHTTPTransportError.invalidOrigin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patienceSeconds)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await exchange(request, responseLimit: Self.bodyLimit)
    }

    private func exchange(_ request: URLRequest, responseLimit: Int) async throws -> EnrollmentHTTPResponse {
        // Each session sends one request. A live TLS connection can crash FoundationNetworking
        // during teardown on Ubuntu 26.04. Ask HTTP/1.1 peers to close it after the response.
        var request = request
        request.setValue("close", forHTTPHeaderField: "Connection")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        let exchange = HTTPExchange(bodyLimit: responseLimit)
        let session = URLSession(configuration: configuration, delegate: exchange, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        exchange.diagnostic = diagnostic
        let answer: EnrollmentHTTPResponse = try await withCheckedThrowingContinuation { continuation in
            exchange.continuation = continuation
            task.resume()
        }
        if answer.statusCode == 407 {
            diagnostic("The proxy requires authentication. Check the HTTPS proxy settings of brewmdm-agent.service.")
        } else if [401, 403].contains(answer.statusCode), request.url?.path.hasPrefix("/agent/v1/authentication/") == true {
            diagnostic("Device authentication was refused. Check the clock and ask an administrator to confirm the device is still active.")
        }
        return answer
    }
}

extension EnrolmentHTTPClient: LinuxBootstrapTransport {
    package func policyBootstrap(_ credential: DeviceSessionCredential) async throws -> Data {
        guard let url = URL(string: base.absoluteString + "/agent/v1/policy/trust-bootstrap") else { throw AgentHTTPTransportError.invalidOrigin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patienceSeconds)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = Self.authority(credential)
        let answer = try await exchange(request, responseLimit: EffectivePolicyV2Generated.outerIngressBytes)
        guard answer.statusCode == 200 else { throw AgentHTTPTransportError.invalidRequest }
        return answer.body
    }
}

extension EnrolmentHTTPClient: FormulaTransport {
    private static let sessionLimit = DeviceAuthenticationV2Limits.authenticationIngressBytes

    package func formula(_ route: FormulaRoute, body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        let limit = Int(OperationTransportLimitsV1.messageIngressBytes)
        let path: String
        switch route {
        case .poll:
            guard body.isEmpty, let url = URL(string: base.absoluteString + "/agent/v1/operations/poll") else { throw AgentHTTPTransportError.invalidRequest }
            let wait = TimeInterval(OperationTransportLimitsV1.longPollWaitSeconds)
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: wait + patienceSeconds)
            request.httpMethod = "POST"
            request.allHTTPHeaderFields = Self.authority(credential)
            let answer = try await exchange(request, responseLimit: Int(OperationTransportLimitsV1.offerIngressBytes))
            return DeviceHTTPResponse(statusCode: answer.statusCode, retryAfter: answer.retryAfter, body: answer.body)
        case .containment:
            return try await report(
                body, to: "/agent/v1/policy/homebrew/containment-reports", headers: Self.authority(credential),
                limit: Int(HomebrewContainmentReportV1Limits.ingressBytes))
        case .acknowledge(let id): path = "\(id)/acknowledgements"
        case .start(let id): path = "\(id)/starts"
        case .result(let id): path = "\(id)/results"
        case .failure(let id): path = "\(id)/failures"
        }
        return try await report(body, to: "/agent/v1/operations/" + path, headers: Self.authority(credential), limit: limit)
    }

    package func effectivePolicy(credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        guard let url = URL(string: base.absoluteString + "/agent/v1/policy/effective") else { throw AgentHTTPTransportError.invalidOrigin }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patienceSeconds)
        request.httpMethod = "GET"
        request.allHTTPHeaderFields = Self.authority(credential)
        let answer = try await exchange(request, responseLimit: EffectivePolicyV2Generated.outerIngressBytes)
        return DeviceHTTPResponse(statusCode: answer.statusCode, retryAfter: answer.retryAfter, body: answer.body)
    }

    package func challenge(body: Data) async throws -> DeviceHTTPResponse {
        try await report(body, to: "/agent/v1/authentication/challenges", limit: Self.sessionLimit)
    }

    package func session(body: Data, idempotencyKey: String) async throws -> DeviceHTTPResponse {
        try await report(
            body, to: "/agent/v1/authentication/session", headers: ["Idempotency-Key": idempotencyKey], limit: Self.sessionLimit)
    }

    package func inventory(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        try await report(
            body, to: "/agent/v1/inventory/homebrew/snapshots", headers: Self.authority(credential),
            limit: HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes)
    }

    package func deviceFacts(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        try await report(
            body, to: "/agent/v1/device-facts", headers: Self.authority(credential), limit: Int(DeviceFactsLimitsV5.outerIngressBytes))
    }

    private static func authority(_ credential: DeviceSessionCredential) -> [String: String] {
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(credential.withUnsafeBytes { Data($0) })
        return ["Authorization": "Bearer \(token)"]
    }

    /// The shared reporting client repeats a request without an answer only after `transportFailed`.
    private func report(
        _ body: Data, to path: String, headers: [String: String] = [:], limit: Int
    ) async throws -> DeviceHTTPResponse {
        do {
            let answer = try await post(body, to: path, headers: headers, limit: limit)
            return DeviceHTTPResponse(statusCode: answer.statusCode, retryAfter: answer.retryAfter, body: answer.body)
        } catch let error as EnrollmentHTTPTransportError {
            throw Self.mapTransportError(error)
        }
    }

    private static func mapTransportError(_ error: EnrollmentHTTPTransportError) -> AgentHTTPTransportError {
        switch error {
        case .invalidOrigin: .invalidOrigin
        case .invalidRequest: .invalidRequest
        case .requestTooLarge: .requestTooLarge
        case .responseTooLarge: .responseTooLarge
        case .invalidResponse: .invalidResponse
        case .transportFailedPostDispatch, .cancelledPreDispatch, .cancelledPostDispatch:
            .transportFailed
        }
    }
}

extension EnrolmentHTTPClient: UbuntuSecurityUpdateHTTPTransport {
    package func send(
        _ request: UbuntuSecurityUpdateHTTPRequest,
        credential: DeviceSessionCredential
    ) async throws -> DeviceHTTPResponse {
        if let body = request.body, body.count > request.requestBodyLimit {
            throw AgentHTTPTransportError.requestTooLarge
        }
        guard let url = URL(string: base.absoluteString + request.path) else {
            throw AgentHTTPTransportError.invalidOrigin
        }
        var urlRequest = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: patienceSeconds)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        if let contentType = request.contentType {
            urlRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        urlRequest.setValue(
            UbuntuSecurityUpdateClient.authorizationHeaderValue(for: credential),
            forHTTPHeaderField: "Authorization"
        )
        do {
            let answer = try await exchange(urlRequest, responseLimit: request.responseBodyLimit)
            return DeviceHTTPResponse(statusCode: answer.statusCode, retryAfter: answer.retryAfter, body: answer.body)
        } catch let error as EnrollmentHTTPTransportError {
            throw Self.mapTransportError(error)
        }
    }
}

/// Collects one bounded answer.
///
/// `@unchecked` because the session calls it on one serial queue, and only after the task has started.
private final class HTTPExchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var continuation: CheckedContinuation<EnrollmentHTTPResponse, any Error>?
    var diagnostic: (@Sendable (String) -> Void)?
    private let bodyLimit: Int
    private var body = Data()
    private var isTooLarge = false

    init(bodyLimit: Int) {
        self.bodyLimit = bodyLimit
        super.init()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @Sendable @escaping (URLRequest?) -> Void
    ) {
        // The answer is then the redirect itself, which the enrolment does not accept.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isTooLarge else { return }
        guard body.count + data.count <= bodyLimit else {
            isTooLarge = true
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let continuation = continuation
        self.continuation = nil
        if isTooLarge {
            continuation?.resume(throwing: EnrollmentHTTPTransportError.responseTooLarge)
        } else if let error {
            diagnostic?(EnrolmentHTTPClient.hint(for: error))
            continuation?.resume(throwing: EnrollmentHTTPTransportError.transportFailedPostDispatch)
        } else if let response = task.response as? HTTPURLResponse {
            continuation?.resume(
                returning: EnrollmentHTTPResponse(
                    statusCode: response.statusCode, retryAfter: response.value(forHTTPHeaderField: "Retry-After"), body: body))
        } else {
            continuation?.resume(throwing: EnrollmentHTTPTransportError.invalidResponse)
        }
    }
}
#endif
