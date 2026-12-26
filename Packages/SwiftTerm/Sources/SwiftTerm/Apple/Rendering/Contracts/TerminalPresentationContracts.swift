import Foundation

/// Platform accessibility preferences resolved on the main thread and passed as immutable values (§5.2.1).
///
/// `increasedContrast` applies only to AirTTY-owned default theme/selection/search/cursor/chrome colors;
/// shaders must NEVER rewrite ANSI or OSC-specified colors.
public struct TerminalAccessibilityPreferences: Equatable, Hashable, Sendable {
    public var increasedContrast: Bool
    public var reduceMotion: Bool
    public var reduceTransparency: Bool
    public var prefersNonBlinkingCursor: Bool
    public var differentiateWithoutColor: Bool

    public init(
        increasedContrast: Bool = false,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
        prefersNonBlinkingCursor: Bool = false,
        differentiateWithoutColor: Bool = false
    ) {
        self.increasedContrast = increasedContrast
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.prefersNonBlinkingCursor = prefersNonBlinkingCursor
        self.differentiateWithoutColor = differentiateWithoutColor
    }

    public static let `default` = TerminalAccessibilityPreferences()
}

/// Value-type font configuration — never crosses threads with `NSFont` / `UIFont`.
public struct TerminalFontDescription: Equatable, Hashable, Sendable {
    public var familyName: String
    public var postScriptName: String?
    public var pointSize: Double
    public var lineHeightMultiplier: Double
    public var fallbackFamilies: [String]

    public init(
        familyName: String = "Menlo",
        postScriptName: String? = "Menlo-Regular",
        pointSize: Double = 13.0,
        lineHeightMultiplier: Double = 1.0,
        fallbackFamilies: [String] = []
    ) {
        self.familyName = familyName
        self.postScriptName = postScriptName
        self.pointSize = max(6.0, pointSize)
        self.lineHeightMultiplier = max(0.8, lineHeightMultiplier)
        self.fallbackFamilies = fallbackFamilies
    }

    public static let `default` = TerminalFontDescription()
}

/// High-cost presentation group: changes require re-shaping affected rows and/or rasterization.
public struct TerminalLayoutPresentation: Equatable, Hashable, Sendable {
    public var layoutRevision: UInt64
    public var layout: TerminalLayoutSnapshot
    public var font: TerminalFontDescription
    public var ligaturesEnabled: Bool
    public var customProceduralGlyphsEnabled: Bool
    public var antiAliasCustomBlockGlyphs: Bool

    public init(
        layoutRevision: UInt64 = 0,
        layout: TerminalLayoutSnapshot = .default,
        font: TerminalFontDescription = .default,
        ligaturesEnabled: Bool = true,
        customProceduralGlyphsEnabled: Bool = true,
        antiAliasCustomBlockGlyphs: Bool = false
    ) {
        self.layoutRevision = layoutRevision
        self.layout = layout
        self.font = font
        self.ligaturesEnabled = ligaturesEnabled
        self.customProceduralGlyphsEnabled = customProceduralGlyphsEnabled
        self.antiAliasCustomBlockGlyphs = antiAliasCustomBlockGlyphs
    }

    public static let `default` = TerminalLayoutPresentation()
}

/// Platform-independent hyperlink underline policy (mirrors legacy `LinkHighlightMode`).
public enum TerminalLinkUnderlinePolicy: UInt8, Equatable, Hashable, Sendable {
    case hover = 0
    case hoverWithModifier = 1
    case always = 2
    case alwaysWithModifier = 3
}

/// Medium-cost presentation group: changes update colors/styles without re-shaping font runs.
public struct TerminalAppearancePresentation: Equatable, Hashable, Sendable {
    public var appearanceRevision: UInt64
    public var defaultForeground: TerminalFrameColor
    public var defaultBackground: TerminalFrameColor
    public var cursorColor: TerminalFrameColor
    public var cursorTextColor: TerminalFrameColor?
    public var selectionColor: TerminalFrameColor
    public var selectionAlpha: Float
    public var searchHighlightColor: TerminalFrameColor
    public var searchHighlightAlpha: Float
    public var currentSearchHighlightColor: TerminalFrameColor
    public var currentSearchHighlightAlpha: Float
    /// Outline/underline color used to distinguish the current search hit even without relying on color alone.
    public var currentSearchBorderColor: TerminalFrameColor
    public var linkColor: TerminalFrameColor
    public var linkPolicy: TerminalLinkUnderlinePolicy
    public var accentColor: TerminalFrameColor
    public var clearsDefaultBackground: Bool
    public var backgroundOpacity: Float
    public var boldBrightensAnsi: Bool
    public var isDarkAppearance: Bool

    public init(
        appearanceRevision: UInt64 = 0,
        defaultForeground: TerminalFrameColor = .defaultForeground,
        defaultBackground: TerminalFrameColor = .defaultBackground,
        cursorColor: TerminalFrameColor = TerminalFrameColor(red8: 229, green8: 229, blue8: 229),
        cursorTextColor: TerminalFrameColor? = nil,
        selectionColor: TerminalFrameColor = TerminalFrameColor(red8: 66, green8: 133, blue8: 244),
        selectionAlpha: Float = 0.35,
        searchHighlightColor: TerminalFrameColor = TerminalFrameColor(red8: 255, green8: 214, blue8: 10),
        searchHighlightAlpha: Float = 0.35,
        currentSearchHighlightColor: TerminalFrameColor = TerminalFrameColor(red8: 255, green8: 149, blue8: 0),
        currentSearchHighlightAlpha: Float = 0.65,
        currentSearchBorderColor: TerminalFrameColor = TerminalFrameColor(red8: 255, green8: 255, blue8: 255),
        linkColor: TerminalFrameColor = TerminalFrameColor(red8: 90, green8: 170, blue8: 255),
        linkPolicy: TerminalLinkUnderlinePolicy = .hoverWithModifier,
        accentColor: TerminalFrameColor = TerminalFrameColor(red8: 0, green8: 122, blue8: 255),
        clearsDefaultBackground: Bool = false,
        backgroundOpacity: Float = 1.0,
        boldBrightensAnsi: Bool = true,
        isDarkAppearance: Bool = true
    ) {
        self.appearanceRevision = appearanceRevision
        self.defaultForeground = defaultForeground
        self.defaultBackground = defaultBackground
        self.cursorColor = cursorColor
        self.cursorTextColor = cursorTextColor
        self.selectionColor = selectionColor
        self.selectionAlpha = min(1.0, max(0.0, selectionAlpha))
        self.searchHighlightColor = searchHighlightColor
        self.searchHighlightAlpha = min(1.0, max(0.0, searchHighlightAlpha))
        self.currentSearchHighlightColor = currentSearchHighlightColor
        self.currentSearchHighlightAlpha = min(1.0, max(0.0, currentSearchHighlightAlpha))
        self.currentSearchBorderColor = currentSearchBorderColor
        self.linkColor = linkColor
        self.linkPolicy = linkPolicy
        self.accentColor = accentColor
        self.clearsDefaultBackground = clearsDefaultBackground
        self.backgroundOpacity = min(1.0, max(0.0, backgroundOpacity))
        self.boldBrightensAnsi = boldBrightensAnsi
        self.isDarkAppearance = isDarkAppearance
    }

    public static let `default` = TerminalAppearancePresentation()
}

/// Clause styling span within an IME preedit composition string (UTF-16 indices).
public struct TerminalPreeditStyleSpan: Equatable, Hashable, Sendable {
    public var utf16Location: Int
    public var utf16Length: Int
    public var isUnderlined: Bool
    public var isThickUnderline: Bool
    public var isSelectedClause: Bool

    public init(
        utf16Location: Int,
        utf16Length: Int,
        isUnderlined: Bool = true,
        isThickUnderline: Bool = false,
        isSelectedClause: Bool = false
    ) {
        self.utf16Location = max(0, utf16Location)
        self.utf16Length = max(0, utf16Length)
        self.isUnderlined = isUnderlined
        self.isThickUnderline = isThickUnderline
        self.isSelectedClause = isSelectedClause
    }
}

/// Immutable IME preedit state. Enters presentation only — never terminal buffer, copy, or checkpoint.
public struct TerminalIMEComposition: Equatable, Hashable, Sendable {
    public var text: String
    /// Selected clause range in UTF-16 code units within `text`.
    public var selectedUTF16Range: Range<Int>
    /// Caret insertion offset in UTF-16 code units within `text`.
    public var insertionUTF16Offset: Int
    public var styleSpans: [TerminalPreeditStyleSpan]

    public init(
        text: String,
        selectedUTF16Range: Range<Int>? = nil,
        insertionUTF16Offset: Int? = nil,
        styleSpans: [TerminalPreeditStyleSpan] = []
    ) {
        let utf16Count = text.utf16.count
        self.text = text
        if let selected = selectedUTF16Range {
            let lower = max(0, min(utf16Count, selected.lowerBound))
            let upper = max(lower, min(utf16Count, selected.upperBound))
            self.selectedUTF16Range = lower..<upper
        } else {
            self.selectedUTF16Range = utf16Count..<utf16Count
        }
        let rawInsertion = insertionUTF16Offset ?? self.selectedUTF16Range.upperBound
        self.insertionUTF16Offset = max(0, min(utf16Count, rawInsertion))
        self.styleSpans = styleSpans
    }
}

/// Currently hovered hyperlink span in buffer-absolute coordinates.
public struct TerminalHoveredLink: Equatable, Hashable, Sendable {
    public var absoluteRow: Int
    public var columns: Range<Int>
    public var url: String

    public init(absoluteRow: Int, columns: Range<Int>, url: String) {
        self.absoluteRow = absoluteRow
        self.columns = columns
        self.url = url
    }
}

/// Low-cost presentation group: updates overlays or affected rows without full-screen reshaping.
/// Note: cursor blink phase is intentionally excluded — it is computed on the render thread clock.
public struct TerminalInteractionPresentation: Equatable, Hashable, Sendable {
    public var interactionRevision: UInt64
    public var isFocused: Bool
    public var ime: TerminalIMEComposition?
    public var hoveredLink: TerminalHoveredLink?
    public var linkModifierActive: Bool
    /// Monotonic input event sequence (keystroke/scroll/selection) for input-to-present correlation.
    public var lastInputEventSequence: UInt64
    /// Monotonic timestamp of last focus gain, keystroke, or IME start (holds cursor visible for 500 ms).
    public var lastInputActivityTime: ContinuousClock.Instant?
    /// True during active smooth scroll, drag selection, or live resize (requests max refresh rate).
    public var isInteractiveGestureActive: Bool

    public init(
        interactionRevision: UInt64 = 0,
        isFocused: Bool = true,
        ime: TerminalIMEComposition? = nil,
        hoveredLink: TerminalHoveredLink? = nil,
        linkModifierActive: Bool = false,
        lastInputEventSequence: UInt64 = 0,
        lastInputActivityTime: ContinuousClock.Instant? = nil,
        isInteractiveGestureActive: Bool = false
    ) {
        self.interactionRevision = interactionRevision
        self.isFocused = isFocused
        self.ime = ime
        self.hoveredLink = hoveredLink
        self.linkModifierActive = linkModifierActive
        self.lastInputEventSequence = lastInputEventSequence
        self.lastInputActivityTime = lastInputActivityTime
        self.isInteractiveGestureActive = isInteractiveGestureActive
    }

    public static let `default` = TerminalInteractionPresentation()
}

/// Zero-reshape presentation group: changes adjust GPU transform/offsets/clipping only.
public struct TerminalTransformPresentation: Equatable, Hashable, Sendable {
    public var transformRevision: UInt64
    public var drawableSize: TerminalPixelSize
    public var subrowOffset: Double
    public var contentInsets: TerminalEdgeInsets
    public var clipRect: TerminalRect?
    /// Minimum automatic viewport scale floor (e.g., readableFontPt / fontPt); `0` allows unbounded shrink.
    public var minViewportScale: Double
    /// Optional explicit display scale override (`(0, 1.0]`, e.g. iOS pinch overview). `nil` uses auto-fit.
    public var manualViewportScale: Double?
    /// Requested top-left 2D canvas pan offset in view points (clamped to `[0, maxPanOffset]`).
    public var panOffset: TerminalPoint
    /// Scaling policy when `manualViewportScale == nil` (`.autoFit` vs `.naturalScale` during convergence).
    public var viewportScalePolicy: TerminalViewportScalePolicy

    public init(
        transformRevision: UInt64 = 0,
        drawableSize: TerminalPixelSize = TerminalLayoutSnapshot.default.drawableSize,
        subrowOffset: Double = 0,
        contentInsets: TerminalEdgeInsets = .zero,
        clipRect: TerminalRect? = nil,
        minViewportScale: Double = 0.0,
        manualViewportScale: Double? = nil,
        panOffset: TerminalPoint = .zero,
        viewportScalePolicy: TerminalViewportScalePolicy = .autoFit
    ) {
        self.transformRevision = transformRevision
        self.drawableSize = drawableSize
        self.subrowOffset = subrowOffset
        self.contentInsets = contentInsets
        self.clipRect = clipRect
        self.minViewportScale = minViewportScale
        self.manualViewportScale = manualViewportScale
        self.panOffset = panOffset
        self.viewportScalePolicy = viewportScalePolicy
    }

    public static let `default` = TerminalTransformPresentation()
}

/// Complete immutable platform presentation snapshot grouped by invalidation cost (§5.2.1).
///
/// Strictly value-typed: contains NO blink phase, NO `NSFont`/`UIFont`, NO `NSColor`/`UIColor`,
/// and NO AppKit/UIKit/SwiftUI view references.
public struct TerminalPresentationState: Equatable, Sendable {
    public var layout: TerminalLayoutPresentation
    public var appearance: TerminalAppearancePresentation
    public var interaction: TerminalInteractionPresentation
    public var transform: TerminalTransformPresentation
    public var accessibility: TerminalAccessibilityPreferences

    public init(
        layout: TerminalLayoutPresentation = .default,
        appearance: TerminalAppearancePresentation = .default,
        interaction: TerminalInteractionPresentation = .default,
        transform: TerminalTransformPresentation = .default,
        accessibility: TerminalAccessibilityPreferences = .default
    ) {
        self.layout = layout
        self.appearance = appearance
        self.interaction = interaction
        self.transform = transform
        self.accessibility = accessibility
    }

    public static let `default` = TerminalPresentationState()
}
