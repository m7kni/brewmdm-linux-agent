#if os(Linux)
import BrewMDMDeviceProof
import BrewMDMDeviceReporting
import BrewMDMProtocol
import Foundation
import Glibc

/// A session can change between attempts. The inventory body for a collection time cannot.
/// Only the sender writes these two files, under the report directory lock.
struct PreparedInventory: DeviceHTTPTransport {
    struct Key: Codable, Equatable {
        let instance: String
        let device: String
        let key: String
        let collectedAt: String
        let sourceHash: String

        init(device: DeviceEnrollmentBindingV5, observation: HomebrewInventorySnapshotV2) {
            instance = device.instanceId
            self.device = device.deviceId
            key = device.keyId
            collectedAt = observation.collectedAt
            sourceHash = observation.contentHash
        }
    }

    private struct Record: Codable {
        let key: Key
        let body: Data
    }

    static let name = "prepared.v2"
    private static let attempt = "attempt.v2"
    let snapshot: HomebrewInventorySnapshotV2
    private let bytes: Data
    private let transport: any DeviceHTTPTransport

    struct ConflictingObservation: Error {}

    static func read(for key: Key, in folder: Int32, owner: uid_t, transport: any DeviceHTTPTransport) throws -> Self? {
        let marker = try AgentFiles.read(attempt, in: folder, owner: owner, forbidden: 0o7177, limit: 4096)
        let previous = try marker.map { try JSONDecoder().decode(Key.self, from: $0) }
        let bytes = try AgentFiles.read(
            name, in: folder, owner: owner, forbidden: 0o7177, limit: 2 * HomebrewInventoryLimits.maximumSnapshotV2EncodedBytes)
        // If an attempt was possible, a damaged record must never cause a second projection.
        // Another collection time can supersede it, even if the last reply was lost.
        guard let bytes, let saved = try? JSONDecoder().decode(Record.self, from: bytes), saved.key == key,
            let snapshot = try? HomebrewInventoryConformance.decodeSnapshotV2(from: saved.body),
            snapshot.collectedAt == key.collectedAt, try encode(snapshot) == saved.body
        else {
            guard previous?.collectedAt != key.collectedAt else { throw ConflictingObservation() }
            return nil
        }
        if previous != key { try mark(key, in: folder) }
        guard fsync(folder) == 0 else { throw AgentFiles.Unusable() }
        return Self(snapshot: snapshot, bytes: saved.body, transport: transport)
    }

    static func save(_ snapshot: HomebrewInventorySnapshotV2, for key: Key, in folder: Int32, transport: any DeviceHTTPTransport) throws -> Self {
        let bytes = try encode(snapshot)
        _ = try HomebrewInventoryConformance.decodeSnapshotV2(from: bytes)
        let record = try encode(Record(key: key, body: bytes))
        guard AgentFiles.publish(record, as: name, in: folder, mode: 0o600, replacing: true) else { throw AgentFiles.Unusable() }
        try mark(key, in: folder)
        return Self(snapshot: snapshot, bytes: bytes, transport: transport)
    }

    private static func mark(_ key: Key, in folder: Int32) throws {
        guard AgentFiles.publish(try encode(key), as: attempt, in: folder, mode: 0o600, replacing: true) else { throw AgentFiles.Unusable() }
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    // The shared client owns session renewal, validation and retries. It encodes the snapshot
    // afresh on each start, so send the retained encoding of that same verified value.
    func inventory(body: Data, credential: DeviceSessionCredential) async throws -> DeviceHTTPResponse {
        guard try HomebrewInventoryConformance.decodeSnapshotV2(from: body) == snapshot else { throw HomebrewInventoryReportError.invalidReport }
        return try await transport.inventory(body: bytes, credential: credential)
    }

    func challenge(body: Data) async throws -> DeviceHTTPResponse { try await transport.challenge(body: body) }

    func session(body: Data, idempotencyKey: String) async throws -> DeviceHTTPResponse {
        try await transport.session(body: body, idempotencyKey: idempotencyKey)
    }
}
#endif
