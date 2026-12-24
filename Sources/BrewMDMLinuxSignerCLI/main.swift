import BrewMDMLinuxSigner
import Foundation

#if os(Linux)
import Glibc

do {
    try LinuxSigner.run(arguments: Array(CommandLine.arguments.dropFirst()))
} catch {
    let reason = (error as? SignerFailure)?.rawValue ?? "it failed"
    FileHandle.standardError.write(Data("The signer is not ready: \(reason).\n".utf8))
    if (error as? SignerFailure) == .accept { exit(EX_TEMPFAIL) }
    // The unit does not restart after this status, because only an administrator can correct the cause.
    exit(EX_CONFIG)
}
#else
import Darwin

FileHandle.standardError.write(Data("unavailable: the signer requires Linux\n".utf8))
exit(1)
#endif
