#if os(Linux)
import BrewMDMEnrollmentCore
import BrewMDMLinuxSigner
import BrewMDMProtocol
import Foundation
import Glibc

/// The server this device uses. Root writes it, so the daemon cannot choose another.
struct AgentSettings: Codable, Equatable {
    static let directory = "/etc/brewmdm"
    static let name = "agent.json"

    var server: String

    /// The address, which must have the one spelling that a binding can hold.
    func origin() throws(AgentOutcome) -> EnrollmentOrigin {
        guard let url = URL(string: server), let origin = try? EnrollmentOrigin(url), origin.url.absoluteString == server,
            (try? EnrollmentDeclaredCustody.linuxRootSigner.bindingContext(origin: origin)) != nil
        else { throw .unusableSettings }
        return origin
    }
}

/// What an administrator hands the daemon for one enrolment.
///
/// Only root can open the file. The service manager opens it as the daemon's standard input, so other
/// programs of the daemon's account, such as Homebrew under the observer, cannot read the token.
struct EnrolmentRequest: Codable, Equatable {
    static let directory = "/run/brewmdm-enrolment"
    static let name = "request.json"

    var token: String
    var deviceName: String

    static func tokenBytes(_ token: String) -> Data? {
        try? DeviceAuthenticationProtocolV2.decodeCanonicalBase64URL(
            token, expectedByteCount: DeviceAuthenticationV2Limits.credentialBytes)
    }
}

/// Reads what root left for the daemon.
struct AgentInputs {
    private static let limit = 4096

    var settingsDirectory = AgentSettings.directory
    var settingsOwner: uid_t = 0
    var request: Int32 = STDIN_FILENO

    func readSettings() throws(AgentOutcome) -> AgentSettings? {
        let directory = AgentFiles.openDirectory(settingsDirectory)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw .unusableSettings
        }
        defer { close(directory) }
        do {
            let bytes = try AgentFiles.read(
                AgentSettings.name, in: directory, owner: settingsOwner, forbidden: 0o022, limit: Self.limit)
            guard let bytes else { return nil }
            return try JSONDecoder().decode(AgentSettings.self, from: bytes)
        } catch {
            throw .unusableSettings
        }
    }

    /// Nil when nobody asked for an enrolment, which an empty file says.
    func readRequest() throws(AgentOutcome) -> EnrolmentRequest? {
        guard let bytes = SignerFiles.read(request, limit: Self.limit) else { throw .unusableSettings }
        if bytes.isEmpty { return nil }
        guard let value = try? JSONDecoder().decode(EnrolmentRequest.self, from: bytes) else { throw .unusableSettings }
        return value
    }
}
#endif
