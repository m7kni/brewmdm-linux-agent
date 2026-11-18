// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "1b8999df67e7f45f3a2b829b042a6509a9a9949d"

let package = Package(
    name: "BrewMDMLinuxAgent",
    dependencies: [
        .package(
            url: "https://github.com/brewmdm/protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "v0.1.1"
        ),
    ]
)

let invalidManifestFixture =
