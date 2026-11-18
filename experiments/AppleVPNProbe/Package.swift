// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppleVPNProbe",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "AppleVPNProbe", targets: ["AppleVPNProbeApp"])],
    targets: [
        .target(name: "AppleVPNProbeCore"),
        .executableTarget(name: "AppleVPNProbeApp", dependencies: ["AppleVPNProbeCore"]),
        .testTarget(name: "AppleVPNProbeCoreTests", dependencies: ["AppleVPNProbeCore"])
    ]
)
