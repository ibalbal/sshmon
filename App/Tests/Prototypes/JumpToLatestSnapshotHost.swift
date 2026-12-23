import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Standalone iPhone simulator host for the P2-07 prototype stills.
// Built and launched by App/Tests/Prototypes/JumpToLatestExportSnapshots.sh.

@MainActor
private enum JumpToLatestSnapshots {
    enum Failure: Error {
        case noWindow
        case invalidImage(String)
        case identicalVariants(String)
    }

    static func export(to output: URL) async throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let variants: [(name: String, scheme: ColorScheme, size: DynamicTypeSize)] = [
            ("light-default", .light, .large),
            ("dark-default", .dark, .large),
            ("light-large", .light, .accessibility1),
            ("dark-large", .dark, .accessibility1),
        ]
        for scene in JumpToLatestScene.allCases {
            var renders: Set<Data> = []
            for variant in variants {
                let name = "iphone-\(scene.rawValue)-\(variant.name).png"
                let png = try await capture(scene, scheme: variant.scheme, size: variant.size, name: name)
                guard renders.insert(png).inserted else { throw Failure.identicalVariants(name) }
                try png.write(to: output.appendingPathComponent(name), options: .atomic)
                print("\(name) · \(png.count) bytes")
            }
        }
    }

    private static func capture(_ scene: JumpToLatestScene, scheme: ColorScheme, size: DynamicTypeSize, name: String) async throws -> Data {
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw Failure.noWindow
        }
        let window = UIWindow(windowScene: windowScene)
        let bounds = windowScene.coordinateSpace.bounds
        window.frame = bounds
        window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let root = JumpToLatestPrototype(scene: scene, platformStyle: .iPhone)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, size)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .systemGroupedBackground
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        await DisplayCommit.wait()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let captured = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let image = captured.cgImage,
              image.width == Int(bounds.width * format.scale),
              image.height == Int(bounds.height * format.scale) else {
            throw Failure.invalidImage(name)
        }
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.invalidImage(name)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), data.length > 3_072 else { throw Failure.invalidImage(name) }
        return data as Data
    }
}

/// Resumes after two distinct display frames, so the hosted SwiftUI tree has committed.
@MainActor
private final class DisplayCommit {
    private let completion: CheckedContinuation<Void, Never>
    private var previousFrame: CFTimeInterval?

    private init(_ completion: CheckedContinuation<Void, Never>) {
        self.completion = completion
    }

    static func wait() async {
        await withCheckedContinuation { completion in
            let target = DisplayCommit(completion)
            CADisplayLink(target: target, selector: #selector(frame(_:))).add(to: .main, forMode: .common)
        }
    }

    @objc private func frame(_ display: CADisplayLink) {
        guard let previousFrame, previousFrame != display.timestamp else {
            previousFrame = display.timestamp
            return
        }
        display.invalidate()
        completion.resume()
    }
}

@main
private struct JumpToLatestSnapshotApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                let output = URL.documentsDirectory.appendingPathComponent("jump-to-latest")
                do {
                    try await JumpToLatestSnapshots.export(to: output)
                    try Data().write(to: output.appendingPathComponent("complete"), options: .atomic)
                    exit(EXIT_SUCCESS)
                } catch {
                    FileHandle.standardError.write(Data("iPhone jump-to-latest snapshot failed: \(error)\n".utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }
}
