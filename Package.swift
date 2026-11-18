// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SSHMon",
    platforms: [.macOS(.v15), .iOS(.v17), .watchOS(.v10)],
    products: [
        .library(name: "SSHMonCore", targets: ["SSHMonCore"]),
        .library(name: "SSHMonShared", targets: ["SSHMonShared"]),
        .library(name: "SSHMonPersistence", targets: ["SSHMonPersistence"]),
        .executable(name: "SSHMonApp", targets: ["SSHMonApp"]),
        .executable(name: "SSHMonAskpass", targets: ["SSHMonAskpass"])
    ],
    dependencies: [.package(path: "Vendor/SwiftTerm")],
    targets: [
        .target(name: "SSHMonCore"),
        .target(name: "SSHMonShared"),
        .target(name: "SSHMonPersistence", dependencies: ["SSHMonShared"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "SSHMonApp", dependencies: ["SSHMonCore", "SSHMonShared", "SSHMonPersistence", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "SSHMonAskpass", dependencies: ["SSHMonCore"]),
        .testTarget(name: "SSHMonCoreTests", dependencies: ["SSHMonCore"]),
        .testTarget(name: "SSHMonAppTests", dependencies: ["SSHMonApp", "SSHMonCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "SSHMonSharedTests", dependencies: ["SSHMonShared"]),
        .testTarget(name: "SSHMonPersistenceTests", dependencies: ["SSHMonPersistence", "SSHMonShared"])
    ]
)
