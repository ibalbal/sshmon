// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSHMonKit",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15),
        .iOS(.v17),
        .watchOS(.v10)
    ],
    products: [
        .library(name: "SSHMonShared", targets: ["SSHMonShared"]),
        .library(name: "SSHMonPersistence", targets: ["SSHMonPersistence"]),
        .library(name: "SSHMonCore", targets: ["SSHMonCore"]),
        .library(name: "SSHMonSSHMac", targets: ["SSHMonSSHMac"]),
    ],
    targets: [
        .target(
            name: "SSHMonShared"
        ),
        .target(
            name: "SSHMonPersistence",
            dependencies: ["SSHMonShared"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "SSHMonCore",
            dependencies: ["SSHMonShared"]
        ),
        .target(
            name: "SSHMonSSHMac",
            dependencies: ["SSHMonCore", "SSHMonShared"]
        ),
        .testTarget(
            name: "SSHMonSharedTests",
            dependencies: ["SSHMonShared"]
        ),
        .testTarget(
            name: "SSHMonPersistenceTests",
            dependencies: ["SSHMonPersistence", "SSHMonShared"]
        ),
        .testTarget(
            name: "SSHMonCoreTests",
            dependencies: ["SSHMonCore"]
        ),
        .testTarget(
            name: "SSHMonSSHMacTests",
            dependencies: ["SSHMonSSHMac", "SSHMonCore"]
        ),
    ]
)
