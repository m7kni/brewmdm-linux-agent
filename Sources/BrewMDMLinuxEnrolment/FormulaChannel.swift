#if os(Linux)
import BrewMDMLinuxSigner
import BrewMDMProtocol
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// One message per sequenced packet. A large snapshot is pulled in pieces so that a slow
/// reader never needs an unbounded queue. The only data going to the worker is a typed job.
enum FormulaMessage: Codable {
    case ready, idle, snapshot, next, accepted, refused
    case resolve(FormulaJob)
    case resolved(FormulaJob.Candidate?)
    case execute(FormulaJob, FormulaJob.Candidate?, FormulaDeadline)
    case size(Int)
}

private final class FormulaSocket {
    let descriptor: Int32
    let peer: FormulaRole
    static let chunk = 32 * 1024

    init(_ descriptor: Int32, peer: FormulaRole) throws {
        guard descriptor >= 0, peer.trusts(descriptor) else {
            if descriptor >= 0 { close(descriptor) }
            throw FormulaJob.Refusal.unavailable
        }
        self.descriptor = descriptor
        self.peer = peer
    }

    deinit { close(descriptor) }

    func send(_ message: FormulaMessage) throws { try sendBytes(LinuxPolicyStore.encoded(message)) }

    func sendBytes(_ bytes: Data) throws {
        guard peer.trusts(descriptor), bytes.count <= Self.chunk, !bytes.isEmpty,
            bytes.withUnsafeBytes({ brewmdm_send(descriptor, $0.baseAddress, bytes.count) }) == 0
        else { throw FormulaJob.Refusal.unavailable }
    }

    func receiveBytes(timeout: Int32) throws -> Data {
        var bytes = Data(count: Self.chunk)
        let count = bytes.withUnsafeMutableBytes { brewmdm_receive(descriptor, $0.baseAddress, $0.count, timeout) }
        guard count > 0, count <= bytes.count, peer.trusts(descriptor) else { throw FormulaJob.Refusal.unavailable }
        return bytes.prefix(count)
    }

    func read(timeout: Int32 = 180_000) throws -> FormulaMessage {
        let bytes = try receiveBytes(timeout: timeout)
        let decoded = try JSONDecoder().decode(FormulaMessage.self, from: bytes)
        guard try LinuxPolicyStore.encoded(decoded) == bytes else { throw FormulaJob.Refusal.invalid }
        return decoded
    }

    func request(_ message: FormulaMessage, timeout: Int32 = 180_000) throws -> FormulaMessage {
        try send(message)
        return try read(timeout: timeout)
    }
}

struct FormulaChannel {
    private let worker: FormulaSocket
    private let observer: FormulaSocket

    init() throws {
        guard FormulaRole.daemon.ready(), !FormulaJob.architecture.isEmpty else { throw FormulaJob.Refusal.unavailable }
        worker = try FormulaSocket(brewmdm_connect(FormulaRole.worker.socket), peer: .worker)
        guard case .ready = try worker.read(timeout: 5000) else { throw FormulaJob.Refusal.unavailable }
        observer = try FormulaSocket(brewmdm_connect(FormulaRole.observer.socket), peer: .observer)
        guard case .ready = try observer.read(timeout: 5000) else { throw FormulaJob.Refusal.unavailable }
    }

    func observe() throws -> Data {
        // A surviving child or an unauthenticated peer cannot supply an idle indication.
        guard case .accepted = try worker.request(.idle), case .size(let size) = try observer.request(.snapshot),
            size > 0, size <= HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes
        else { throw FormulaJob.Refusal.invalid }
        var bytes = Data()
        while bytes.count < size {
            try observer.send(.next)
            let chunk = try observer.receiveBytes(timeout: 5000)
            guard chunk.count <= size - bytes.count else { throw FormulaJob.Refusal.invalid }
            bytes.append(chunk)
        }
        return bytes
    }

    func resolve(_ job: FormulaJob) throws -> FormulaJob.Candidate? {
        guard case .resolved(let candidate) = try worker.request(.resolve(job)) else { throw FormulaJob.Refusal.invalid }
        return candidate
    }

    func launch(_ job: FormulaJob, _ candidate: FormulaJob.Candidate?, _ deadline: FormulaDeadline) throws {
        guard case .accepted = try worker.request(.execute(job, candidate, deadline), timeout: 900_000) else { throw FormulaJob.Refusal.unavailable }
    }
}

package enum FormulaService {
    /// Only the packaged units can enter this loop. Neither accepts a path, argument vector or environment.
    package static func run(observer: Bool, collect: () throws -> Data) throws {
        let role: FormulaRole = observer ? .observer : .worker
        try role.requireReady()
        let path = role.socket
        if unlink(path) != 0 && errno != ENOENT { throw FormulaJob.Refusal.unavailable }
        let listener = brewmdm_listen(path)
        guard listener >= 0 else { throw FormulaJob.Refusal.unavailable }
        defer {
            close(listener)
            unlink(path)
        }
        guard chmod(path, 0o660) == 0, brewmdm_notify_ready() == 0 else { throw FormulaJob.Refusal.unavailable }
        while true {
            guard role.ready() else { throw FormulaJob.Refusal.unavailable }
            let connection = brewmdm_accept(listener)
            guard connection >= 0 else { throw FormulaJob.Refusal.unavailable }
            guard let socket = try? FormulaSocket(connection, peer: .daemon) else { continue }
            if observer { try? inspect(socket, collect) } else { try? serve(socket) }
        }
    }

    private static func inspect(_ socket: FormulaSocket, _ collect: () throws -> Data) throws {
        try socket.send(.ready)
        while case .snapshot = try socket.read(timeout: 1_200_000) {
            guard FormulaRole.observer.ready() else { throw FormulaJob.Refusal.unavailable }
            let bytes = try collect()
            guard bytes.count <= HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes else { throw FormulaJob.Refusal.invalid }
            try socket.send(.size(bytes.count))
            for offset in stride(from: 0, to: bytes.count, by: FormulaSocket.chunk) {
                guard case .next = try socket.read(timeout: 5000) else { throw FormulaJob.Refusal.invalid }
                try socket.sendBytes(bytes.subdata(in: offset..<min(offset + FormulaSocket.chunk, bytes.count)))
            }
        }
    }

    private static func serve(_ socket: FormulaSocket) throws {
        let lock = try FormulaLock(exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        try socket.send(.ready)
        let brew = FormulaBrew()
        var session = WorkerSession()
        while true {
            let request = try socket.read()
            guard FormulaRole.worker.ready() else { throw FormulaJob.Refusal.unavailable }
            try socket.send(session.reply(to: request, resolve: brew.resolve, execute: brew.execute))
        }
    }

    struct WorkerSession {
        private var planned: FormulaJob?
        private var candidate: FormulaJob.Candidate?
        private var launched = false

        mutating func reply(
            to request: FormulaMessage, resolve: (FormulaJob) throws -> FormulaJob.Candidate?,
            execute: (FormulaJob, FormulaJob.Candidate?, FormulaDeadline) throws -> Void
        ) throws -> FormulaMessage {
            switch request {
            case .idle: return .accepted
            case .resolve(let job) where !launched && (planned == nil || planned == job):
                candidate = try resolve(job)
                planned = job
                return .resolved(candidate)
            case .execute(let job, let approved, let deadline) where !launched && job == planned && candidate == approved:
                launched = true
                do {
                    try execute(job, approved, deadline)
                    return .accepted
                } catch { return .refused }
            default: throw FormulaJob.Refusal.invalid
            }
        }
    }

    package static func withObservationLock<Result>(_ body: () throws -> Result) throws -> Result {
        // Only the report service publishes this observation. Personal observations
        // can still run on an unmanaged prefix or without the service's private group.
        let report = SignerFiles.text("/proc/self/cgroup") == "0::/system.slice/brewmdm-report.service\n"
        if !report && access(FormulaLock.file, R_OK) != 0 {
            // An unpackaged observer has no managed lock.
            if errno != ENOENT {
                FileHandle.standardError.write(Data("The prefix lock is unavailable. This observation can overlap a package change.\n".utf8))
            }
            return try body()
        }
        let lock = try FormulaLock(exclusive: false, wait: report ? .seconds(30) : .zero)
        return try withExtendedLifetime(lock, body)
    }
}
#endif
