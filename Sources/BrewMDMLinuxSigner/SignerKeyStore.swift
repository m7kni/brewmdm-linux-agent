#if os(Linux)
import CBrewMDMLinuxSystem
import Crypto
import Foundation
import Glibc

/// The device key and the marker that records its public point.
///
/// The marker is durable before the key exists. A key without a marker is therefore not one this signer
/// made, and a marker without a key is an interrupted creation. Neither is repaired, because a repair
/// could adopt a foreign key or silently change the device's identity.
struct SignerKeyStore {
    static let markerName = "device-key.public.v1"
    static let keyName = "device-key.v1"
    private static let publicPointBytes = 65
    private static let privateKeyBytes = 32

    let directory: String
    var owner: uid_t = 0
    var isPersistent: (Int32) -> Bool = { brewmdm_is_persistent_filesystem($0) == 1 }

    /// Returns the key, creating it only in an empty directory.
    func open() throws -> P256.Signing.PrivateKey {
        let descriptor = Glibc.open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SignerFailure.keyState }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_uid == owner, permissions(status) == 0o700 else {
            throw SignerFailure.keyState
        }
        guard isPersistent(descriptor) else { throw SignerFailure.volatileStorage }

        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            throw SignerFailure.keyState
        }
        if names.isEmpty {
            let key = P256.Signing.PrivateKey()
            try publish(key.publicKey.x963Representation, as: Self.markerName, in: descriptor)
            try publish(key.rawRepresentation, as: Self.keyName, in: descriptor)
        } else {
            guard Set(names) == [Self.markerName, Self.keyName] else { throw SignerFailure.keyState }
        }
        return try load(from: descriptor)
    }

    private func load(from directory: Int32) throws -> P256.Signing.PrivateKey {
        let marker = try contents(of: Self.markerName, count: Self.publicPointBytes, in: directory)
        let bytes = try contents(of: Self.keyName, count: Self.privateKeyBytes, in: directory)
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: bytes),
            key.publicKey.x963Representation == marker
        else { throw SignerFailure.keyState }
        // An earlier run may have stopped before its last write reached the disk.
        guard fsync(directory) == 0 else { throw SignerFailure.keyStorage }
        return key
    }

    private func contents(of name: String, count: Int, in directory: Int32) throws -> Data {
        // O_NONBLOCK so that a pipe put here cannot stall the signer.
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw SignerFailure.keyState }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            status.st_uid == owner, permissions(status) == 0o600, status.st_nlink == 1,
            let bytes = SignerFiles.read(descriptor, limit: count), bytes.count == count
        else { throw SignerFailure.keyState }
        guard fsync(descriptor) == 0 else { throw SignerFailure.keyStorage }
        return bytes
    }

    private func publish(_ bytes: Data, as name: String, in directory: Int32) throws {
        let temporary = ".\(name).new"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SignerFailure.keyStorage }
        defer { close(descriptor) }
        guard fchmod(descriptor, 0o600) == 0, SignerFiles.write(bytes, to: descriptor), fsync(descriptor) == 0,
            brewmdm_rename_without_replacing(directory, temporary, name) == 0, fsync(directory) == 0
        else { throw SignerFailure.keyStorage }
    }

    private func permissions(_ status: stat) -> mode_t { status.st_mode & 0o7777 }
}
#endif
