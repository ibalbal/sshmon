import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import SSHMonApp

/// P2-07 prototype checks and macOS snapshot export.
/// PNGs are written only when `TEST_RUNNER_AIRTTY_JUMP_TO_LATEST_PROTOTYPES=/abs/dir` is passed;
/// otherwise every still is still rendered and validated.
@MainActor
final class JumpToLatestPrototypeTests: XCTestCase {
    private let zh = Locale(identifier: "zh-Hans")

    func testHintFollowsScrollStateOnly() {
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: false, unseenLinesBelow: 0, isAlternateScreen: false), .hidden)
        // Following the bottom never shows a hint, even if a stale count arrives.
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: false, unseenLinesBelow: 40, isAlternateScreen: false), .hidden)
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 0, isAlternateScreen: false), .quiet)
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 1, isAlternateScreen: false), .newLines(count: 1, capped: false))
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 999, isAlternateScreen: false), .newLines(count: 999, capped: false))
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 1_000, isAlternateScreen: false), .newLines(count: 1_000, capped: true))
    }

    func testAlternateScreenNeverShowsHistoryHint() {
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 128, isAlternateScreen: true), .hidden)
        XCTAssertFalse(JumpToLatestFixture.initial(for: .alternateScreen).hint.isVisible)
    }

    func testJumpClearsCountAndHidesHint() {
        var fixture = JumpToLatestFixture.initial(for: .newOutput)
        XCTAssertEqual(fixture.hint, .newLines(count: 128, capped: false))
        fixture.jumpToLatest()
        XCTAssertEqual(fixture.hint, .hidden)
        XCTAssertEqual(fixture.unseenLinesBelow, 0)
    }

    func testCopy() throws {
        // The lproj is the catalog Text reads. Plural category follows `locale`, not the process language.
        let zh = try languageBundle("zh-Hans")
        let en = try languageBundle("en")
        let zhLocale = Locale(identifier: "zh-Hans")
        let enLocale = Locale(identifier: "en")
        let one = 1
        let many = 128
        XCTAssertEqual(String(localized: "回到最新", bundle: zh, locale: zhLocale), "回到最新")
        XCTAssertEqual(String(localized: "\(one) 行新输出", bundle: zh, locale: zhLocale), "1 行新输出")
        XCTAssertEqual(String(localized: "\(many) 行新输出", bundle: zh, locale: zhLocale), "128 行新输出")
        XCTAssertEqual(String(localized: "999+ 行新输出", bundle: zh, locale: zhLocale), "999+ 行新输出")
        XCTAssertEqual(String(localized: "打字时回到底部", bundle: zh, locale: zhLocale), "打字时回到底部")
        XCTAssertEqual(String(localized: "关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。", bundle: zh, locale: zhLocale), "关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。")
        XCTAssertEqual(String(localized: "回到最新", bundle: en, locale: enLocale), "Jump to Latest")
        XCTAssertEqual(String(localized: "\(one) 行新输出", bundle: en, locale: enLocale), "1 New Line")
        XCTAssertEqual(String(localized: "\(many) 行新输出", bundle: en, locale: enLocale), "128 New Lines")
        XCTAssertEqual(String(localized: "999+ 行新输出", bundle: en, locale: enLocale), "999+ New Lines")
        XCTAssertEqual(String(localized: "关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。", bundle: en, locale: enLocale), "When off, input won’t move the view while you read history; use Jump to Latest to return.")
    }

    private func languageBundle(_ code: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj"), code)
        return try XCTUnwrap(Bundle(path: path), code)
    }

    func testExportMacSnapshots() throws {
        _ = NSApplication.shared
        let output = ProcessInfo.processInfo.environment["AIRTTY_JUMP_TO_LATEST_PROTOTYPES"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        if let output {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        }
        let variants: [(name: String, scheme: ColorScheme, size: DynamicTypeSize)] = [
            ("light-default", .light, .large),
            ("dark-default", .dark, .large),
            ("light-large", .light, .accessibility2),
            ("dark-large", .dark, .accessibility2),
        ]
        var written = 0
        for scene in JumpToLatestScene.allCases {
            var renders: Set<Data> = []
            for variant in variants {
                let name = "macos-\(scene.rawValue)-\(variant.name).png"
                let png = try render(scene, scheme: variant.scheme, size: variant.size, name: name)
                XCTAssertTrue(renders.insert(png).inserted, "\(name) is identical to another variant")
                if let output {
                    try png.write(to: output.appendingPathComponent(name), options: .atomic)
                    written += 1
                }
            }
        }
        if output != nil {
            XCTAssertEqual(written, JumpToLatestScene.allCases.count * variants.count)
        }
    }

    private func render(_ scene: JumpToLatestScene, scheme: ColorScheme, size: DynamicTypeSize, name: String) throws -> Data {
        let canvas = CGSize(width: 980, height: size.isAccessibilitySize ? 700 : 620)
        let bounds = CGRect(origin: .zero, size: canvas)
        let content = JumpToLatestPrototype(scene: scene, platformStyle: .macOS)
            .frame(width: canvas.width, height: canvas.height)
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, size)
            .environment(\.locale, zh)
            .environment(\.controlActiveState, .key)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        let pixelWidth = Int(canvas.width)
        let pixelHeight = Int(canvas.height)
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ),
            name
        )
        bitmap.size = canvas
        host.cacheDisplay(in: bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage, name)
        XCTAssertEqual(bitmap.size, canvas, name)
        XCTAssertEqual(image.width, pixelWidth, name)
        XCTAssertEqual(image.height, pixelHeight, name)
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), name)
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer), name)
        XCTAssertGreaterThan(data.length, 3_072, "\(name) looks blank")
        return data as Data
    }
}
