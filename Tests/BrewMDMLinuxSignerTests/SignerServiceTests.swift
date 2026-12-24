#if os(Linux)
@testable import BrewMDMLinuxSigner
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc
import Testing

private struct Peers: SignerPeerChecking {
    let answers: Answers
    init(_ answers: [Bool]) { self.answers = Answers(answers) }
    func admits(_: Int32) -> Bool { answers.next() }

    final class Answers {
        private var remaining: [Bool]
        init(_ answers: [Bool]) { remaining = answers }
        func next() -> Bool { remaining.isEmpty ? false : remaining.removeFirst() }
    }
}

@Suite("The signer's answers over its socket")
struct SignerServiceTests {
    private let key = P256.Signing.PrivateKey()

    @Test("A broken listener ends the signer instead of spinning")
    func brokenListener() {
        let signer = SignerService(key: key, peers: Peers([]))
        #expect(throws: SignerFailure.self) { try signer.serveNext(on: -1) }
    }

    @Test("It returns the public key and signs every published purpose")
    func signsPublishedPurposes() throws {
        let vectors = try PurposeVectors.load()
        let point = key.publicKey.x963Representation
        let publicKeyAnswer = Data([1, 0]) + point
        #expect(try exchange(Data([1, 1])) == publicKeyAnswer)
        #expect(Set(vectors.valid.map(\.purpose)) == Set(LinuxSignerPurposeV1.allCases.map(\.rawValue)))
        for vector in vectors.valid {
            let bytes = try vector.bytes(for: point)
            let reply = try #require(try exchange(request(vector.purpose, bytes)))
            #expect(reply.prefix(2) == Data([1, 0]), "\(vector.purpose)")
            let signature = try P256.Signing.ECDSASignature(rawRepresentation: reply.dropFirst(2))
            #expect(key.publicKey.isValidSignature(signature, for: bytes), "\(vector.purpose)")
        }
    }

    @Test("It refuses every published refusal, and purposes that are not listed")
    func refusesOtherBytes() throws {
        let vectors = try PurposeVectors.load()
        try #require(!vectors.refused.isEmpty && !vectors.unlisted.isEmpty)
        // The one refusal that is only about the vector's own key cannot apply to this key.
        for vector in vectors.refused where vector.name != "invalid public key" {
            #expect(try exchange(request(vector.purpose, vector.signedBytes())) == SignerMessage.refused, "\(vector.name ?? "")")
        }
        let valid = try #require(vectors.valid.first)
        for purpose in vectors.unlisted where purpose.utf8.count < 256 {
            #expect(try exchange(request(purpose, valid.signedBytes())) == SignerMessage.refused, "\(purpose)")
        }
        // A record that names another key is the reason these two purposes carry a fingerprint.
        for vector in vectors.valid where vector.fingerprintFrame != nil {
            #expect(try exchange(request(vector.purpose, vector.signedBytes())) == SignerMessage.refused, "\(vector.purpose)")
        }
    }

    @Test(
        "It refuses messages it does not know",
        arguments: [[1], [2, 1], [1, 0], [1, 3], [1, 1, 0], [1, 2], [1, 2, 5, 97]] as [[UInt8]])
    func refusesMalformed(_ message: [UInt8]) throws {
        #expect(try exchange(Data(message)) == SignerMessage.refused)
    }

    @Test("It refuses a message over its limit")
    func refusesLongMessage() throws {
        #expect(try exchange(Data([1, 1]) + Data(count: SignerMessage.maximumBytes)) == SignerMessage.refused)
    }

    @Test("A caller that is not admitted gets no answer, not even the public key")
    func ignoresOtherCallers() throws {
        #expect(try exchange(Data([1, 1]), admitted: [false]) == nil)
    }

    @Test("An answer is dropped when the caller is no longer admitted")
    func dropsAnswer() throws {
        #expect(try exchange(Data([1, 1]), admitted: [true, false]) == nil)
    }

    @Test("A silent caller does not hold the signer")
    func stopsWaiting() throws {
        #expect(try exchange(nil) == nil)
    }

    private func request(_ purpose: String, _ bytes: Data) -> Data {
        Data([1, 2, UInt8(purpose.utf8.count)]) + Data(purpose.utf8) + bytes
    }

    /// Sends one message over a real socket. Nil means that the signer closed the connection without an answer.
    private func exchange(_ message: Data?, admitted: [Bool] = [true, true]) throws -> Data? {
        let path = NSTemporaryDirectory() + "/s-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        let listener = brewmdm_listen(path)
        try #require(listener >= 0)
        defer {
            close(listener)
            unlink(path)
        }
        let client = brewmdm_connect(path)
        try #require(client >= 0)
        defer { close(client) }
        if let message {
            let sent = [UInt8](message).withUnsafeBytes { brewmdm_send(client, $0.baseAddress, $0.count) }
            try #require(sent == 0)
        }

        try SignerService(key: key, peers: Peers(admitted), patienceMilliseconds: 50).serveNext(on: listener)

        var buffer = [UInt8](repeating: 0, count: 256)
        let count = brewmdm_receive(client, &buffer, buffer.count, 1000)
        return count > 0 ? Data(buffer.prefix(count)) : nil
    }
}

/// The purposes file of the protocol checkout that this build uses, so the test cannot drift from the pin.
private struct PurposeVectors: Decodable {
    struct Vector: Decodable {
        let name: String?
        let purpose: String
        let signedBytesHex: String

        var fingerprintFrame: Int? {
            ["device-enrollment-binding-v5": 7, "version-lock-application-receipt-v1": 5][purpose]
        }

        func signedBytes() throws -> Data {
            let digits = Array(signedBytesHex)
            return Data(
                try stride(from: 0, to: digits.count, by: 2).map { start -> UInt8 in
                    let byte = UInt8(String(digits[start..<min(start + 2, digits.count)]), radix: 16)
                    return try #require(byte)
                })
        }

        /// The vector with the fingerprint of `publicPoint` in the frame that names the signing key.
        func bytes(for publicPoint: Data) throws -> Data {
            var bytes = [UInt8](try signedBytes())
            guard let fingerprintFrame else { return Data(bytes) }
            var offset = 0
            for _ in 0..<fingerprintFrame { offset += 2 + Int(bytes[offset]) << 8 + Int(bytes[offset + 1]) }
            try #require(bytes[offset] == 0 && bytes[offset + 1] == 32)
            bytes.replaceSubrange(offset + 2..<offset + 34, with: Array(SHA256.hash(data: publicPoint)))
            return Data(bytes)
        }
    }

    let valid: [Vector]
    let refused: [Vector]
    let unlisted: [String]

    static func load() throws -> PurposeVectors {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent(".build/checkouts/brewmdm-protocol/vectors/valid/linux-signer-purposes-v1.json")
        return try JSONDecoder().decode(PurposeVectors.self, from: Data(contentsOf: file))
    }
}
#endif
