// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "hako",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.59.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.10.1"),
    ],
    targets: [
        // Host-side policy and parsing. Foundation only, so it builds and tests
        // in seconds and without the virtualization entitlement.
        .target(name: "HakoCore"),
        .executableTarget(
            name: "hako",
            dependencies: [
                "HakoCore",
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationOCI", package: "containerization"),
                .product(name: "ContainerizationOS", package: "containerization"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .testTarget(name: "HakoCoreTests", dependencies: ["HakoCore"]),
    ]
)
