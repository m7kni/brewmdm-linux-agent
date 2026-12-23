import BrewMDMLinuxEnrolment
import Foundation

#if os(Linux)
do {
    try LinuxAgentService.start()
} catch {
    LinuxAgentService.end(error)
}
LinuxAgentService.end(await LinuxAgentService.run())
#else
import Darwin

FileHandle.standardError.write(Data("unavailable: the agent service requires Linux\n".utf8))
exit(1)
#endif
