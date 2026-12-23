// swift-tools-version: 6.2

import PackageDescription

let protocolRevision = "750613f8d41bec6b3d9b46e67cb233260fa8bfe8"

let package = Package(
    name: "BrewMDMLinuxAgent",
    products: [
        .executable(name: "brewmdm", targets: ["BrewMDMLinuxCLI"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/m7kni/brewmdm-protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "CORE-TAG-PENDING"
        ),
    ],
    targets: [
        .target(
            name: "BrewMDMLinuxAgent",
            dependencies: [
                .product(name: "BrewMDMBuild", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMInventoryCore", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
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
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
    ]
)
