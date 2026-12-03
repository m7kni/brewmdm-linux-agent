// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "c2b189e0bfdf7d9f129c481adb8aec3bf866f651"

let package = Package(
    name: "BrewMDMLinuxAgent",
    products: [
        .executable(name: "brewmdm", targets: ["BrewMDMLinuxCLI"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/brewmdm/protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "v0.1.20"
        ),
    ],
    targets: [
        .target(
            name: "BrewMDMLinuxAgent",
            dependencies: [
                .product(name: "BrewMDMBuild", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMInventoryCore", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
        .executableTarget(
            name: "BrewMDMLinuxCLI",
            dependencies: ["BrewMDMLinuxAgent"]
        ),
        .testTarget(
            name: "BrewMDMLinuxAgentTests",
            dependencies: [
                "BrewMDMLinuxAgent",
                .product(name: "BrewMDMProtocol", package: "protocol"),
            ]
        ),
    ]
)
