#if os(iOS) || os(visionOS)
import CoreGraphics
import CoreText
import UIKit

public typealias TTImage = UIImage
typealias TTColor = UIColor
typealias TTFont = UIFont
typealias TTRect = CGRect
typealias TTBezierPath = UIBezierPath

public enum MobileStickyModifierState: Equatable, Sendable {
    case inactive
    case latched
    case locked

    public var isActive: Bool { self != .inactive }

    public mutating func registerTap(doubleTap: Bool) {
        if doubleTap {
            self = (self == .locked) ? .inactive : .locked
        } else {
            switch self {
            case .inactive: self = .latched
            case .latched, .locked: self = .inactive
            }
        }
    }

    public mutating func consumeIfLatched() {
        if self == .latched { self = .inactive }
    }
}

public enum MobileTerminalKeySlot: String, CaseIterable, Codable, Identifiable, Sendable {
    case esc = "esc", tab = "tab", ctrl = "ctrl", alt = "alt", cmd = "cmd"
    case up = "up", down = "down", left = "left", right = "right"
    case home = "home", end = "end", pageUp = "pgup", pageDown = "pgdn"
    case ctrlC = "ctrl_c", ctrlD = "ctrl_d", ctrlZ = "ctrl_z", ctrlL = "ctrl_l", ctrlR = "ctrl_r"
    case pipe = "pipe", slash = "slash", dash = "dash", tilde = "tilde"
    case underscore = "underscore", colon = "colon", dollar = "dollar", ampersand = "ampersand"
    case paste = "paste"

    public var id: String { rawValue }

    public static let defaultBarSlots: [MobileTerminalKeySlot] = [
        .esc, .tab, .ctrl, .alt, .up, .down, .left, .right, .pipe, .slash, .dash, .paste
    ]

    public var label: String {
        switch self {
        case .esc: return "Esc"
        case .tab: return "Tab"
        case .ctrl: return "Ctrl"
        case .alt: return "Alt"
        case .cmd: return "⌘"
        case .up: return "↑"
        case .down: return "↓"
        case .left: return "←"
        case .right: return "→"
        case .home: return "Home"
        case .end: return "End"
        case .pageUp: return "PgUp"
        case .pageDown: return "PgDn"
        case .ctrlC: return "^C"
        case .ctrlD: return "^D"
        case .ctrlZ: return "^Z"
        case .ctrlL: return "^L"
        case .ctrlR: return "^R"
        case .pipe: return "|"
        case .slash: return "/"
        case .dash: return "-"
        case .tilde: return "~"
        case .underscore: return "_"
        case .colon: return ":"
        case .dollar: return "$"
        case .ampersand: return "&"
        case .paste: return "粘贴"
        }
    }

    public var isRepeatableArrow: Bool {
        switch self {
        case .up, .down, .left, .right: return true
        default: return false
        }
    }
}

/// Deterministic CoreText cell-metric resolver shared with `TerminalFontCache` so host
/// `TerminalLayoutSnapshot` and render-thread `TerminalRowModel` compute identical metrics.
enum MobileTerminalCellMetricsBuilder {
    static func compute(
        for font: TerminalFontDescription,
        scale: Double,
        fontCache: TerminalFontCache
    ) -> TerminalCellMetrics {
        let safeScale = max(1.0, scale)
        let ctFont = fontCache.font(for: font, isBold: false, isItalic: false)

        var sampleChar: UniChar = 0x57 // 'W'
        var sampleGlyph: CGGlyph = 0
        var advance = CGSize.zero
        let rawWidth: Double
        if CTFontGetGlyphsForCharacters(ctFont, &sampleChar, &sampleGlyph, 1) {
            _ = CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &sampleGlyph, &advance, 1)
            rawWidth = Double(advance.width)
        } else {
            rawWidth = max(6.0, font.pointSize * 0.6)
        }

        let snappedWidth = max(4.0, (rawWidth * safeScale).rounded() / safeScale)
        let ascent = Double(CTFontGetAscent(ctFont))
        let descent = Double(CTFontGetDescent(ctFont))
        let leading = max(0.0, Double(CTFontGetLeading(ctFont)))
        let naturalHeight = max(1.0, ascent + descent + leading)
        let scaledHeight = max(naturalHeight + 1.0, naturalHeight * font.lineHeightMultiplier)
        let snappedHeight = max(10.0, ceil(scaledHeight * safeScale) / safeScale)
        let extraPad = max(0.0, snappedHeight - naturalHeight)
        let snappedBaseline = max(
            1.0,
            min(snappedHeight - 1.0 / safeScale, ((descent + leading + extraPad * 0.5) * safeScale).rounded() / safeScale)
        )
        let underlineThickness = max(0.5, Double(CTFontGetUnderlineThickness(ctFont)))
        let rawUnderlineOffset = abs(Double(CTFontGetUnderlinePosition(ctFont)))
        let underlineOffset = min(max(0.5, rawUnderlineOffset), max(0.5, snappedBaseline - 0.5))

        return TerminalCellMetrics(
            widthPoints: snappedWidth,
            heightPoints: snappedHeight,
            scale: safeScale,
            baselinePoints: snappedBaseline,
            underlineThicknessPoints: underlineThickness,
            underlineOffsetPoints: underlineOffset
        )
    }
}

/// First-principles bracketed-paste breakout & control-byte sanitizer for mobile clipboard inspection.
/// Wire encoding (`ESC[200~ ... ESC[201~`) lives exclusively in `TerminalSessionCore.paste(_:)`.
public enum MobileTerminalPasteSanitizer {
    public struct Inspection: Equatable, Sendable {
        public let sanitizedText: String
        public let lineCount: Int
        public let isMultiline: Bool
        public let strippedDangerousControls: Bool
        public let byteCount: Int
    }

    /// Strips bracketed-paste escape breakouts (`\u{1b}[200~`, `\u{1b}[201~`, 8-bit `0x9B` CSI `200~`/`201~`),
    /// raw `ESC` (`0x1B`), `0x9B` (C1 CSI), `NUL` (`0x00`), and unsafe C0/C1 control characters while preserving
    /// tabs, newlines, and full Unicode text.
    public static func inspect(_ raw: String) -> Inspection {
        guard !raw.isEmpty else {
            return Inspection(
                sanitizedText: "", lineCount: 0, isMultiline: false,
                strippedDangerousControls: false, byteCount: 0
            )
        }
        var work = raw
        var stripped = false

        for token in ["\u{001B}[200~", "\u{001B}[201~", "\u{009B}200~", "\u{009B}201~"] where work.contains(token) {
            work = work.replacingOccurrences(of: token, with: "")
            stripped = true
        }
        work = work.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        var cleanScalars = String.UnicodeScalarView()
        cleanScalars.reserveCapacity(work.unicodeScalars.count)
        for scalar in work.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A {
                cleanScalars.append(scalar)
                continue
            }
            if v == 0x00 || v == 0x1B || v == 0x9B || v == 0x7F || v < 0x20 || (v >= 0x80 && v <= 0x9F) {
                stripped = true
                continue
            }
            cleanScalars.append(scalar)
        }

        let sanitized = String(cleanScalars)
        let splitLines = sanitized.split(separator: "\n", omittingEmptySubsequences: false)
        let isMultiline = splitLines.count > 1 || sanitized.contains("\n")
        let nonEmptyCount = max(sanitized.isEmpty ? 0 : 1, splitLines.filter { !$0.isEmpty }.count)
        let totalLineCount = isMultiline ? max(nonEmptyCount, splitLines.count) : nonEmptyCount

        return Inspection(
            sanitizedText: sanitized,
            lineCount: totalLineCount,
            isMultiline: isMultiline,
            strippedDangerousControls: stripped,
            byteCount: sanitized.utf8.count
        )
    }
}
#endif
