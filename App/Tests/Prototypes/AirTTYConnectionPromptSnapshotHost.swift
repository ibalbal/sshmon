import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
private enum AirTTYConnectionPromptSnapshots {
    enum Failure: Error {
        case invalidLanguage
        case blankRender(String)
        case identicalVariants(String)
        case duplicateScene
    }

    private static let variants: [(String, ColorScheme, DynamicTypeSize)] = [
        ("light-default", .light, .large), ("dark-default", .dark, .large),
        ("light-large", .light, largeType), ("dark-large", .dark, largeType),
    ]

    static func language(from argument: String?) throws -> AirTTYPrototypeLanguage {
        guard let argument, let language = AirTTYPrototypeLanguage(rawValue: argument) else {
            throw Failure.invalidLanguage
        }
        return language
    }

    #if os(iOS)
    private static let platform = "iphone"
    private static let size = CGSize(width: 402, height: 852)
    private static let scale: CGFloat = 2
    private static let largeType: DynamicTypeSize = .accessibility1
    #else
    private static let platform = "macos"
    private static let size = CGSize(width: 990, height: 640)
    private static let scale: CGFloat = 1
    private static let largeType: DynamicTypeSize = .accessibility2
    #endif

    static func export(to output: URL, language: AirTTYPrototypeLanguage) async throws {
        let scenes = AirTTYConnectionPromptScene.snapshots
        guard Set(scenes.map(\.snapshotPath)).count == scenes.count else { throw Failure.duplicateScene }
        for scene in scenes {
            let directory = output.appendingPathComponent(scene.snapshotPath)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var renderedVariants: Set<Data> = []
            for (name, colors, textSize) in variants {
                let png = try await render(scene, language: language, colors: colors, textSize: textSize)
                guard renderedVariants.insert(png).inserted else {
                    throw Failure.identicalVariants("\(scene.snapshotPath) \(name)")
                }
                try png.write(to: directory.appendingPathComponent("\(platform)-\(name).png"), options: .atomic)
            }
        }
    }

    private static func render(
        _ scene: AirTTYConnectionPromptScene,
        language: AirTTYPrototypeLanguage,
        colors: ColorScheme,
        textSize: DynamicTypeSize
    ) async throws -> Data {
        let content = AirTTYConnectionPromptPrototype(scene: scene, language: language, rendersSnapshot: true)
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, colors)
            .environment(\.dynamicTypeSize, textSize)
        let png = NSMutableData()
        guard let image = await capture(content, colors: colors),
              image.width == Int(size.width * scale), image.height == Int(size.height * scale),
              let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.blankRender(scene.snapshotPath)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), png.length > 2_048 else {
            throw Failure.blankRender(scene.snapshotPath)
        }
        return png as Data
    }

    private static func capture(_ content: some View, colors: ColorScheme) async -> CGImage? {
        let bounds = CGRect(origin: .zero, size: size)
        #if os(iOS)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return nil
        }
        let window = UIWindow(windowScene: scene)
        window.frame = bounds
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        window.overrideUserInterfaceStyle = colors == .dark ? .dark : .light
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = bounds
        window.layoutIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await AirTTYPrototypeDisplayCommit.wait()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        defer { window.isHidden = true }
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            host.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }.cgImage
        #else
        _ = NSApplication.shared
        let host = NSHostingView(rootView: content.environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: colors == .dark ? .darkAqua : .aqua)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )
        guard let bitmap else { return nil }
        bitmap.size = size
        host.cacheDisplay(in: bounds, to: bitmap)
        return bitmap.cgImage
        #endif
    }
}

#if os(iOS)
@MainActor
private final class AirTTYPrototypeDisplayCommit {
    private let completion: CheckedContinuation<Void, Never>
    private var previousFrame: CFTimeInterval?

    private init(_ completion: CheckedContinuation<Void, Never>) {
        self.completion = completion
    }

    static func wait() async {
        await withCheckedContinuation { completion in
            let target = AirTTYPrototypeDisplayCommit(completion)
            let display = CADisplayLink(target: target, selector: #selector(frame(_:)))
            display.add(to: .main, forMode: .common)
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
private struct AirTTYConnectionPromptSnapshotApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                let output = URL.documentsDirectory.appendingPathComponent("connection-prompts")
                do {
                    let language = try AirTTYConnectionPromptSnapshots.language(
                        from: ProcessInfo.processInfo.environment["AIRTTY_LANGUAGE"]
                    )
                    try await AirTTYConnectionPromptSnapshots.export(to: output, language: language)
                    try Data().write(to: output.appendingPathComponent("complete"), options: .atomic)
                    exit(EXIT_SUCCESS)
                } catch {
                    let message = "iPhone snapshot export failed: \(error)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }
}
#else
@main
private enum AirTTYConnectionPromptSnapshotCLI {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard let path = arguments.dropFirst().first else { throw CocoaError(.fileNoSuchFile) }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let language = try AirTTYConnectionPromptSnapshots.language(from: arguments.dropFirst(2).first)
        try await AirTTYConnectionPromptSnapshots.export(to: output, language: language)
    }
}
#endif
