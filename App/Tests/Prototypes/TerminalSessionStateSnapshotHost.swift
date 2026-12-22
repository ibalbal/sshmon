import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
private enum TerminalSessionStateSnapshots {
    enum Failure: Error {
        case invalidImage(String)
        case identicalVariants(String)
        case noWindow
    }

    private struct Variant {
        let name: String
        let colors: ColorScheme
        let size: DynamicTypeSize
    }

    #if os(iOS)
    private static var platform: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    }

    private static var platformStyle: TerminalSessionStatePlatformStyle {
        UIDevice.current.userInterfaceIdiom == .pad ? .iPadSplit : .iPhone
    }

    private static let largeSize: DynamicTypeSize = .accessibility1
    #else
    private static let platform = "macos"
    private static let platformStyle: TerminalSessionStatePlatformStyle = .macOS
    private static let largeSize: DynamicTypeSize = .accessibility2
    #endif

    static func export(to output: URL) async throws {
        try TerminalSessionStatePrototype.validateFixtures()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let variants = [
            Variant(name: "light-default", colors: .light, size: .large),
            Variant(name: "dark-default", colors: .dark, size: .large),
            Variant(name: "light-large", colors: .light, size: largeSize),
            Variant(name: "dark-large", colors: .dark, size: largeSize),
        ]
        for scene in TerminalSessionStateScene.allCases {
            var renders: Set<Data> = []
            for variant in variants {
                let name = "\(platform)-\(scene.rawValue)-\(variant.name).png"
                let image = try await capture(scene, variant: variant)
                let png = try encode(image, name: name)
                guard renders.insert(png).inserted else { throw Failure.identicalVariants(name) }
                try write(png, image: image, name: name, to: output)
                #if os(iOS)
                let needsScrollCapture = (platform == "iphone" && (scene == .states || scene == .lifecycle) && variant.size.isAccessibilitySize)
                    || (platform == "ipad" && (scene == .states || scene == .lifecycle))
                if needsScrollCapture {
                    let scrolledName = "\(platform)-\(scene.rawValue)-scroll-\(variant.name).png"
                    let scrolledImage = try await capture(scene, variant: variant, startsAtEnd: true)
                    let scrolledPNG = try encode(scrolledImage, name: scrolledName)
                    if scrolledPNG != png {
                        try write(scrolledPNG, image: scrolledImage, name: scrolledName, to: output)
                    }
                }
                #endif
            }
        }
    }

    private static func write(_ png: Data, image: CGImage, name: String, to output: URL) throws {
        try png.write(to: output.appendingPathComponent(name), options: .atomic)
        print("\(name) \(image.width)×\(image.height) · \(png.count) bytes")
    }

    private static func fixture(
        _ scene: TerminalSessionStateScene,
        variant: Variant,
        startsAtEnd: Bool = false
    ) -> some View {
        TerminalSessionStatePrototype(
            scene: scene,
            platformStyle: platformStyle,
            rendersDetailContent: scene == .details,
            startsAtEnd: startsAtEnd
        )
        .environment(\.colorScheme, variant.colors)
        .environment(\.dynamicTypeSize, variant.size)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
    }

    private static func capture(
        _ scene: TerminalSessionStateScene,
        variant: Variant,
        startsAtEnd: Bool = false
    ) async throws -> CGImage {
        #if os(iOS)
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw Failure.noWindow
        }
        let snapshotWindow = UIWindow(windowScene: windowScene)
        let bounds = windowScene.coordinateSpace.bounds
        snapshotWindow.frame = bounds
        snapshotWindow.overrideUserInterfaceStyle = variant.colors == .dark ? .dark : .light
        let baseScene: TerminalSessionStateScene = scene == .details ? .terminal : scene
        let host = UIHostingController(rootView: fixture(baseScene, variant: variant, startsAtEnd: startsAtEnd))
        host.view.backgroundColor = .systemGroupedBackground
        snapshotWindow.rootViewController = host
        snapshotWindow.makeKeyAndVisible()
        defer { snapshotWindow.isHidden = true }
        snapshotWindow.layoutIfNeeded()
        await TerminalSessionStateDisplayCommit.wait()

        if scene == .details {
            let detailView = TerminalSessionStateCheckpointDetailView(
                sessionName: "prod-db 2",
                status: .failedCapacity(lastSavedTime: "14:32", usedLabel: "64 MB / 64 MB"),
                showPolicyComparison: true,
                retryAction: {},
                closeAction: {}
            )
            .environment(\.colorScheme, variant.colors)
            .environment(\.dynamicTypeSize, variant.size)
            .environment(\.locale, Locale(identifier: "zh-Hans"))

            let sheet = UIHostingController(rootView: detailView)
            sheet.view.backgroundColor = .systemGroupedBackground
            if UIDevice.current.userInterfaceIdiom == .pad {
                sheet.modalPresentationStyle = .formSheet
                sheet.preferredContentSize = CGSize(width: 560, height: variant.size.isAccessibilitySize ? 880 : 760)
            } else {
                sheet.modalPresentationStyle = .pageSheet
                sheet.sheetPresentationController?.detents = [.medium(), .large()]
                sheet.sheetPresentationController?.selectedDetentIdentifier = .large
                sheet.sheetPresentationController?.prefersGrabberVisible = true
            }
            await withCheckedContinuation { completion in
                host.present(sheet, animated: false) { completion.resume() }
            }
            await TerminalSessionStateDisplayCommit.wait()
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let captured = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            snapshotWindow.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let image = captured.cgImage,
              image.width == Int(bounds.width * format.scale),
              image.height == Int(bounds.height * format.scale) else {
            throw Failure.invalidImage(scene.rawValue)
        }
        return image
        #else
        _ = NSApplication.shared
        let isLarge = variant.size.isAccessibilitySize
        let size: CGSize = switch scene {
        case .details:
            CGSize(width: isLarge ? 470 : 430, height: isLarge ? 840 : 650)
        case .states:
            CGSize(width: isLarge ? 940 : 880, height: isLarge ? 2140 : 1480)
        case .lifecycle:
            CGSize(width: isLarge ? 940 : 880, height: isLarge ? 1240 : 880)
        case .terminal:
            CGSize(width: 980, height: isLarge ? 700 : 620)
        }
        let bounds = CGRect(origin: .zero, size: size)
        let content = fixture(scene, variant: variant)
            .frame(width: size.width, height: size.height)
            .environment(\.controlActiveState, .key)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: variant.colors == .dark ? .darkAqua : .aqua)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw Failure.invalidImage(scene.rawValue)
        }
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              image.width == Int(size.width),
              image.height == Int(size.height) else {
            throw Failure.invalidImage(scene.rawValue)
        }
        return image
        #endif
    }

    private static func encode(_ image: CGImage, name: String) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.invalidImage(name)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), data.length > 3_072 else {
            throw Failure.invalidImage(name)
        }
        return data as Data
    }
}

#if os(iOS)
@MainActor
private final class TerminalSessionStateDisplayCommit {
    private let completion: CheckedContinuation<Void, Never>
    private var previousFrame: CFTimeInterval?

    private init(_ completion: CheckedContinuation<Void, Never>) {
        self.completion = completion
    }

    static func wait() async {
        await withCheckedContinuation { completion in
            let target = TerminalSessionStateDisplayCommit(completion)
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
private struct TerminalSessionStateSnapshotApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                let output = URL.documentsDirectory.appendingPathComponent("terminal-session-state")
                do {
                    try await TerminalSessionStateSnapshots.export(to: output)
                    try Data().write(to: output.appendingPathComponent("complete"), options: .atomic)
                    exit(EXIT_SUCCESS)
                } catch {
                    let message = "iOS/iPadOS session state snapshot failed: \(error)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }
}
#else
@main
private enum TerminalSessionStateSnapshotCLI {
    static func main() async throws {
        guard let path = CommandLine.arguments.dropFirst().first else { throw CocoaError(.fileNoSuchFile) }
        try await TerminalSessionStateSnapshots.export(to: URL(fileURLWithPath: path, isDirectory: true))
    }
}
#endif
