import BrewMDMBuild
import BrewMDMInventoryCore
import BrewMDMProtocol

/// The immutable shared core this Linux product is built from.
///
/// The product reaches both core libraries and the protocol module through
/// these names, so it cannot compile without the pinned core release and the
/// direct protocol pin that release embeds.
public enum LinuxAgentCore {
    /// The protocol revision the selected agent-core release was compiled against.
    public static let compiledProtocolRevision = BrewMDMAgentBuild.compiledProtocolRevision

    /// The core's Linux-neutral projection of captured Homebrew metadata.
    public typealias InventorySource = HomebrewInventorySourceV2

    /// The shared in-process retry buffer for a product-supplied enrolled session.
    package typealias InventoryReporter = HomebrewInventoryReporter

    /// The protocol model the inventory projection returns.
    public typealias InventoryContent = HomebrewInventoryContentV1
}
