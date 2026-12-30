#if os(Linux)
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// Why the signer is not ready. The text goes to the journal, so it names no path, key or request.
package enum SignerFailure: String, Error, Equatable {
    case usage = "it takes no arguments"
    case notRoot = "it must run as root"
    case account = "the brewmdm account is missing or ambiguous"
    case confinement = "its confinement did not apply"
    case hostView = "it cannot see the host's processes and control groups"
    case daemonLaunch = "the daemon's launch settings are not safe"
    case volatileStorage = "the key directory is not on persistent storage"
    case keyState = "the device key state is incomplete, damaged or not its own"
    case keyStorage = "the device key could not be stored"
    case accept = "the socket could not accept a connection"
    case socket = "the socket could not be opened"
    case readiness = "the service manager could not be told that it is ready"
}

package enum SignerFiles {
    /// The file is there and cannot be used. That is never the same as no file.
    package struct Unusable: Error {
        package init() {}
    }

    package enum Publication: String, Codable { case beforeRename, afterRename }

    package static func openDirectory(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    /// Nil only when there is no such file. Permission bits in `forbidden` make the file unusable.
    package static func read(_ name: String, in directory: Int32, owner: uid_t, forbidden: mode_t, limit: Int) throws -> Data? {
        // O_NONBLOCK so that a pipe put here cannot stall the reader.
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw Unusable()
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            status.st_uid == owner, status.st_nlink == 1, status.st_mode & forbidden == 0,
            let bytes = read(descriptor, limit: limit)
        else { throw Unusable() }
        return bytes
    }

    /// Whether nothing has this name. An answer that the system cannot give counts as something.
    package static func isAbsent(_ name: String, in directory: Int32) -> Bool {
        var status = stat()
        return fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    package static func temporaryName(_ name: String) -> String { ".\(name).new" }

    /// Makes the bytes durable under a temporary name before the file gets its own. A failure can leave
    /// the temporary name behind.
    package static func publish(
        _ bytes: Data, as name: String, in directory: Int32, mode: mode_t, replacing: Bool,
        checkpoint: (Publication) -> Void = { _ in }
    ) -> Bool {
        let temporary = temporaryName(name)
        if replacing { _ = unlinkat(directory, temporary, 0) }
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fchmod(descriptor, mode) == 0, write(bytes, to: descriptor), fsync(descriptor) == 0 else {
            return false
        }
        checkpoint(.beforeRename)
        let renamed =
            replacing
            ? renameat(directory, temporary, directory, name)
            : brewmdm_rename_without_replacing(directory, temporary, name)
        guard renamed == 0 else { return false }
        checkpoint(.afterRename)
        return fsync(directory) == 0
    }

    /// Reads a small file, such as one in procfs, which reports a size of zero. Nil if it is over `limit`.
    static func read(_ path: String, limit: Int = 1 << 20) -> Data? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return read(descriptor, limit: limit)
    }

    package static func text(_ path: String) -> String? {
        // One mount or process name that is not UTF-8 must not hide the rest of the file.
        // swiftlint:disable:next optional_data_string_conversion
        read(path).map { String(decoding: $0, as: UTF8.self) }
    }

    package static func read(_ descriptor: Int32, limit: Int) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Glibc.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
            guard result.count <= limit else { return nil }
        }
    }

    package static func write(_ bytes: Data, to descriptor: Int32) -> Bool {
        var remaining = [UInt8](bytes)
        while !remaining.isEmpty {
            let count = Glibc.write(descriptor, remaining, remaining.count)
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            remaining.removeFirst(count)
        }
        return true
    }
}
#endif
