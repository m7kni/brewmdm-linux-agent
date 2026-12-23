#if os(Linux)
@testable import BrewMDMLinuxSigner
import Crypto
import Foundation
import Glibc
import Testing

@Suite("The device key file")
struct SignerKeyStoreTests {
    @Test("The first start makes one key, and later starts keep it")
    func keepsOneKey() throws {
        let fixture = try KeyDirectory()
        defer { fixture.remove() }

        let first = try fixture.store.open()
        #expect(try fixture.store.open().rawRepresentation == first.rawRepresentation)

        #expect(try fixture.contents(SignerKeyStore.markerName) == first.publicKey.x963Representation)
        #expect(try fixture.names() == [SignerKeyStore.keyName, SignerKeyStore.markerName].sorted())
        for name in try fixture.names() {
            var status = stat()
            let result = lstat(fixture.path(name), &status)
            #expect(result == 0)
            #expect(status.st_mode & 0o7777 == 0o600)
        }
    }

    enum Damage: String, CaseIterable {
        case noKey, noMarker, unfinishedWrite, otherKey, notAKey, longKey, linkedKey, symbolicKey, pipe, readableKey, openDirectory
    }

    @Test("Damaged or foreign state is refused and left as it was", arguments: Damage.allCases)
    func refusesDamage(_ damage: Damage) throws {
        let fixture = try KeyDirectory()
        defer { fixture.remove() }
        _ = try fixture.store.open()
        let key = fixture.path(SignerKeyStore.keyName)
        let outside = fixture.path("../\(fixture.name)-outside")
        defer { unlink(outside) }
        switch damage {
        case .noKey: #expect(unlink(key) == 0)
        case .noMarker: #expect(unlink(fixture.path(SignerKeyStore.markerName)) == 0)
        case .unfinishedWrite: try fixture.write(Data(), to: ".\(SignerKeyStore.keyName).new")
        case .otherKey: try fixture.write(P256.Signing.PrivateKey().rawRepresentation, to: SignerKeyStore.keyName)
        case .notAKey: try fixture.write(Data(repeating: 0, count: 32), to: SignerKeyStore.keyName)
        case .longKey: try fixture.write(try fixture.contents(SignerKeyStore.keyName) + [0], to: SignerKeyStore.keyName)
        case .linkedKey: #expect(link(key, outside) == 0)
        case .symbolicKey:
            #expect(rename(key, outside) == 0)
            #expect(symlink(outside, key) == 0)
        case .pipe:
            #expect(unlink(key) == 0)
            #expect(mkfifo(key, 0o600) == 0)
        case .readableKey: #expect(chmod(key, 0o640) == 0)
        case .openDirectory: #expect(chmod(fixture.directory, 0o750) == 0)
        }
        let before = try fixture.names()

        #expect(throws: SignerFailure.keyState) { try fixture.store.open() }
        #expect(try fixture.names() == before)
    }

    @Test("State of another owner is refused", arguments: [SignerKeyStore.keyName, SignerKeyStore.markerName, "."])
    func refusesOtherOwner(_ name: String) throws {
        // Only root can give a file away. The hosted test image runs as root, and any other run must fail here.
        try #require(geteuid() == 0)
        let fixture = try KeyDirectory()
        defer { fixture.remove() }
        let key = try fixture.store.open()

        #expect(chown(fixture.path(name), 65534, 0) == 0)
        #expect(throws: SignerFailure.keyState) { try fixture.store.open() }

        #expect(chown(fixture.path(name), 0, 0) == 0)
        #expect(try fixture.store.open().rawRepresentation == key.rawRepresentation)
    }

    @Test("No key is made on storage that a restart can empty")
    func refusesVolatileStorage() throws {
        let fixture = try KeyDirectory()
        defer { fixture.remove() }
        var store = fixture.store
        store.isPersistent = { _ in false }

        #expect(throws: SignerFailure.volatileStorage) { try store.open() }
        #expect(try fixture.names().isEmpty)
    }
}

private struct KeyDirectory {
    let name = "brewmdm-signer-\(UUID().uuidString)"
    var directory: String { NSTemporaryDirectory() + "/" + name }
    /// The container's file system is an overlay, which the production check refuses.
    var store: SignerKeyStore { SignerKeyStore(directory: directory, owner: geteuid(), isPersistent: { _ in true }) }

    init() throws {
        try #require(mkdir(directory, 0o700) == 0)
    }

    func path(_ name: String) -> String { directory + "/" + name }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory).sorted() }
    func contents(_ name: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path(name))) }
    func remove() { try? FileManager.default.removeItem(atPath: directory) }

    func write(_ bytes: Data, to name: String) throws {
        try bytes.write(to: URL(fileURLWithPath: path(name)))
        try #require(chmod(path(name), 0o600) == 0)
    }
}
#endif
