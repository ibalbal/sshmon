import AppKit
import SwiftUI

@main
private enum AirTTYLocalFolderAuthorizationSnapshotHost {
    private enum ExportError: Error {
        case missingOutputDirectory
        case blankRender(String)
        case duplicateRender(String)
    }

    private static let size = CGSize(width: 820, height: 500)
    private static let variants: [(String, ColorScheme, DynamicTypeSize)] = [
        ("light-default", .light, .large),
        ("dark-default", .dark, .large),
        ("light-large", .light, .accessibility2),
        ("dark-large", .dark, .accessibility2),
    ]

    @MainActor
    static func main() throws {
        guard let outputPath = CommandLine.arguments.dropFirst().first else {
            throw ExportError.missingOutputDirectory
        }
        _ = NSApplication.shared
        let output = URL(filePath: outputPath, directoryHint: .isDirectory)
        for scene in AirTTYLocalFolderAuthorizationPrototype.Scene.allCases {
            let folder = output.appending(path: scene.rawValue, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var screenshots: Set<Data> = []
            for (name, scheme, type) in variants {
                let png = try render(scene, scheme: scheme, type: type)
                guard screenshots.insert(png).inserted else {
                    throw ExportError.duplicateRender("\(scene.rawValue)/\(name)")
                }
                try png.write(to: folder.appending(path: "macos-\(name).png"), options: .atomic)
                print("\(scene.rawValue)/macos-\(name).png \(Int(size.width))x\(Int(size.height))")
            }
        }
    }

    @MainActor
    private static func render(
        _ scene: AirTTYLocalFolderAuthorizationPrototype.Scene,
        scheme: ColorScheme,
        type: DynamicTypeSize
    ) throws -> Data {
        let content = AirTTYLocalFolderAuthorizationPrototype(scene: scene)
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, type)
            .environment(\.controlActiveState, .key)
        let bounds = CGRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw ExportError.blankRender(scene.rawValue)
        }
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]), png.count > 2_048 else {
            throw ExportError.blankRender(scene.rawValue)
        }
        return png
    }
}
