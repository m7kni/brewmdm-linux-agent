#if os(Linux)
import BrewMDMProtocol
import Foundation
import Glibc

/// Durable replay history and per-run result storage under `/var/lib/brewmdm-ubuntu-updater`.
package struct UbuntuUpdaterStore: Sendable {
    package static let defaultDirectory = "/var/lib/brewmdm-ubuntu-updater"
    package static let historyFileName = "history.json"
    package static let runsDirectoryName = "runs"
    private static let historyLimit = 4 * 1024 * 1024

    package enum StoreError: Error, Equatable {
        case damaged
        case busy
    }

    package enum Phase: String, Codable, Equatable, Sendable {
        case inFlight
        case completed
    }

    package struct HistoryEntry: Codable, Equatable, Sendable {
        package var runId: String
        package var instanceId: String
        package var deviceId: String
        package var deviceKeySha256: String
        package var requestDigest: String
        package var phase: Phase
        package var startedAt: UInt64?
        package var finishedAt: UInt64?
        package var rebootRequiredBefore: Bool?
        package var deliveredToServer: Bool
        package var packages: [UbuntuSecurityUpdatePlanPackageV1]

        fileprivate var enrolmentIdentity: UbuntuUpdaterEnrolmentIdentity {
            UbuntuUpdaterEnrolmentIdentity(instanceId: instanceId, deviceId: deviceId, deviceKeySha256: deviceKeySha256)
        }
    }

    package struct HistoryState: Codable, Equatable, Sendable {
        package var formatVersion: Int = 1
        package var lastRefusal: String?
        package var entries: [String: HistoryEntry] = [:]
    }

    package enum RunLookup: Equatable, Sendable {
        case absent
        case inFlight(HistoryEntry?)
        case completed(UbuntuSecurityUpdateResultV1)
    }

    private struct StartMarker: Codable {
        let runId: String
        let requestDigest: String
        let startedAt: UInt64
    }

    package let directory: String
    package let owner: uid_t

    package init(directory: String = Self.defaultDirectory, owner: uid_t = 0) {
        self.directory = directory
        self.owner = owner
    }

    package func withLock<Result>(_ body: (LockedStore) throws -> Result) throws -> Result {
        let stateFD = try openStateDirectory()
        defer { close(stateFD) }
        guard flock(stateFD, LOCK_EX) == 0 else { throw StoreError.busy }
        defer { _ = flock(stateFD, LOCK_UN) }
        let runsFD = try openRunsDirectory(in: stateFD)
        defer { close(runsFD) }
        return try body(LockedStore(stateFD: stateFD, runsFD: runsFD, owner: owner))
    }

    private func openStateDirectory() throws -> Int32 {
        let descriptor = UbuntuUpdaterFiles.openDirectory(directory)
        guard descriptor >= 0 else { throw StoreError.damaged }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            close(descriptor)
            throw StoreError.damaged
        }
        return descriptor
    }

    private func openRunsDirectory(in stateFD: Int32) throws -> Int32 {
        if mkdirat(stateFD, Self.runsDirectoryName, 0o700) != 0, errno != EEXIST {
            throw StoreError.damaged
        }
        let descriptor = openat(stateFD, Self.runsDirectoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw StoreError.damaged }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            close(descriptor)
            throw StoreError.damaged
        }
        return descriptor
    }

    package struct LockedStore {
        let stateFD: Int32
        let runsFD: Int32
        let owner: uid_t

        package func loadHistory() throws -> HistoryState {
            do {
                guard
                    let bytes = try UbuntuUpdaterFiles.readRegular(
                        UbuntuUpdaterStore.historyFileName, in: stateFD, owner: owner,
                        forbidden: 0o7177, limit: UbuntuUpdaterStore.historyLimit)
                else {
                    return HistoryState()
                }
                let decoded = try JSONDecoder().decode(HistoryState.self, from: bytes)
                guard decoded.formatVersion == 1 else { throw StoreError.damaged }
                return decoded
            } catch let error as StoreError {
                throw error
            } catch {
                throw StoreError.damaged
            }
        }

        package func saveHistory(_ history: HistoryState) throws {
            let bytes: Data
            do {
                bytes = try UbuntuUpdaterFiles.canonicalEncode(history)
            } catch {
                throw StoreError.damaged
            }
            guard bytes.count <= UbuntuUpdaterStore.historyLimit,
                UbuntuUpdaterFiles.publish(
                    bytes, as: UbuntuUpdaterStore.historyFileName, in: stateFD, mode: 0o600, replacing: true)
            else {
                throw StoreError.damaged
            }
        }

        package func lookup(runId: String, expectedDigest: String, history: HistoryState) throws -> RunLookup {
            if let entry = history.entries[runId] {
                guard entry.requestDigest == expectedDigest else { throw StoreError.damaged }
                switch entry.phase {
                case .inFlight:
                    return .inFlight(entry)
                case .completed:
                    let saved = try readResult(runId: runId)
                    guard saved.runId == runId, saved.requestDigest == expectedDigest else {
                        throw StoreError.damaged
                    }
                    return .completed(saved)
                }
            }
            if UbuntuUpdaterFiles.exists(Self.startedFileName(runId), in: runsFD) {
                return .inFlight(nil)
            }
            if UbuntuUpdaterFiles.exists(Self.resultFileName(runId), in: runsFD) {
                throw StoreError.damaged
            }
            return .absent
        }

        package func recordStart(
            payload: UbuntuSecurityUpdatePayloadV1,
            requestDigest: String,
            startedAt: UInt64,
            rebootRequiredBefore: Bool?
        ) throws {
            var history = try loadHistory()
            guard history.entries[payload.runId] == nil else { throw StoreError.damaged }
            let identity = UbuntuUpdaterEnrolmentIdentity(
                instanceId: payload.instanceId, deviceId: payload.deviceId, deviceKeySha256: payload.deviceKeySha256)
            history = try maintainHistory(history, nowMilliseconds: startedAt, matching: identity)
            let marker = StartMarker(runId: payload.runId, requestDigest: requestDigest, startedAt: startedAt)
            let markerBytes: Data
            do {
                markerBytes = try UbuntuUpdaterFiles.canonicalEncode(marker)
            } catch {
                throw StoreError.damaged
            }
            guard
                UbuntuUpdaterFiles.createExclusive(
                    markerBytes, as: Self.startedFileName(payload.runId), in: runsFD, mode: 0o600)
            else {
                throw StoreError.damaged
            }
            history.entries[payload.runId] = HistoryEntry(
                runId: payload.runId,
                instanceId: payload.instanceId,
                deviceId: payload.deviceId,
                deviceKeySha256: payload.deviceKeySha256,
                requestDigest: requestDigest,
                phase: .inFlight,
                startedAt: startedAt,
                finishedAt: nil,
                rebootRequiredBefore: rebootRequiredBefore,
                deliveredToServer: false,
                packages: payload.packages
            )
            try saveHistory(history)
        }

        package func recordResult(_ result: UbuntuSecurityUpdateResultV1, recordAsLastRefusal: Bool) throws {
            let encoded: Data
            do {
                encoded = try UbuntuSecurityUpdateProtocolV1.encodeResult(result)
            } catch {
                throw StoreError.damaged
            }
            guard
                UbuntuUpdaterFiles.publish(
                    encoded, as: Self.resultFileName(result.runId), in: runsFD, mode: 0o600, replacing: true)
            else {
                throw StoreError.damaged
            }
            var history = try loadHistory()
            if recordAsLastRefusal, let reason = result.refusalReason {
                history.lastRefusal = reason
            }
            history.entries[result.runId] = HistoryEntry(
                runId: result.runId,
                instanceId: result.instanceId,
                deviceId: result.deviceId,
                deviceKeySha256: result.deviceKeySha256,
                requestDigest: result.requestDigest,
                phase: .completed,
                startedAt: result.startedAt,
                finishedAt: result.finishedAt,
                rebootRequiredBefore: result.rebootRequiredBefore,
                deliveredToServer: false,
                packages: []
            )
            try saveHistory(history)
        }

        package func recordLastRefusal(_ reason: String) throws {
            var history = try loadHistory()
            history.lastRefusal = reason
            try saveHistory(history)
        }

        package func acknowledge(runId: String, nowMilliseconds: UInt64) throws {
            _ = try maintainHistory(loadHistory(), nowMilliseconds: nowMilliseconds, acknowledging: runId)
        }

        package func maintainHistory(
            _ history: HistoryState,
            nowMilliseconds: UInt64,
            matching identity: UbuntuUpdaterEnrolmentIdentity? = nil,
            acknowledging runId: String? = nil
        ) throws -> HistoryState {
            var retained = history
            var removedIds: [String] = []
            var changed = false
            for (id, original) in history.entries {
                var entry = original
                if id == runId { entry.deliveredToServer = true }
                let previousEnrolment = identity.map { $0 != entry.enrolmentIdentity } ?? false
                if previousEnrolment || Self.hasExpired(entry, nowMilliseconds: nowMilliseconds) {
                    guard entry.runId == id, UUID(uuidString: id)?.uuidString.lowercased() == id else {
                        throw StoreError.damaged
                    }
                    retained.entries.removeValue(forKey: id)
                    removedIds.append(id)
                    changed = true
                } else {
                    // Only in-flight recovery needs the plan. Completed results keep their own package outcomes.
                    if entry.phase == .completed { entry.packages = [] }
                    if entry != original {
                        retained.entries[id] = entry
                        changed = true
                    }
                }
            }
            if changed { try saveHistory(retained) }
            // Publish the index first so interruption cannot leave retained entries pointing at deleted results.
            for id in removedIds {
                _ = unlinkat(runsFD, Self.resultFileName(id), 0)
                _ = unlinkat(runsFD, Self.startedFileName(id), 0)
            }
            if !removedIds.isEmpty { _ = fsync(runsFD) }
            return retained
        }

        private static func hasExpired(_ entry: HistoryEntry, nowMilliseconds: UInt64) -> Bool {
            guard entry.deliveredToServer, entry.phase == .completed,
                let finished = entry.finishedAt, nowMilliseconds > finished
            else { return false }
            return nowMilliseconds - finished > UbuntuSecurityUpdateLimitsV1.resultRetentionMilliseconds
        }

        package func undeliveredResults(
            history: HistoryState,
            matching identity: UbuntuUpdaterEnrolmentIdentity?
        ) throws -> [UbuntuSecurityUpdateResultV1] {
            guard let identity else { return [] }
            let pending = history.entries.values
                .filter {
                    $0.phase == .completed
                        && !$0.deliveredToServer
                        && $0.enrolmentIdentity == identity
                }
                .sorted { lhs, rhs in
                    let leftTime = lhs.finishedAt ?? 0
                    let rightTime = rhs.finishedAt ?? 0
                    if leftTime != rightTime { return leftTime < rightTime }
                    return lhs.runId < rhs.runId
                }
            var results: [UbuntuSecurityUpdateResultV1] = []
            results.reserveCapacity(pending.count)
            for entry in pending {
                let saved = try readResult(runId: entry.runId)
                guard saved.runId == entry.runId,
                    saved.requestDigest == entry.requestDigest,
                    identity.matches(saved)
                else {
                    throw StoreError.damaged
                }
                results.append(saved)
            }
            return results
        }

        package func readResult(runId: String) throws -> UbuntuSecurityUpdateResultV1 {
            do {
                guard
                    let bytes = try UbuntuUpdaterFiles.readRegular(
                        Self.resultFileName(runId), in: runsFD, owner: owner,
                        forbidden: 0o7177, limit: Int(UbuntuSecurityUpdateLimitsV1.resultBytes))
                else {
                    throw StoreError.damaged
                }
                return try UbuntuSecurityUpdateProtocolV1.decodeResult(bytes)
            } catch let error as StoreError {
                throw error
            } catch {
                throw StoreError.damaged
            }
        }

        private static func resultFileName(_ runId: String) -> String { "\(runId).json" }
        private static func startedFileName(_ runId: String) -> String { "\(runId).started" }
    }
}
#endif
