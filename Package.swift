// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ServerMonitor",
    platforms: [.macOS(.v15), .watchOS(.v10)],
    products: [
        .library(name: "ServerMonitorCore", targets: ["ServerMonitorCore"]),
        .library(name: "ServerMonitorShared", targets: ["ServerMonitorShared"]),
        .library(name: "ServerMonitorPersistence", targets: ["ServerMonitorPersistence"]),
        .executable(name: "ServerMonitorApp", targets: ["ServerMonitorApp"]),
        .executable(name: "ServerMonitorAskpass", targets: ["ServerMonitorAskpass"])
    ],
    dependencies: [.package(path: "Vendor/SwiftTerm")],
    targets: [
        .target(name: "ServerMonitorCore"),
        .target(name: "ServerMonitorShared"),
        .target(name: "ServerMonitorPersistence", dependencies: ["ServerMonitorShared"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "ServerMonitorApp", dependencies: ["ServerMonitorCore", "ServerMonitorShared", "ServerMonitorPersistence", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "ServerMonitorAskpass", dependencies: ["ServerMonitorCore"]),
        .testTarget(name: "ServerMonitorCoreTests", dependencies: ["ServerMonitorCore"]),
        .testTarget(name: "ServerMonitorAppTests", dependencies: ["ServerMonitorApp", "ServerMonitorCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "ServerMonitorSharedTests", dependencies: ["ServerMonitorShared"]),
        .testTarget(name: "ServerMonitorPersistenceTests", dependencies: ["ServerMonitorPersistence", "ServerMonitorShared"])
    ]
)
