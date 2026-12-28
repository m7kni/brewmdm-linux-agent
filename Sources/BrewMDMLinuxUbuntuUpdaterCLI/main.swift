import BrewMDMLinuxUbuntuUpdater
import Foundation

#if os(Linux)
import Glibc

do {
    try LinuxUbuntuUpdater.run(arguments: Array(CommandLine.arguments.dropFirst()))
    exit(0)
} catch {
    let reason = (error as? LinuxUbuntuUpdater.Failure)?.rawValue ?? "it failed"
    FileHandle.standardError.write(Data("The Ubuntu security updater is not ready: \(reason).\n".utf8))
    if (error as? LinuxUbuntuUpdater.Failure) == .accept { exit(EX_TEMPFAIL) }
    exit(EX_CONFIG)
}
#else
import Darwin

FileHandle.standardError.write(Data("unavailable: the Ubuntu security updater requires Linux\n".utf8))
exit(1)
#endif
