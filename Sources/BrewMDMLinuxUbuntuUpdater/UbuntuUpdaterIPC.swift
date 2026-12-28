#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// Kernel-verified identity of the process that sent a packet on a connected Unix socket.
///
/// With systemd `Accept=no` socket activation, `SO_PEERCRED` on the client socket identifies
/// PID 1 (the listener creator), not the activated service process. Reading `SCM_CREDENTIALS`
/// and `SCM_PIDFD` from each received packet authenticates the actual serving process.
package struct UbuntuSenderFacts: Equatable, Sendable {
    package var user: uid_t
    package var process: Int32
    package var controlGroup: String

    /// Nil when credentials are missing, `/proc/<pid>/cgroup` is unreadable, or the sender exited
    /// while its records were read. Always closes `pidfd`.
    package init?(user: uid_t, process: Int32, pidfd: Int32) {
        defer { if pidfd >= 0 { close(pidfd) } }
        guard process > 0, pidfd >= 0,
            let controlGroup = SignerFiles.text("/proc/\(process)/cgroup"),
            brewmdm_has_exited(pidfd) == 0
        else { return nil }
        self.user = user
        self.process = process
        self.controlGroup = controlGroup
    }

    package init(user: uid_t, process: Int32, controlGroup: String) {
        self.user = user
        self.process = process
        self.controlGroup = controlGroup
    }
}

/// Status and undelivered results reported by the root updater to the unprivileged daemon.
package struct UbuntuUpdaterSnapshot: Codable, Equatable, Sendable {
    package var runnerVersion: String
    package var switchState: String
    package var trustState: String
    package var keyEpoch: UInt64?
    package var keyFingerprint: String?
    package var lastRefusal: String?
    package var rebootRequired: Bool?
    package var undeliveredResults: [UbuntuSecurityUpdateResultV1]

    package init(
        runnerVersion: String,
        switchState: String,
        trustState: String,
        keyEpoch: UInt64? = nil,
        keyFingerprint: String? = nil,
        lastRefusal: String? = nil,
        rebootRequired: Bool?,
        undeliveredResults: [UbuntuSecurityUpdateResultV1] = []
    ) {
        self.runnerVersion = runnerVersion
        self.switchState = switchState
        self.trustState = trustState
        self.keyEpoch = keyEpoch
        self.keyFingerprint = keyFingerprint
        self.lastRefusal = lastRefusal
        self.rebootRequired = rebootRequired
        self.undeliveredResults = undeliveredResults
    }
}

/// Reply to an execute request over the root updater control socket.
package enum UbuntuUpdateExecuteReply: Codable, Equatable, Sendable {
    case result(UbuntuSecurityUpdateResultV1)
    case refusedWithoutResult(reason: String)
}

/// Requests sent by `brewmdm-agent.service` to `brewmdm-ubuntu-updater.service`.
package enum UbuntuUpdateIPCRequest: Codable, Equatable, Sendable {
    case status
    case execute(Data)
    case ack(String)
}

/// Responses sent by `brewmdm-ubuntu-updater.service` to `brewmdm-agent.service`.
package enum UbuntuUpdateIPCResponse: Codable, Equatable, Sendable {
    case status(UbuntuUpdaterSnapshot)
    case executed(UbuntuUpdateExecuteReply)
    case acked
    case error(String)
}

/// Chunked message framing over `SOCK_SEQPACKET` with flow-control acknowledgements so large
/// envelopes and results never overflow non-blocking kernel socket buffers.
package enum UbuntuUpdateFraming {
    package static let socketPath = "/run/brewmdm-ubuntu-updater/control.sock"
    package static let chunkBytes = 32 * 1024
    package static let maxRequestBytes = Int(UbuntuSecurityUpdateLimitsV1.envelopeBytes) * 2 + 16 * 1024
    package static let maxResponseBytes = Int(UbuntuSecurityUpdateLimitsV1.resultBytes) * 4 + 64 * 1024

    private static let version: UInt8 = 1
    private static let readyPacket = Data([version, 0x52])
    private static let ackPacket = Data([version, 0xAC])
    private static let headerBytes = 8

    package enum FramingError: Error, Equatable {
        case peerRejected
        case messageTooLarge
        case ioFailed
        case invalidFrame
    }

    /// How each packet exchange authenticates the other end of the socket.
    package enum PeerVerification {
        case none
        case peer(() -> Bool)
        case sender((UbuntuSenderFacts) -> Bool)
    }

    package static func sendReady(on descriptor: Int32, verify: PeerVerification = .none) throws {
        try sendPacket(readyPacket, on: descriptor, verify: verify)
    }

    package static func receiveReady(
        on descriptor: Int32,
        timeoutMilliseconds: Int32 = 30_000,
        verify: PeerVerification = .none
    ) throws {
        let packet = try receivePacket(
            on: descriptor, maxBytes: readyPacket.count, timeoutMilliseconds: timeoutMilliseconds, verify: verify)
        guard packet == readyPacket else { throw FramingError.invalidFrame }
    }

    package static func sendMessage(
        _ payload: Data,
        on descriptor: Int32,
        limit: Int,
        timeoutMilliseconds: Int32 = 10_000,
        verify: PeerVerification = .none
    ) throws {
        guard payload.count <= limit else { throw FramingError.messageTooLarge }
        var header = Data(capacity: headerBytes)
        header.append(version)
        header.append(0x01)
        header.append(0)
        header.append(0)
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        try sendPacket(header, on: descriptor, verify: verify)
        try expectAck(on: descriptor, timeoutMilliseconds: timeoutMilliseconds, verify: verify)

        var offset = 0
        while offset < payload.count {
            let end = min(offset + chunkBytes, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            try sendPacket(chunk, on: descriptor, verify: verify)
            try expectAck(on: descriptor, timeoutMilliseconds: timeoutMilliseconds, verify: verify)
            offset = end
        }
    }

    package static func receiveMessage(
        on descriptor: Int32,
        limit: Int,
        timeoutMilliseconds: Int32 = 30_000,
        verify: PeerVerification = .none
    ) throws -> Data {
        let header = try receivePacket(
            on: descriptor, maxBytes: headerBytes, timeoutMilliseconds: timeoutMilliseconds, verify: verify)
        guard header.count == headerBytes, header[0] == version, header[1] == 0x01, header[2] == 0, header[3] == 0 else {
            throw FramingError.invalidFrame
        }
        let declared =
            (UInt32(header[4]) << 24)
            | (UInt32(header[5]) << 16)
            | (UInt32(header[6]) << 8)
            | UInt32(header[7])
        let total = Int(declared)
        guard total <= limit else { throw FramingError.messageTooLarge }
        try sendPacket(ackPacket, on: descriptor, verify: verify)

        var output = Data()
        output.reserveCapacity(total)
        while output.count < total {
            let remaining = total - output.count
            let chunk = try receivePacket(
                on: descriptor, maxBytes: min(chunkBytes, remaining),
                timeoutMilliseconds: timeoutMilliseconds, verify: verify)
            guard !chunk.isEmpty, chunk.count <= remaining else { throw FramingError.invalidFrame }
            output.append(chunk)
            try sendPacket(ackPacket, on: descriptor, verify: verify)
        }
        return output
    }

    private static func sendPacket(_ bytes: Data, on descriptor: Int32, verify: PeerVerification) throws {
        if case .peer(let check) = verify, !check() {
            throw FramingError.peerRejected
        }
        let status = bytes.withUnsafeBytes { raw in
            brewmdm_send(descriptor, raw.baseAddress, bytes.count)
        }
        guard status == 0 else { throw FramingError.ioFailed }
    }

    private static func receivePacket(
        on descriptor: Int32, maxBytes: Int, timeoutMilliseconds: Int32, verify: PeerVerification
    ) throws -> Data {
        switch verify {
        case .sender(let checkSender):
            var buffer = [UInt8](repeating: 0, count: maxBytes)
            var user: UInt32 = 0
            var process: Int32 = 0
            var pidfd: Int32 = -1
            let received = brewmdm_receive_with_sender(
                descriptor, &buffer, buffer.count, timeoutMilliseconds, &user, &process, &pidfd)
            guard received > 0 else {
                if pidfd >= 0 { close(pidfd) }
                throw FramingError.ioFailed
            }
            guard let facts = UbuntuSenderFacts(user: user, process: process, pidfd: pidfd), checkSender(facts) else {
                throw FramingError.peerRejected
            }
            guard received <= maxBytes else { throw FramingError.ioFailed }
            return Data(buffer.prefix(received))

        case .peer(let checkPeer):
            guard checkPeer() else { throw FramingError.peerRejected }
            var buffer = [UInt8](repeating: 0, count: maxBytes)
            let received = brewmdm_receive(descriptor, &buffer, buffer.count, timeoutMilliseconds)
            guard received > 0, received <= maxBytes else { throw FramingError.ioFailed }
            guard checkPeer() else { throw FramingError.peerRejected }
            return Data(buffer.prefix(received))

        case .none:
            var buffer = [UInt8](repeating: 0, count: maxBytes)
            let received = brewmdm_receive(descriptor, &buffer, buffer.count, timeoutMilliseconds)
            guard received > 0, received <= maxBytes else { throw FramingError.ioFailed }
            return Data(buffer.prefix(received))
        }
    }

    private static func expectAck(on descriptor: Int32, timeoutMilliseconds: Int32, verify: PeerVerification) throws {
        let ack = try receivePacket(
            on: descriptor, maxBytes: ackPacket.count, timeoutMilliseconds: timeoutMilliseconds, verify: verify)
        guard ack == ackPacket else { throw FramingError.invalidFrame }
    }
}
#endif
