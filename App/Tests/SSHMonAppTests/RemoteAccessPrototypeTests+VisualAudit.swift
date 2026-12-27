import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import SSHMonApp

/// Visual contrast, HIG typography, measured SF Symbol clearance, live SwiftUI layout-anchor
/// hit-target & icon-text separation, real `393 × 852` `NSScrollView` AX2 scroll verification,
/// and 64-PNG export tests.
extension RemoteAccessPrototypeTests {
    // MARK: - 6. Full WCAG AA Contrast, HIG Typography, Rendered Hit Targets & Measured AX2 Clearance

    func testFullWCAGAAContrastHitTargetsAndAX2IconClearance() throws {
        let white = RemoteAccessRGBA(1, 1, 1)
        XCTAssertEqual(white.contrastRatio(against: RemoteAccessPalette.safeMintFillRGBA), 6.54, accuracy: 0.02)
        XCTAssertEqual(RemoteAccessPlatformStyle.macOS.minControlTarget, 28)
        XCTAssertEqual(RemoteAccessPlatformStyle.iPhone.minControlTarget, 44)

        // Exact Apple HIG typography specs (`typography.md › Specifications`)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .body, platform: .iPhone, dynamicTypeSize: .large), 17)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .caption2, platform: .iPhone, dynamicTypeSize: .large), 11)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .body, platform: .iPhone, dynamicTypeSize: .accessibility2), 33)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .subheadline, platform: .iPhone, dynamicTypeSize: .accessibility2), 30)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .footnote, platform: .iPhone, dynamicTypeSize: .accessibility2), 27)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .body, platform: .macOS, dynamicTypeSize: .large), 13)
        XCTAssertEqual(RemoteAccessTypographySpec.pointSize(for: .footnote, platform: .macOS, dynamicTypeSize: .large), 10)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let card = RemoteAccessPalette.cardRGBA(scheme), well = RemoteAccessPalette.insetWellRGBA(scheme)
            let menu = RemoteAccessPalette.menuBarRGBA(scheme), term = RemoteAccessPalette.terminalCanvasRGBA(scheme)
            let primary = RemoteAccessPalette.primaryInkRGBA(scheme), secondary = RemoteAccessPalette.secondaryInkRGBA(scheme)
            let tertiary = RemoteAccessPalette.tertiaryInkRGBA(scheme), alpha = RemoteAccessPalette.softTintAlpha(scheme)

            for (label, fg, bg) in [
                ("pri/card", primary, card), ("pri/well", primary, well), ("pri/menu", primary, menu), ("pri/term", primary, term),
                ("sec/card", secondary, card), ("sec/well", secondary, well), ("sec/menu", secondary, menu), ("sec/term", secondary, term),
                ("ter/card", tertiary, card), ("ter/well", tertiary, well), ("ter/term", tertiary, term),
                ("sm/term", RemoteAccessPalette.safeMintRGBA(scheme), term),
                ("actionFill", white, RemoteAccessPalette.actionFillRGBA), ("safeMintFill", white, RemoteAccessPalette.safeMintFillRGBA),
                ("destructiveFill", white, RemoteAccessPalette.destructiveFillRGBA(scheme)),
            ] { XCTAssertGreaterThanOrEqual(fg.contrastRatio(against: bg), 4.5, "\(scheme) \(label)") }

            for (label, fg) in [
                ("needsYou", RemoteAccessPalette.needsYouRGBA(scheme)), ("safeMint", RemoteAccessPalette.safeMintRGBA(scheme)),
                ("warningAmber", RemoteAccessPalette.warningAmberRGBA(scheme)), ("destructiveCoral", RemoteAccessPalette.destructiveCoralRGBA(scheme)),
                ("privacyIndigo", RemoteAccessPalette.privacyIndigoRGBA(scheme)), ("actionText", RemoteAccessPalette.actionTextRGBA(scheme)),
                ("secondaryInk", secondary),
            ] {
                XCTAssertGreaterThanOrEqual(fg.contrastRatio(against: card), 4.5, "\(scheme) \(label)/card")
                XCTAssertGreaterThanOrEqual(fg.contrastRatio(against: well), 4.5, "\(scheme) \(label)/well")
                let onCardTint = fg.withAlpha(alpha).over(card), onWellTint = fg.withAlpha(alpha).over(well)
                XCTAssertGreaterThanOrEqual(fg.contrastRatio(against: onCardTint), 4.5, "\(scheme) \(label)/cardTint")
                XCTAssertGreaterThanOrEqual(fg.contrastRatio(against: onWellTint), 4.5, "\(scheme) \(label)/wellTint")
                XCTAssertGreaterThanOrEqual(primary.contrastRatio(against: onCardTint), 4.5, "\(scheme) pri/\(label)-cardTint")
                XCTAssertGreaterThanOrEqual(primary.contrastRatio(against: onWellTint), 4.5, "\(scheme) pri/\(label)-wellTint")
            }
            XCTAssertGreaterThanOrEqual(secondary.contrastRatio(against: RemoteAccessPalette.needsYouRGBA(scheme).withAlpha(alpha).over(card)), 4.5)
        }

        // Measure actual rendered SF Symbol width at iOS AX2 30pt and assert positive clearance inside 53pt iconColumnWidth.
        let ax2Col = RemoteAccessTypographySpec.iconColumnWidth(for: .subheadline, platform: .iPhone, dynamicTypeSize: .accessibility2)
        XCTAssertEqual(ax2Col, 53)
        for cap in RemoteAccessPrototypeCapability.allCases {
            let iconHost = NSHostingView(rootView: Image(systemName: cap.symbolName).remoteAccessFont(.subheadline, weight: .semibold, platform: .iPhone).environment(\.dynamicTypeSize, .accessibility2))
            iconHost.layoutSubtreeIfNeeded()
            XCTAssertGreaterThanOrEqual(ax2Col, iconHost.fittingSize.width + 4.0, "AX2 icon \(cap.symbolName) (\(iconHost.fittingSize.width)pt) overlaps \(ax2Col)pt column")
        }

        // Measure ACTUAL rendered macOS menu-bar active pill hit height (>= 28pt) and iPhone Cancel button (>= 44pt) via SwiftUI layout frames!
        _ = NSApplication.shared
        let enCopy = RemoteAccessPrototypeCopy(locale: .en)
        let menuFrames = FrameBox()
        let (menuWin, _) = try makeHostedWindow(
            RemoteAccessMenuBarRosterView(state: RemoteAccessMenuBarRosterState(clock: .fixed(baseNow)), platform: .macOS, copy: enCopy)
                .onPreferenceChange(RemoteAccessLayoutFramesPreferenceKey.self) { menuFrames.frames = $0 }
                .frame(width: 1080, height: 720).environment(\.colorScheme, .dark).environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 1080, height: 720)
        )
        let pillFrame = try XCTUnwrap(menuFrames.frames[.menuBarActivePill], "Menu-bar pill layout frame missing")
        XCTAssertGreaterThanOrEqual(pillFrame.height, 28.0, "Rendered menu-bar pill hit height \(pillFrame.height)pt < 28pt")
        _ = menuWin

        let phoneFrames = FrameBox()
        let (phoneWin, _) = try makeHostedWindow(
            RemoteAccessClientPendingConfirmationView(
                state: RemoteAccessClientPendingRequestState(request: .ownDevice(createdAtAnchor: baseNow), clock: .fixed(baseNow)),
                platform: .iPhone, copy: enCopy
            )
            .onPreferenceChange(RemoteAccessLayoutFramesPreferenceKey.self) { phoneFrames.frames = $0 }
            .frame(width: 393, height: 852).environment(\.colorScheme, .light).environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 393, height: 852)
        )
        let cancelFrame = try XCTUnwrap(phoneFrames.frames[.clientCancelButton], "iPhone Cancel button layout frame missing")
        XCTAssertGreaterThanOrEqual(cancelFrame.height, 44.0, "Rendered iPhone Cancel button height \(cancelFrame.height)pt < 44pt")
        _ = phoneWin
    }

    // MARK: - 7. Deterministic Snapshots, Non-Confounded D10 & Real 393x852 NSScrollView AX2 Scroll Audit

    func testExportRemoteAccessSnapshotsAndVisualInvariants() throws {
        _ = NSApplication.shared
        let output = ProcessInfo.processInfo.environment["AIRTTY_REMOTE_ACCESS_PROTOTYPES"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }

        let variants: [(name: String, scheme: ColorScheme, size: DynamicTypeSize)] = [
            ("light-default", .light, .large), ("dark-default", .dark, .large),
            ("light-large", .light, .accessibility2), ("dark-large", .dark, .accessibility2),
        ]
        var written = 0
        for platform in RemoteAccessPlatformStyle.allCases {
            for scene in RemoteAccessPrototypeScene.allCases {
                var distinct: Set<Data> = []
                for variant in variants {
                    let file = "\(platform.filePrefix)-\(scene.rawValue)-\(variant.name).png"
                    let (png, _) = try renderBitmapAndPNG(
                        view: RemoteAccessPrototypeRoot(scene: scene, platform: platform, locale: .zhHans, clock: .fixed(baseNow)),
                        canvas: canvasSize(for: platform, scene: scene, size: variant.size),
                        scheme: variant.scheme, dynamicTypeSize: variant.size, locale: Locale(identifier: "zh-Hans"), name: file
                    )
                    XCTAssertTrue(distinct.insert(png).inserted, "\(file) duplicated")
                    if let output { try png.write(to: output.appendingPathComponent(file), options: .atomic); written += 1 }
                }
            }
        }
        if output != nil { XCTAssertEqual(written, 64) }

        for platform in RemoteAccessPlatformStyle.allCases {
            let canvas = platform == .iPhone ? CGSize(width: 393, height: 852) : CGSize(width: 960, height: 760)
            for scene in RemoteAccessPrototypeScene.allCases {
                let (zhPNG, _) = try renderBitmapAndPNG(view: RemoteAccessPrototypeRoot(scene: scene, platform: platform, locale: .zhHans, clock: .fixed(baseNow)), canvas: canvas, scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "zh-Hans"), name: "zh-\(platform)-\(scene)")
                let (enPNG, _) = try renderBitmapAndPNG(view: RemoteAccessPrototypeRoot(scene: scene, platform: platform, locale: .en, clock: .fixed(baseNow)), canvas: canvas, scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "en-\(platform)-\(scene)")
                XCTAssertNotEqual(zhPNG, enPNG)
            }
        }

        // Proof 1: Menu-bar green pill exists in top 30px when active and disappears completely when empty.
        let enCopy = RemoteAccessPrototypeCopy(locale: .en)
        let (_, activeRosterBmp) = try renderBitmapAndPNG(view: RemoteAccessMenuBarRosterView(state: RemoteAccessMenuBarRosterState(clock: .fixed(baseNow)), platform: .macOS, copy: enCopy), canvas: CGSize(width: 1080, height: 720), scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "roster-active")
        let (_, emptyRosterBmp) = try renderBitmapAndPNG(view: RemoteAccessMenuBarRosterView(state: RemoteAccessMenuBarRosterState(entries: [], clock: .fixed(baseNow)), platform: .macOS, copy: enCopy), canvas: CGSize(width: 1080, height: 720), scheme: .dark, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "roster-empty")
        XCTAssertGreaterThan(matchingPixelCount(in: activeRosterBmp, target: RemoteAccessPalette.safeMintFillRGBA, yRange: 0..<30), 150)
        XCTAssertEqual(matchingPixelCount(in: emptyRosterBmp, target: RemoteAccessPalette.safeMintFillRGBA, yRange: 0..<30), 0)

        // Proof 2 (non-confounded): isolated RemoteAccessConfirmationDisclosuresStack (0 capability icons) + lower iPhone band.
        let (_, d10OnlyBmp) = try renderBitmapAndPNG(view: VStack { RemoteAccessConfirmationDisclosuresStack(request: .ownDevice(createdAtAnchor: baseNow), platform: .iPhone, copy: enCopy) }.padding(12).background(Color.white), canvas: CGSize(width: 365, height: 220), scheme: .light, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "d10-stack")
        let (_, noD10OnlyBmp) = try renderBitmapAndPNG(view: VStack { RemoteAccessConfirmationDisclosuresStack(request: .queuedSecondary(createdAtAnchor: baseNow), platform: .iPhone, copy: enCopy); Color.clear.frame(height: 1) }.padding(12).background(Color.white), canvas: CGSize(width: 365, height: 220), scheme: .light, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "no-d10-stack", requireRichLuminance: false)
        XCTAssertGreaterThan(matchingPixelCount(in: d10OnlyBmp, target: RemoteAccessPalette.destructiveCoralRGBA(.light), yRange: 0..<220), 120)
        XCTAssertEqual(matchingPixelCount(in: noD10OnlyBmp, target: RemoteAccessPalette.destructiveCoralRGBA(.light), yRange: 0..<220), 0)

        let (_, iPhoneShellBmp) = try renderBitmapAndPNG(view: RemoteAccessClientPendingConfirmationView(state: RemoteAccessClientPendingRequestState(request: .ownDevice(createdAtAnchor: baseNow), clock: .fixed(baseNow)), platform: .iPhone, copy: enCopy), canvas: CGSize(width: 393, height: 852), scheme: .light, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "iphone-d10")
        let (_, iPhoneNoShellBmp) = try renderBitmapAndPNG(view: RemoteAccessClientPendingConfirmationView(state: RemoteAccessClientPendingRequestState(request: .queuedSecondary(createdAtAnchor: baseNow), clock: .fixed(baseNow)), platform: .iPhone, copy: enCopy), canvas: CGSize(width: 393, height: 852), scheme: .light, dynamicTypeSize: .large, locale: Locale(identifier: "en"), name: "iphone-no-d10")
        XCTAssertGreaterThan(matchingPixelCount(in: iPhoneShellBmp, target: RemoteAccessPalette.destructiveCoralRGBA(.light), yRange: 420..<650), 120)
        XCTAssertEqual(matchingPixelCount(in: iPhoneNoShellBmp, target: RemoteAccessPalette.destructiveCoralRGBA(.light), yRange: 420..<650), 0)

        // Proof 3: Real 393x852 NSScrollView AX2 scroll reachability + actual rendered capability icon/title separation!
        let viewport = CGSize(width: 393, height: 852)
        let scrollFrames = FrameBox()
        let (scrollWin, scrollHost) = try makeHostedWindow(
            RemoteAccessPrototypeRoot(scene: .confirmationOwn, platform: .iPhone, locale: .zhHans, clock: .fixed(baseNow))
                .onPreferenceChange(RemoteAccessLayoutFramesPreferenceKey.self) { scrollFrames.frames = $0 }
                .frame(width: viewport.width, height: viewport.height)
                .environment(\.colorScheme, .light).environment(\.dynamicTypeSize, .accessibility2).environment(\.locale, Locale(identifier: "zh-Hans")),
            size: viewport
        )
        scrollHost.appearance = NSAppearance(named: .aqua)

        // Verify actual rendered AX2 capability icon and title frames have positive separation & stay within 393pt!
        let iconFrame = try XCTUnwrap(scrollFrames.frames[.capabilityIconTerminal], "AX2 capability icon frame missing")
        let titleFrame = try XCTUnwrap(scrollFrames.frames[.capabilityTitleTerminal], "AX2 capability title frame missing")
        XCTAssertGreaterThanOrEqual(iconFrame.width, 52.5, "AX2 icon column width \(iconFrame.width)pt < 53pt")
        XCTAssertGreaterThanOrEqual(titleFrame.minX - iconFrame.maxX, 7.5, "AX2 icon (\(iconFrame)) overlaps title (\(titleFrame))")
        XCTAssertLessThanOrEqual(titleFrame.maxX, viewport.width, "AX2 title (\(titleFrame)) overflowed 393pt viewport")

        let scrollView = try XCTUnwrap(findFirstScrollView(in: scrollHost), "iPhone AX2 root must contain a real NSScrollView")
        let docView = try XCTUnwrap(scrollView.documentView, "NSScrollView must have a documentView")
        XCTAssertLessThanOrEqual(docView.bounds.width, viewport.width + 1)
        XCTAssertGreaterThan(docView.bounds.height, viewport.height + 200)

        // Before scrolling: entire Cancel button starts completely BELOW the 852pt viewport fold!
        let preScrollCancel = try XCTUnwrap(scrollFrames.frames[.clientCancelButton], "AX2 Cancel button frame missing")
        XCTAssertGreaterThanOrEqual(preScrollCancel.minY, viewport.height, "AX2 Cancel button must start entirely below 852pt viewport fold")
        XCTAssertGreaterThanOrEqual(preScrollCancel.height, 44.0)

        // Scroll real NSScrollView to the bottom and verify the ENTIRE >=44pt Cancel button sits inside 0...852pt!
        let topBmp = try captureBitmap(of: scrollHost, canvas: viewport)
        let startOriginY = scrollView.contentView.bounds.origin.y
        let maxY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
        let targetY = startOriginY < maxY / 2 ? maxY : 0
        docView.scroll(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollHost.layoutSubtreeIfNeeded()
        let bottomBmp = try captureBitmap(of: scrollHost, canvas: viewport)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertGreaterThan(abs(scrollView.contentView.bounds.origin.y - startOriginY), 200, "NSScrollView must actually scroll")
        XCTAssertNotEqual(topBmp.tiffRepresentation, bottomBmp.tiffRepresentation)
        let postScrollCancel = try XCTUnwrap(scrollFrames.frames[.clientCancelButton])
        let visibleViewportRect = CGRect(origin: .zero, size: viewport)
        XCTAssertTrue(visibleViewportRect.contains(postScrollCancel), "Entire scrolled Cancel button (\(postScrollCancel)) must fit inside 393x852 viewport")
        XCTAssertGreaterThanOrEqual(postScrollCancel.height, 44.0)
        XCTAssertLessThan(postScrollCancel.minY, preScrollCancel.minY - 200, "Scrolled Cancel button must shift upward into view")
        XCTAssertGreaterThan(matchingPixelCount(in: bottomBmp, target: RemoteAccessPalette.destructiveCoralRGBA(.light), yRange: 60..<852), 120)
        _ = scrollWin
    }

    // MARK: - Helpers

    func canvasSize(for platform: RemoteAccessPlatformStyle, scene: RemoteAccessPrototypeScene, size: DynamicTypeSize) -> CGSize {
        guard platform == .macOS else { return CGSize(width: 393, height: 852) }
        switch scene {
        case .menuBarRoster: return CGSize(width: 1080, height: size.isAccessibilitySize ? 880 : 720)
        case .deviceRemoval, .deviceRemovalChanged: return CGSize(width: 960, height: size.isAccessibilitySize ? 1040 : 820)
        default: return CGSize(width: 960, height: size.isAccessibilitySize ? 920 : 760)
        }
    }

    func renderBitmapAndPNG<V: View>(
        view: V, canvas: CGSize, scheme: ColorScheme, dynamicTypeSize: DynamicTypeSize, locale: Locale, name: String, requireRichLuminance: Bool = true
    ) throws -> (Data, NSBitmapImageRep) {
        let host = NSHostingView(rootView: view.frame(width: canvas.width, height: canvas.height)
            .environment(\.colorScheme, scheme).environment(\.dynamicTypeSize, dynamicTypeSize)
            .environment(\.locale, locale).environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: canvas); host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, canvas, "\(name) bounds drifted")
        let bitmap = try captureBitmap(of: host, canvas: canvas)
        let image = try XCTUnwrap(bitmap.cgImage, name)
        XCTAssertEqual(image.width, Int(canvas.width), name); XCTAssertEqual(image.height, Int(canvas.height), name)
        if requireRichLuminance { XCTAssertGreaterThanOrEqual(sampledLuminanceBucketCount(in: bitmap, yRange: 0..<Int(canvas.height)), 6, "\(name) flat/blank") }
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), name)
        CGImageDestinationAddImage(writer, image, nil); XCTAssertTrue(CGImageDestinationFinalize(writer), name)
        return (data as Data, bitmap)
    }

    private func makeHostedWindow<V: View>(_ view: V, size: CGSize) throws -> (NSWindow, NSHostingView<V>) {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = host; win.layoutIfNeeded(); host.layoutSubtreeIfNeeded()
        _ = try captureBitmap(of: host, canvas: size)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return (win, host)
    }

    private func captureBitmap(of view: NSView, canvas: CGSize) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width), pixelsHigh: Int(canvas.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = canvas
        view.cacheDisplay(in: CGRect(origin: .zero, size: canvas), to: bitmap)
        return bitmap
    }

    private func findFirstScrollView(in view: NSView) -> NSScrollView? {
        if let sv = view as? NSScrollView { return sv }
        for sub in view.subviews { if let found = findFirstScrollView(in: sub) { return found } }
        return nil
    }

    private func sampledLuminanceBucketCount(in bitmap: NSBitmapImageRep, yRange: Range<Int>) -> Int {
        guard let ptr = bitmap.bitmapData else { return 0 }
        let stride = bitmap.bytesPerRow, bpp = max(4, bitmap.bitsPerPixel / 8)
        let stepX = max(1, bitmap.pixelsWide / 40), startY = max(0, yRange.lowerBound), endY = min(bitmap.pixelsHigh, yRange.upperBound)
        let stepY = max(1, (endY - startY) / 40)
        var buckets: Set<Int> = []
        for y in Swift.stride(from: startY, to: endY, by: stepY) {
            for x in Swift.stride(from: 0, to: bitmap.pixelsWide, by: stepX) {
                let o = y * stride + x * bpp
                buckets.insert(((299 * Int(ptr[o]) + 587 * Int(ptr[o + 1]) + 114 * Int(ptr[o + 2])) / 1000) / 12)
            }
        }
        return buckets.count
    }

    private func matchingPixelCount(in bitmap: NSBitmapImageRep, target: RemoteAccessRGBA, yRange: Range<Int>) -> Int {
        guard let ptr = bitmap.bitmapData else { return 0 }
        let tr = Int(round(target.red * 255)), tg = Int(round(target.green * 255)), tb = Int(round(target.blue * 255))
        let stride = bitmap.bytesPerRow, bpp = max(4, bitmap.bitsPerPixel / 8), endY = min(bitmap.pixelsHigh, yRange.upperBound)
        var matches = 0
        for y in max(0, yRange.lowerBound)..<endY {
            for x in 0..<bitmap.pixelsWide {
                let o = y * stride + x * bpp
                if abs(Int(ptr[o]) - tr) <= 22 && abs(Int(ptr[o + 1]) - tg) <= 22 && abs(Int(ptr[o + 2]) - tb) <= 22 { matches += 1 }
            }
        }
        return matches
    }
}

@MainActor
private final class FrameBox {
    var frames: [RemoteAccessLayoutAnchor: CGRect] = [:]
}
