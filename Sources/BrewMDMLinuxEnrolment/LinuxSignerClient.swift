#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// The device key as the daemon reaches it: one connection to the root signer for each question.
///
/// The daemon checks the signer before it sends anything, even the request for the public key, and
/// again before it accepts the answer. What it learnt on one connection does not count for the next.
actor LinuxSignerClient: DeviceIdentitySigningKey {
    private static let controlGroup = "0::/system.slice/brewmdm-signer.service\n"
    private static let publicPointBytes = 65
    private static let signatureBytes = 64

    private let socketPath: String
    private let trusts: @Sendable (Int32) -> Bool
    private let patienceMilliseconds: Int32
    // The shared clients can report a local signing failure as a refusal. Remember only the
    // outcome of the last exchange in this run, never the request or its answer.
    private(set) var unavailable = false

    init(
        socketPath: String = LinuxSigner.socketPath,
        trusts: @escaping @Sendable (Int32) -> Bool = { connection in
            SignerPeerFacts(connection: connection).map { LinuxSignerClient.isSigner($0) } ?? false
        }, patienceMilliseconds: Int32 = 10_000
    ) {
        self.socketPath = socketPath
        self.trusts = trusts
        self.patienceMilliseconds = patienceMilliseconds
    }

    /// Root alone is not enough: a socket that the service manager opened also belongs to root.
    static func isSigner(_ facts: SignerPeerFacts) -> Bool {
        facts.user == 0 && facts.controlGroup == controlGroup
    }

    func publicKeyX963() async throws -> Data {
        guard let point = ask([SignerMessage.version, SignerMessage.publicKey]), point.count == Self.publicPointBytes else {
            unavailable = true
            throw DeviceIdentityError.publicKeyUnavailable
        }
        unavailable = false
        return point
    }

    func sign(_ message: Data, purpose: DeviceIdentitySigningPurpose) async throws -> Data {
        let name = [UInt8](purpose.rawValue.utf8)
        guard let length = UInt8(exactly: name.count) else { throw DeviceIdentityError.signingFailed }
        let request = [SignerMessage.version, SignerMessage.sign, length] + name + [UInt8](message)
        guard let signature = ask(request), signature.count == Self.signatureBytes else {
            unavailable = true
            throw DeviceIdentityError.signingFailed
        }
        unavailable = false
        return signature
    }

    private func ask(_ request: [UInt8]) -> Data? {
        guard request.count <= SignerMessage.maximumBytes else { return nil }
        let connection = brewmdm_connect(socketPath)
        guard connection >= 0 else { return nil }
        defer { close(connection) }
        guard trusts(connection) else { return nil }
        let sent = request.withUnsafeBytes { brewmdm_send(connection, $0.baseAddress, $0.count) }
        guard sent == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = brewmdm_receive(connection, &buffer, buffer.count, patienceMilliseconds)
        guard count > 2, count <= buffer.count, trusts(connection), buffer[0] == SignerMessage.version, buffer[1] == 0 else {
            return nil
        }
        return Data(buffer[2..<count])
    }
}
#endif
