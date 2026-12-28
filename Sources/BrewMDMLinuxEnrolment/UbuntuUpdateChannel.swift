#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// Abstraction over the Unix socket channel to `brewmdm-ubuntu-updater.service`.
protocol UbuntuUpdateChannelProtocol: Sendable {
    func status() throws -> UbuntuUpdaterSnapshot
    func execute(_ envelope: Data) throws -> UbuntuUpdateExecuteReply
    func acknowledge(runId: String) throws
}

/// Sequenced-packet IPC client connecting `brewmdm-agent.service` to `/run/brewmdm-ubuntu-updater/control.sock`.
struct UbuntuUpdateChannel: UbuntuUpdateChannelProtocol {
    static let updaterServiceCgroup = "0::/system.slice/brewmdm-ubuntu-updater.service\n"

    enum ChannelError: Error, Equatable {
        case unavailable
        case peerRejected
        case invalidReply
        case remoteError(String)
    }

    var socketPath: String
    var trustsPeer: @Sendable (Int32) -> Bool
    var statusTimeoutMilliseconds: Int32
    var executeTimeoutMilliseconds: Int32

    init(
        socketPath: String = UbuntuUpdateFraming.socketPath,
        trustsPeer: @escaping @Sendable (Int32) -> Bool = Self.defaultTrustsPeer,
        statusTimeoutMilliseconds: Int32 = 30_000,
        executeTimeoutMilliseconds: Int32 = Int32((UbuntuSecurityUpdateLimitsV1.executionTimeoutSeconds + 60) * 1000)
    ) {
        self.socketPath = socketPath
        self.trustsPeer = trustsPeer
        self.statusTimeoutMilliseconds = statusTimeoutMilliseconds
        self.executeTimeoutMilliseconds = executeTimeoutMilliseconds
    }

    static func defaultTrustsPeer(_ descriptor: Int32) -> Bool {
        guard let facts = SignerPeerFacts(connection: descriptor) else { return false }
        return facts.user == 0 && facts.controlGroup == updaterServiceCgroup
    }

    static func isAvailable(at socketPath: String = UbuntuUpdateFraming.socketPath) -> Bool {
        var info = stat()
        return lstat(socketPath, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
    }

    func status() throws -> UbuntuUpdaterSnapshot {
        let response = try roundTrip(.status, timeoutMilliseconds: statusTimeoutMilliseconds)
        guard case .status(let snapshot) = response else { throw Self.unexpectedReply(response) }
        return snapshot
    }

    func execute(_ envelope: Data) throws -> UbuntuUpdateExecuteReply {
        let response = try roundTrip(.execute(envelope), timeoutMilliseconds: executeTimeoutMilliseconds)
        guard case .executed(let reply) = response else { throw Self.unexpectedReply(response) }
        return reply
    }

    func acknowledge(runId: String) throws {
        let response = try roundTrip(.ack(runId), timeoutMilliseconds: statusTimeoutMilliseconds)
        guard case .acked = response else { throw Self.unexpectedReply(response) }
    }

    private func roundTrip(_ request: UbuntuUpdateIPCRequest, timeoutMilliseconds: Int32) throws -> UbuntuUpdateIPCResponse {
        let descriptor = brewmdm_connect(socketPath)
        guard descriptor >= 0 else { throw ChannelError.unavailable }
        defer { close(descriptor) }
        let verifyPeer = { trustsPeer(descriptor) }
        guard verifyPeer() else { throw ChannelError.peerRejected }
        let encoded: Data
        do {
            encoded = try UbuntuUpdaterFiles.canonicalEncode(request)
        } catch {
            throw ChannelError.invalidReply
        }
        do {
            try UbuntuUpdateFraming.sendMessage(
                encoded,
                on: descriptor,
                limit: UbuntuUpdateFraming.maxRequestBytes,
                timeoutMilliseconds: statusTimeoutMilliseconds,
                verifyPeer: verifyPeer
            )
            let raw = try UbuntuUpdateFraming.receiveMessage(
                on: descriptor,
                limit: UbuntuUpdateFraming.maxResponseBytes,
                timeoutMilliseconds: timeoutMilliseconds,
                verifyPeer: verifyPeer
            )
            return try JSONDecoder().decode(UbuntuUpdateIPCResponse.self, from: raw)
        } catch UbuntuUpdateFraming.FramingError.peerRejected {
            throw ChannelError.peerRejected
        } catch {
            throw ChannelError.unavailable
        }
    }

    private static func unexpectedReply(_ response: UbuntuUpdateIPCResponse) -> ChannelError {
        if case .error(let reason) = response { return .remoteError(reason) }
        return .invalidReply
    }
}
#endif
