// swift-tools-version: 6.2

import PackageDescription

let protocolRevision = "6db5c3cda055ebb513e7e8233df8672ff34fd1dc"

let package = Package(
    name: "BrewMDMLinuxAgent",
    products: [
        .executable(name: "brewmdm", targets: ["BrewMDMLinuxCLI"]),
        .executable(name: "brewmdm-agent", targets: ["BrewMDMLinuxDaemonCLI"]),
        .executable(name: "brewmdm-signer", targets: ["BrewMDMLinuxSignerCLI"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/m7kni/brewmdm-protocol.git",
            revision: protocolRevision
        ),
        .package(
            url: "https://github.com/m7kni/brewmdm-agent-core.git",
            revision: "v0.1.43"
        ),
        // The protocol's own range, so that there is one copy. Package.resolved holds the release.
        .package(url: "https://github.com/apple/swift-crypto.git", "5.4.0"..<"6.0.0"),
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
            dependencies: ["BrewMDMLinuxAgent", "BrewMDMLinuxEnrolment"]
        ),
        .target(
            name: "BrewMDMLinuxEnrolment",
            dependencies: [
                "BrewMDMLinuxSigner",
                "CBrewMDMLinuxSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "BrewMDMDeviceProof", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMDeviceReporting", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMEnrollmentCore", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .target(
            name: "BrewMDMLinuxEnrolmentHTTP",
            dependencies: [
                "BrewMDMLinuxEnrolment",
                .product(name: "BrewMDMDeviceProof", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMDeviceReporting", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMEnrollmentCore", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .executableTarget(
            name: "BrewMDMLinuxDaemonCLI",
            dependencies: [
                "BrewMDMLinuxEnrolment",
                "BrewMDMLinuxEnrolmentHTTP",
                .product(name: "BrewMDMEnrollmentCore", package: "brewmdm-agent-core"),
            ]
        ),
        .target(name: "CBrewMDMLinuxSystem"),
        .target(
            name: "BrewMDMLinuxSigner",
            dependencies: [
                "CBrewMDMLinuxSystem",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(
            name: "BrewMDMLinuxSignerCLI",
            dependencies: ["BrewMDMLinuxSigner"]
        ),
        .testTarget(
            name: "BrewMDMLinuxAgentTests",
            dependencies: [
                "BrewMDMLinuxAgent",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
            ]
        ),
        .testTarget(
            name: "BrewMDMLinuxEnrolmentTests",
            dependencies: [
                "BrewMDMLinuxAgent",
                "BrewMDMLinuxEnrolment",
                "BrewMDMLinuxEnrolmentHTTP",
                "BrewMDMLinuxSigner",
                "CBrewMDMLinuxSystem",
                .product(name: "BrewMDMDeviceProof", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMDeviceReporting", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMEnrollmentCore", package: "brewmdm-agent-core"),
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .testTarget(
            name: "BrewMDMLinuxSignerTests",
            dependencies: [
                "BrewMDMLinuxSigner",
                "CBrewMDMLinuxSystem",
                .product(name: "BrewMDMProtocol", package: "brewmdm-protocol"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
    ]
)
