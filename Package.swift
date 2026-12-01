// swift-tools-version: 6.1

import PackageDescription

let protocolRevision = "5d115c5d38a3296ca2517bf48610fb8021d3cded"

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
            revision: "v0.1.16"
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
