// swift-tools-version: 5.9
import PackageDescription

// Library-only distribution of upstream SwiftTerm v1.13.0. The upstream sample
// programs, benchmarks and documentation plugins are intentionally not required.
let package = Package(
    name: "SwiftTerm",
    platforms: [.macOS("15.0"), .iOS(.v17)],
    products: [.library(name: "SwiftTerm", targets: ["SwiftTerm"])],
    targets: [
        .target(
            name: "SwiftTerm",
            path: ".",
            exclude: ["UPSTREAM.md", "Tests"],
            resources: [
                .process("Sources/SwiftTerm/Apple/Metal/Shaders.metal"),
                .copy("LICENSE")
            ]
        ),
        .testTarget(
            name: "SwiftTermTests",
            dependencies: ["SwiftTerm"],
            path: "Tests/SwiftTermTests"
        )
    ],
    swiftLanguageVersions: [.v5]
)
