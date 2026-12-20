// swift-tools-version: 6.2

import PackageDescription

let protocolRevision = "b9f9628880ecf8cb997ad946cd8c864b3a9194be"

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
            revision: "v0.1.32"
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
