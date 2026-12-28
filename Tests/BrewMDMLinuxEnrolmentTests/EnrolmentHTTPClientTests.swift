#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMEnrollmentCore
@testable import BrewMDMLinuxEnrolmentHTTP
import BrewMDMProtocol
import Foundation
import Glibc
import Synchronization
import Testing

/// A server on the loopback address that gives each connection the same bytes and keeps each request.
private final class LoopbackServer: Sendable {
    let base: URL
    private let listener: Int32
    private let received = Mutex([String]())

    init(answer: Data) throws {
        let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        try #require(descriptor >= 0)
        listener = descriptor
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, size) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        try #require(isListening)
        base = try #require(URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"))
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                serve(connection, answer)
                close(connection)
            }
        }
    }

    var requests: [String] { received.withLock { $0 } }

    /// Ends the thread, which waits for a connection.
    func stop() { shutdown(listener, Int32(SHUT_RDWR)) }

    /// GET ends at the empty line. The POST fixtures end with a full stop.
    private func serve(_ connection: Int32, _ answer: Data) {
        var request = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while request.last != UInt8(ascii: ".") {
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { return }
            request += buffer[..<count]
            if request.starts(with: "GET ".utf8) || request.starts(with: "POST /agent/v1/operations/poll ".utf8), request.suffix(4).elementsEqual("\r\n\r\n".utf8) { break }
        }
        received.withLock { $0.append(String(bytes: request, encoding: .utf8) ?? "") }
        var remaining = [UInt8](answer)
        while !remaining.isEmpty {
            let count = send(connection, remaining, remaining.count, Int32(MSG_NOSIGNAL))
            guard count > 0 else { return }
            remaining.removeFirst(count)
        }
    }
}

@Suite("The daemon's requests")
struct EnrolmentHTTPClientTests {
    private static let limit = Int(DeviceAuthenticationV2Limits.enrollmentIngressBytes)
    private let request = Data("a request.".utf8)

    private func answer(_ status: String, headers: [String] = [], body: String = "") -> Data {
        let lines = ["HTTP/1.1 \(status)", "Content-Length: \(body.utf8.count)", "Connection: close"] + headers
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    @Test("Report failures give an actionable journal hint without the network error text or server reply")
    func supportHints() async throws {
        for (code, keyword) in [(URLError.cannotFindHost, "DNS"), (.serverCertificateUntrusted, "TLS"), (.timedOut, "proxy")] {
            let error = URLError(code, userInfo: [NSLocalizedDescriptionKey: "private detail"])
            let hint = EnrolmentHTTPClient.hint(for: error)
            #expect(hint.contains(keyword))
            #expect(!hint.contains("private detail"))
        }
        let disconnected = try LoopbackServer(answer: Data())
        defer { disconnected.stop() }
        let journal = Mutex([String]())
        var transport = EnrolmentHTTPClient(base: disconnected.base)
        transport.diagnostic = { message in journal.withLock { $0.append(message) } }
        await #expect(throws: (any Error).self) { try await transport.challenge(body: request) }
        let logged = journal.withLock { $0 }
        #expect(logged.count == 1)
        #expect(logged == [EnrolmentHTTPClient.hint(for: URLError(.networkConnectionLost))] || logged == [EnrolmentHTTPClient.hint(for: URLError(.unknown))])
        for (status, keyword) in [("401 Unauthorized", "authentication"), ("407 Proxy Authentication Required", "proxy")] {
            let server = try LoopbackServer(answer: answer(status, body: "private detail"))
            defer { server.stop() }
            let messages = Mutex([String]())
            var client = EnrolmentHTTPClient(base: server.base)
            client.diagnostic = { message in messages.withLock { $0.append(message) } }
            let reply = try await client.challenge(body: request)
            #expect(reply.statusCode == Int(status.prefix(3)))
            let hints = messages.withLock { $0 }
            #expect(hints.count == 1 && hints[0].contains(keyword))
            #expect(!hints.joined().contains("private detail"))
        }
    }

    @Test("One-shot sessions request closure on both enrolment and policy exchanges")
    func oneShotConnections() async throws {
        let server = try LoopbackServer(answer: answer("200 OK"))
        defer { server.stop() }
        let client = EnrolmentHTTPClient(base: server.base)
        let credential = try DeviceSessionCredential(bytes: Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes))
        #expect(try await client.createClaim(body: request).statusCode == 200)
        #expect(try await client.effectivePolicy(credential: credential).statusCode == 200)
        #expect(server.requests.count == 2)
        for sent in server.requests {
            #expect(sent.lowercased().contains("\r\nconnection: close\r\n"))
        }
    }

    @Test("An answer of the greatest length is read, and one byte more ends the exchange")
    func limitsTheAnswer() async throws {
        let whole = try LoopbackServer(answer: answer("200 OK", body: String(repeating: "x", count: Self.limit)))
        defer { whole.stop() }
        let response = try await EnrolmentHTTPClient(base: whole.base).createClaim(body: request)
        #expect(response.statusCode == 200)
        #expect(response.body.count == Self.limit)

        let long = try LoopbackServer(answer: answer("200 OK", body: String(repeating: "x", count: Self.limit + 1)))
        defer { long.stop() }
        await #expect {
            _ = try await EnrolmentHTTPClient(base: long.base).createClaim(body: request)
        } throws: { error in
            guard case EnrollmentHTTPTransportError.responseTooLarge = error else { return false }
            return true
        }
    }

    @Test("A redirect is the answer and is not followed")
    func keepsRedirects() async throws {
        let server = try LoopbackServer(answer: answer("307 Temporary Redirect", headers: ["Location: /elsewhere"]))
        defer { server.stop() }
        let response = try await EnrolmentHTTPClient(base: server.base).createClaim(body: request)
        #expect(response.statusCode == 307)
        #expect(server.requests.count == 1)
    }

    @Test("A formula poll carries only the session and no request body")
    func formulaPoll() async throws {
        let server = try LoopbackServer(answer: answer("204 No Content"))
        defer { server.stop() }
        let bytes = Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)
        let response = try await EnrolmentHTTPClient(base: server.base).formula(.poll, body: Data(), credential: DeviceSessionCredential(bytes: bytes))
        #expect(response.statusCode == 204)
        let sent = try #require(server.requests.first).lowercased()
        #expect(sent.hasPrefix("post /agent/v1/operations/poll http/1.1\r\n"))
        #expect(sent.hasSuffix("\r\n\r\n") && sent.contains("authorization: bearer "))
        #expect(!sent.contains("content-type:") && !sent.contains("idempotency-key:"))
    }

    @Test("An inventory carries its session, and none of the headers that the server refuses")
    func sendsAnInventory() async throws {
        let server = try LoopbackServer(answer: answer("503 Service Unavailable", headers: ["Retry-After: 7"]))
        defer { server.stop() }
        let bytes = Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)
        let response = try await EnrolmentHTTPClient(base: server.base)
            .inventory(body: request, credential: DeviceSessionCredential(bytes: bytes))
        #expect(response == DeviceHTTPResponse(statusCode: 503, retryAfter: "7", body: Data()))
        let sent = try #require(server.requests.first).lowercased()
        #expect(sent.hasPrefix("post /agent/v1/inventory/homebrew/snapshots http/1.1\r\n"))
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes).lowercased()
        #expect(sent.contains("\r\nauthorization: bearer \(token)\r\n"))
        #expect(sent.contains("\r\ncontent-type: application/json\r\n"))
        #expect(!sent.contains("idempotency-key") && !sent.contains("content-encoding"))
    }

    @Test("The policy read has a device session, no body or write headers, and refuses redirects")
    func requestsPolicy() async throws {
        let server = try LoopbackServer(answer: answer("307 Temporary Redirect", headers: ["Location: /elsewhere"]))
        defer { server.stop() }
        let bytes = Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)
        let response = try await EnrolmentHTTPClient(base: server.base).effectivePolicy(credential: DeviceSessionCredential(bytes: bytes))
        #expect(response.statusCode == 307)
        #expect(server.requests.count == 1)
        let sent = try #require(server.requests.first).lowercased()
        #expect(sent.hasPrefix("get /agent/v1/policy/effective http/1.1\r\n"))
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes).lowercased()
        #expect(sent.contains("\r\nauthorization: bearer \(token)\r\n"))
        #expect(!sent.contains("idempotency-key") && !sent.contains("content-encoding") && !sent.contains("content-type"))
        #expect(sent.hasSuffix("\r\n\r\n"))
    }

    @Test("A report without an answer may be repeated")
    func namesALostAnswer() async throws {
        let server = try LoopbackServer(answer: Data())
        defer { server.stop() }
        await #expect(throws: AgentHTTPTransportError.transportFailed) {
            _ = try await EnrolmentHTTPClient(base: server.base).session(body: request, idempotencyKey: "0123456789abcdef")
        }
        #expect(server.requests.first?.lowercased().contains("\r\nidempotency-key: 0123456789abcdef\r\n") == true)
    }

    @Test("Ubuntu security update transport sends status, work and results with bearer auth and bounds")
    func ubuntuSecurityUpdateRoutes() async throws {
        let server = try LoopbackServer(answer: answer("200 OK", body: "{\"status\":\"committed\"}"))
        defer { server.stop() }
        let client = EnrolmentHTTPClient(base: server.base)
        let bytes = Data(repeating: 9, count: DeviceAuthenticationV2Limits.credentialBytes)
        let credential = try DeviceSessionCredential(bytes: bytes)
        let token = DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(bytes).lowercased()

        let statusReply = try await client.send(
            UbuntuSecurityUpdateHTTPRequest(endpoint: .status, body: request), credential: credential)
        #expect(statusReply.statusCode == 200)
        let workReply = try await client.send(
            UbuntuSecurityUpdateHTTPRequest(endpoint: .work), credential: credential)
        #expect(workReply.statusCode == 200)
        let resultReply = try await client.send(
            UbuntuSecurityUpdateHTTPRequest(endpoint: .results, body: request), credential: credential)
        #expect(resultReply.statusCode == 200)

        try #require(server.requests.count == 3)
        #expect(server.requests[0].lowercased().hasPrefix("put /agent/v1/ubuntu-security-updates/status http/1.1\r\n"))
        #expect(server.requests[1].lowercased().hasPrefix("get /agent/v1/ubuntu-security-updates/work http/1.1\r\n"))
        #expect(server.requests[2].lowercased().hasPrefix("post /agent/v1/ubuntu-security-updates/results http/1.1\r\n"))
        for sent in server.requests {
            #expect(sent.lowercased().contains("\r\nauthorization: bearer \(token)\r\n"))
        }

        let oversized = Data(repeating: 0x20, count: Int(UbuntuSecurityUpdateLimitsV1.statusBytes) + 1)
        await #expect(throws: AgentHTTPTransportError.requestTooLarge) {
            _ = try await client.send(
                UbuntuSecurityUpdateHTTPRequest(endpoint: .status, body: oversized), credential: credential)
        }
    }
}
#endif
