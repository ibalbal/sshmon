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
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 1, isAlternateScreen: false), .newLines(label: "1"))
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 999, isAlternateScreen: false), .newLines(label: "999"))
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 1_000, isAlternateScreen: false), .newLines(label: "999+"))
    }

    func testAlternateScreenNeverShowsHistoryHint() {
        XCTAssertEqual(JumpToLatestHint(isUserScrolling: true, unseenLinesBelow: 128, isAlternateScreen: true), .hidden)
        XCTAssertFalse(JumpToLatestFixture.initial(for: .alternateScreen).hint.isVisible)
    }

    func testJumpClearsCountAndHidesHint() {
        var fixture = JumpToLatestFixture.initial(for: .newOutput)
        XCTAssertEqual(fixture.hint, .newLines(label: "128"))
        fixture.jumpToLatest()
        XCTAssertEqual(fixture.hint, .hidden)
        XCTAssertEqual(fixture.unseenLinesBelow, 0)
    }

    func testCopy() {
        let copy = JumpToLatestCopy(locale: zh)
        XCTAssertEqual(copy.jumpToLatest, "回到最新")
        XCTAssertEqual(copy.newLines("128"), "128 行新输出")
        XCTAssertEqual(copy.scrollOnInputTitle, "打字时回到底部")
        XCTAssertEqual(JumpToLatestCopy(locale: Locale(identifier: "en")).newLines("999+"), "999+ New Lines")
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
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: bounds), name)
        host.cacheDisplay(in: bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage, name)
        XCTAssertEqual(image.width, Int(canvas.width), name)
        XCTAssertEqual(image.height, Int(canvas.height), name)
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), name)
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer), name)
        XCTAssertGreaterThan(data.length, 3_072, "\(name) looks blank")
        return data as Data
    }
}
