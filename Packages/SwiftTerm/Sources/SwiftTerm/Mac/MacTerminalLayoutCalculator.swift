#if os(macOS)
import CoreGraphics
import CoreText
import Foundation

/// Single authoritative macOS CoreText cell-metric and layout-snapshot calculator shared by
/// `MacTerminalSurfaceView` and host appearance providers.
///
/// Guarantees:
/// - One single formula for cell width/height/baseline/underline and drawable pixel dimensions so
///   host and surface layout snapshots can never diverge.
/// - Bounded `@MainActor` cache keyed by `(familyName, postScriptName, pointSize, lineHeightMultiplier, scale)`,
///   automatically invalidated on `kCTFontManagerRegisteredFontsChangedNotification`.
/// - Resolves only the primary base `CTFont` (zero cascade-list matching on `@MainActor`).
@MainActor
public enum MacTerminalLayoutCalculator {
    private struct MetricsCacheKey: Hashable {
        let familyName: String
        let postScriptName: String?
        let pointSizeBits: UInt64
        let lineHeightBits: UInt64
        let scaleBits: UInt64
    }

    private final class CacheBox {
        static let maxEntries = 64
        var entries: [MetricsCacheKey: TerminalCellMetrics] = [:]
        var fontRegistryGeneration: UInt64 = 0
        var observer: (any NSObjectProtocol)?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: kCTFontManagerRegisteredFontsChangedNotification as Notification.Name,
                object: nil,
                queue: nil
            ) { _ in
                Task { @MainActor in
                    MacTerminalLayoutCalculator.invalidateFontMetricsCache()
                }
            }
        }
    }

    /// Posted on `@MainActor` whenever registered fonts change and cached font metrics are invalidated.
    public static let fontRegistryDidChangeNotification = Notification.Name(
        "SwiftTerm.MacTerminalLayoutCalculator.fontRegistryDidChange"
    )

    private static let cache = CacheBox()

    /// Monotonic generation bumped whenever system/registered fonts change.
    public static var fontRegistryGeneration: UInt64 {
        cache.fontRegistryGeneration
    }

    /// Explicitly invalidates cached `TerminalCellMetrics` and notifies active hosts (also triggered
    /// automatically on `kCTFontManagerRegisteredFontsChangedNotification`).
    public static func invalidateFontMetricsCache() {
        cache.fontRegistryGeneration &+= 1
        cache.entries.removeAll(keepingCapacity: true)
        NotificationCenter.default.post(name: fontRegistryDidChangeNotification, object: nil)
    }

    /// Single authoritative drawable pixel-dimension formula shared by layout snapshots and Metal layers.
    /// Returns `.zero` when `boundsSize` is non-positive or non-finite.
    public static func drawablePixelSize(
        for boundsSize: CGSize,
        backingScale: Double
    ) -> TerminalPixelSize {
        guard boundsSize.width >= 1, boundsSize.height >= 1,
              boundsSize.width.isFinite, boundsSize.height.isFinite else {
            return .zero
        }
        let safeScale = (backingScale.isFinite && backingScale > 0) ? max(1.0, backingScale) : 1.0
        return TerminalPixelSize(
            width: max(1, Int((Double(boundsSize.width) * safeScale).rounded())),
            height: max(1, Int((Double(boundsSize.height) * safeScale).rounded()))
        )
    }

    /// Authoritative macOS cell-metrics computation (single owner across SwiftTerm & App host).
    public static func cellMetrics(
        for font: TerminalFontDescription,
        backingScale: Double
    ) -> TerminalCellMetrics {
        let safeScale = (backingScale.isFinite && backingScale > 0) ? max(1.0, backingScale) : 1.0
        let safePointSize = font.pointSize.isFinite ? max(6.0, font.pointSize) : 13.0
        let safeLineMult = font.lineHeightMultiplier.isFinite ? max(0.8, font.lineHeightMultiplier) : 1.0

        let key = MetricsCacheKey(
            familyName: font.familyName,
            postScriptName: font.postScriptName,
            pointSizeBits: safePointSize.bitPattern,
            lineHeightBits: safeLineMult.bitPattern,
            scaleBits: safeScale.bitPattern
        )
        if let cached = cache.entries[key] {
            return cached
        }

        let normalizedFont = TerminalFontDescription(
            familyName: font.familyName,
            postScriptName: font.postScriptName,
            pointSize: safePointSize,
            lineHeightMultiplier: safeLineMult,
            fallbackFamilies: []
        )
        let ctFont = TerminalFontCache.resolveBaseFont(description: normalizedFont, size: CGFloat(safePointSize))

        var sampleChar: UniChar = 0x004D // 'M'
        var glyph: CGGlyph = 0
        var advance = CGSize.zero
        let advanceWidth: Double
        if CTFontGetGlyphsForCharacters(ctFont, &sampleChar, &glyph, 1) {
            _ = CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
            advanceWidth = advance.width > 0 ? Double(advance.width) : (safePointSize * 0.6)
        } else {
            advanceWidth = safePointSize * 0.6
        }

        let ascent = Double(CTFontGetAscent(ctFont))
        let descent = Double(CTFontGetDescent(ctFont))
        let leading = max(0.0, Double(CTFontGetLeading(ctFont)))
        let rawHeight = max(1.0, (ascent + descent + leading) * safeLineMult)

        // Snap logical cell dimensions cleanly to physical pixel grid for razor-sharp 1x and 2x cells.
        let snappedWidth = max(4.0, (advanceWidth * safeScale).rounded() / safeScale)
        let snappedHeight = max(8.0, ceil(rawHeight * safeScale - 1e-4) / safeScale)
        let baselinePoints = max(1.0, ceil((descent + leading) * safeScale - 1e-4) / safeScale)
        let underlineThickness = max(0.5, Double(CTFontGetUnderlineThickness(ctFont)))
        let underlineOffset = max(0.5, abs(Double(CTFontGetUnderlinePosition(ctFont))))

        let metrics = TerminalCellMetrics(
            widthPoints: snappedWidth,
            heightPoints: snappedHeight,
            scale: safeScale,
            baselinePoints: baselinePoints,
            underlineThicknessPoints: underlineThickness,
            underlineOffsetPoints: underlineOffset
        )

        if cache.entries.count >= CacheBox.maxEntries {
            cache.entries.removeAll(keepingCapacity: true)
        }
        cache.entries[key] = metrics
        return metrics
    }

    /// Authoritative macOS layout snapshot computation (single owner across SwiftTerm & App host).
    public static func layoutSnapshot(
        revision: UInt64,
        boundsSize: CGSize,
        backingScale: Double,
        font: TerminalFontDescription,
        contentInsets: TerminalEdgeInsets = .zero,
        subrowOffset: Double = 0.0
    ) -> TerminalLayoutSnapshot {
        let safeScale = (backingScale.isFinite && backingScale > 0) ? max(1.0, backingScale) : 1.0
        let metrics = cellMetrics(for: font, backingScale: safeScale)
        let drawableSize = drawablePixelSize(for: boundsSize, backingScale: safeScale)
        let grid = TerminalLayoutSnapshot.computeGridDimensions(
            drawableSize: drawableSize,
            scale: safeScale,
            cellMetrics: metrics,
            contentInsets: contentInsets
        )
        return TerminalLayoutSnapshot(
            revision: revision,
            drawableSize: drawableSize,
            scale: safeScale,
            cellMetrics: metrics,
            columns: max(2, grid.columns),
            rows: max(1, grid.rows),
            contentInsets: contentInsets,
            subrowOffset: subrowOffset.isFinite ? subrowOffset : 0.0
        )
    }
}
#endif
