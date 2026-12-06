// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bucketeer",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "BucketeerCore", targets: ["BucketeerCore"]),
        .library(name: "BucketeerAccounts", targets: ["BucketeerAccounts"]),
        .library(name: "BucketeerSSH", targets: ["BucketeerSSH"]),
        .library(name: "BucketeerTransfer", targets: ["BucketeerTransfer"]),
        .executable(name: "Bucketeer", targets: ["BucketeerApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.0"),
        // swift-nio-ssh 0.15.3 vendored with the external-signer patch (SSH agent, RSA), see Vendor/VENDORED.md.
        .package(path: "Vendor/swift-nio-ssh"),
    ],
    targets: [
        .target(name: "BucketeerCore"),
        .target(name: "BucketeerAccounts", dependencies: ["BucketeerCore", "BucketeerSSH"]),
        .target(name: "BucketeerSSH", dependencies: [
            "BucketeerCore",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
        ]),
        .target(name: "BucketeerTransfer", dependencies: ["BucketeerCore"]),
        .executableTarget(name: "BucketeerApp", dependencies: ["BucketeerCore", "BucketeerAccounts", "BucketeerSSH", "BucketeerTransfer"]),
        .testTarget(name: "BucketeerCoreTests", dependencies: ["BucketeerCore"]),
        .testTarget(name: "BucketeerAccountsTests", dependencies: ["BucketeerAccounts", "BucketeerCore", "BucketeerSSH"]),
        .testTarget(name: "BucketeerSSHTests", dependencies: [
            "BucketeerSSH",
            "BucketeerCore",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
        ], exclude: ["Fixtures"]),
        .testTarget(name: "BucketeerTransferTests", dependencies: ["BucketeerTransfer", "BucketeerCore"]),
        .testTarget(name: "BucketeerAppTests", dependencies: ["BucketeerApp", "BucketeerTransfer", "BucketeerCore"]),
        .testTarget(name: "BucketeerIntegrationTests", dependencies: ["BucketeerCore", "BucketeerAccounts", "BucketeerTransfer"]),
    ]
)
