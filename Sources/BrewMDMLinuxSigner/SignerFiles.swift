#if os(Linux)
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
