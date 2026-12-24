#if os(Linux)
import BrewMDMLinuxSigner
import CBrewMDMLinuxSystem
import Foundation
import Glibc

/// Small files that must be whole or absent, and that only one account may write.
enum AgentFiles {
    /// The file is there and cannot be used. That is never the same as no file.
    struct Unusable: Error {}

    static func openDirectory(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    /// Nil only when there is no such file. Permission bits in `forbidden` make the file unusable.
    static func read(_ name: String, in directory: Int32, owner: uid_t, forbidden: mode_t, limit: Int) throws -> Data? {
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
            let bytes = SignerFiles.read(descriptor, limit: limit)
        else { throw Unusable() }
        return bytes
    }

    /// Whether nothing has this name. An answer that the system cannot give counts as something.
    static func isAbsent(_ name: String, in directory: Int32) -> Bool {
        var status = stat()
        return fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
    }

    static func temporaryName(_ name: String) -> String { ".\(name).new" }

    enum Publication: String, Codable { case beforeRename, afterRename }

    /// Makes the bytes durable under a temporary name before the file gets its own. A failure can leave
    /// the temporary name behind.
    static func publish(
        _ bytes: Data, as name: String, in directory: Int32, mode: mode_t, replacing: Bool,
        checkpoint: (Publication) -> Void = { _ in }
    ) -> Bool {
        let temporary = temporaryName(name)
        if replacing { _ = unlinkat(directory, temporary, 0) }
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard fchmod(descriptor, mode) == 0, SignerFiles.write(bytes, to: descriptor), fsync(descriptor) == 0 else {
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
}
#endif
