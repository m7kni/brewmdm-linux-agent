#if os(Linux)
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc

/// The two questions the signer answers. Each connection carries one message and one answer.
///
///     request   version, 1                                     the public key
///     request   version, 2, length of purpose, purpose, bytes  a signature over the bytes
///     answer    version, 0, 65-byte public point or 64-byte signature
///     answer    version, 1                                     refused, whatever the reason
package enum SignerMessage {
    package static let version: UInt8 = 1
    package static let publicKey: UInt8 = 1
    package static let sign: UInt8 = 2
    static let refused = Data([version, 1])
    /// The longest admissible record is a version-lock receipt, whose three text frames stay below this.
    package static let maximumBytes = 16 * 1024

    static func answer(_ payload: Data) -> Data { Data([version, 0]) + payload }
}

/// Answers the admitted daemon with the public key or a signature. It does nothing else.
struct SignerService {
    let key: P256.Signing.PrivateKey
    let peers: any SignerPeerChecking
    var patienceMilliseconds: Int32 = 5000

    func answer(to request: Data) -> Data {
        let request = [UInt8](request)
        guard request.count >= 2, request.count <= SignerMessage.maximumBytes, request[0] == SignerMessage.version else {
            return SignerMessage.refused
        }
        let point = key.publicKey.x963Representation
        switch request[1] {
        case SignerMessage.publicKey where request.count == 2:
            return SignerMessage.answer(point)
        case SignerMessage.sign where request.count > 2 && request.count >= 3 + Int(request[2]):
            let end = 3 + Int(request[2])
            let bytes = Data(request[end...])
            guard let purpose = String(bytes: request[3..<end], encoding: .utf8) else { return SignerMessage.refused }
            do {
                try LinuxSignerProtocolV1.requireAdmissible(
                    purpose: purpose,
                    signedBytes: bytes,
                    publicKey: DeviceAuthenticationProtocolV2.encodeCanonicalBase64URL(point)
                )
                return SignerMessage.answer(try key.signature(for: bytes).rawRepresentation)
            } catch {
                return SignerMessage.refused
            }
        default:
            return SignerMessage.refused
        }
    }

    /// Serves one connection. A peer that is not admitted gets no answer at all, not even the public key.
    func serveNext(on listener: Int32) throws {
        let connection = brewmdm_accept(listener)
        guard connection >= 0 else {
            if errno == EINTR || errno == ECONNABORTED { return }
            throw SignerFailure.accept
        }
        defer { close(connection) }
        guard peers.admits(connection) else { return }
        var buffer = [UInt8](repeating: 0, count: SignerMessage.maximumBytes)
        let count = brewmdm_receive(connection, &buffer, buffer.count, patienceMilliseconds)
        guard count > 0 else { return }
        // A message that did not fit reports its full length.
        let reply = count <= buffer.count ? answer(to: Data(buffer.prefix(count))) : SignerMessage.refused
        guard peers.admits(connection) else { return }
        _ = [UInt8](reply).withUnsafeBytes { brewmdm_send(connection, $0.baseAddress, $0.count) }
    }
}
#endif
