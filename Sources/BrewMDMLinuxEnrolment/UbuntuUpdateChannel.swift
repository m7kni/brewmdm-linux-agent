#if os(Linux)
import BrewMDMLinuxUbuntuUpdater
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc
import Synchronization

/// Abstraction over the Unix socket channel to `brewmdm-ubuntu-updater.service`.
protocol UbuntuUpdateChannelProtocol: Sendable {
    func status() throws -> UbuntuUpdaterSnapshot
    func execute(_ envelope: Data) throws -> UbuntuUpdateExecuteReply
    func acknowledge(runId: String) throws
}

/// Sequenced-packet IPC client connecting `brewmdm-agent.service` to `/run/brewmdm-ubuntu-updater/control.sock`.
///
/// Because `brewmdm-ubuntu-updater.socket` uses `Accept=no` systemd socket activation, `SO_PEERCRED`
/// on the client socket identifies PID 1 rather than the activated service process. This client
/// therefore enables `SO_PASSCRED` and `SO_PASSPIDFD` before `connect()` and authenticates the
/// actual serving process on its ready handshake and every response packet.
struct UbuntuUpdateChannel: UbuntuUpdateChannelProtocol {
    static let updaterServiceCgroup = "0::/system.slice/brewmdm-ubuntu-updater.service\n"

    enum ChannelError: Error, Equatable {
        case unavailable
        case peerRejected
        case invalidReply
        case remoteError(String)
    }

    var socketPath: String
    var trustsSender: @Sendable (UbuntuSenderFacts) -> Bool
    var statusTimeoutMilliseconds: Int32
    var executeTimeoutMilliseconds: Int32

    init(
        socketPath: String = UbuntuUpdateFraming.socketPath,
        trustsSender: @escaping @Sendable (UbuntuSenderFacts) -> Bool = Self.isUpdater,
        statusTimeoutMilliseconds: Int32 = 30_000,
        executeTimeoutMilliseconds: Int32 = Int32((UbuntuSecurityUpdateLimitsV1.executionTimeoutSeconds + 60) * 1000)
    ) {
        self.socketPath = socketPath
        self.trustsSender = trustsSender
        self.statusTimeoutMilliseconds = statusTimeoutMilliseconds
        self.executeTimeoutMilliseconds = executeTimeoutMilliseconds
    }

    static func isUpdater(_ facts: UbuntuSenderFacts) -> Bool {
        facts.user == 0 && facts.controlGroup == updaterServiceCgroup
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
        let descriptor = brewmdm_connect_with_sender_credentials(socketPath)
        guard descriptor >= 0 else { throw ChannelError.unavailable }
        defer { close(descriptor) }

        let expectedProcess = Mutex<Int32?>(nil)
        let verifySender: (UbuntuSenderFacts) -> Bool = { facts in
            guard trustsSender(facts) else { return false }
            return expectedProcess.withLock { bound in
                if let bound { return facts.process == bound }
                bound = facts.process
                return true
            }
        }

        let encoded: Data
        do {
            encoded = try UbuntuUpdaterFiles.canonicalEncode(request)
        } catch {
            throw ChannelError.invalidReply
        }
        do {
            try UbuntuUpdateFraming.receiveReady(
                on: descriptor,
                timeoutMilliseconds: statusTimeoutMilliseconds,
                verify: .sender(verifySender)
            )
            try UbuntuUpdateFraming.sendMessage(
                encoded,
                on: descriptor,
                limit: UbuntuUpdateFraming.maxRequestBytes,
                timeoutMilliseconds: statusTimeoutMilliseconds,
                verify: .sender(verifySender)
            )
            let raw = try UbuntuUpdateFraming.receiveMessage(
                on: descriptor,
                limit: UbuntuUpdateFraming.maxResponseBytes,
                timeoutMilliseconds: timeoutMilliseconds,
                verify: .sender(verifySender)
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
