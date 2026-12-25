#if os(Linux)
import Foundation

/// One enrolled device's in-memory reporting state. The caller supplies the sender and decides when to attempt delivery.
struct LinuxInventoryReporting: Sendable {
    private let reporter: LinuxAgentCore.InventoryReporter

    init(enrolledDeviceID: UUID, send: @escaping LinuxAgentCore.InventoryReporter.Send) {
        reporter = LinuxAgentCore.InventoryReporter(enrolledDeviceID: enrolledDeviceID, send: send)
    }

    func report() async throws -> LinuxAgentCore.InventoryReporter.Delivery {
        try Task.checkCancellation()
        return try await reporter.submit(LinuxHomebrewObservation.collectSnapshot())
    }

    /// Collect through the same validated path using caller-supplied probe captures.
    func report(at date: Date, receiptTap: @Sendable (String, String, String) throws -> String, run: @escaping @Sendable (LinuxHomebrewObservation.Probe) throws -> Data) async throws
        -> LinuxAgentCore.InventoryReporter.Delivery
    {
        try Task.checkCancellation()
        return try await reporter.submit(LinuxHomebrewObservation.collectSnapshot(at: date, receiptTap: receiptTap, run: run))
    }

    func retryPending() async throws -> LinuxAgentCore.InventoryReporter.Delivery? {
        try await reporter.retryPending()
    }
}
#endif
