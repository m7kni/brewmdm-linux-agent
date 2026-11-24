// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "2e26a989f186d9864895265ca7e572db3bc571f5"

let package = Package(
    name: "BrewMDMLinuxAgent",
    dependencies: [
        .package(
            url: "https://github.com/brewmdm/protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "v0.1.15"
        ),
    ]
)
