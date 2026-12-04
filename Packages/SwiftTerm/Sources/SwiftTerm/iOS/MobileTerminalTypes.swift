#if os(iOS) || os(visionOS)
import UIKit
import CoreGraphics

public typealias TTImage = UIImage
typealias TTColor = UIColor
typealias TTFont = UIFont
typealias TTRect = CGRect
typealias TTBezierPath = UIBezierPath

public protocol MobileTerminalViewDelegate: AnyObject {
    func mobileTerminalSend(source: MobileTerminalView, data: Data)
    func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int)
    func mobileTerminalSetTitle(source: MobileTerminalView, title: String)
    func mobileTerminalBell(source: MobileTerminalView)
    func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int)
    func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int)
    func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool)
    func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat)
    func mobileTerminalOpenLink(source: MobileTerminalView, url: URL)
    func mobileTerminalPerformShortcut(source: MobileTerminalView, action: MobileTerminalShortcutAction)
    func mobileTerminalRequestSnapshotSheet(source: MobileTerminalView)
    func mobileTerminalRequestSnippetsSheet(source: MobileTerminalView)
    func mobileTerminalNotification(source: MobileTerminalView, title: String, body: String)
    func mobileTerminalViewportDidUpdate(source: MobileTerminalView)
}

public extension MobileTerminalViewDelegate {
    func mobileTerminalSetTitle(source: MobileTerminalView, title: String) {}
    func mobileTerminalBell(source: MobileTerminalView) {}
    func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int) {}
    func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool) {}
    func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) {}
    func mobileTerminalOpenLink(source: MobileTerminalView, url: URL) {
        UIApplication.shared.open(url)
    }
    func mobileTerminalPerformShortcut(source: MobileTerminalView, action: MobileTerminalShortcutAction) {}
    func mobileTerminalRequestSnapshotSheet(source: MobileTerminalView) {}
    func mobileTerminalRequestSnippetsSheet(source: MobileTerminalView) {}
    func mobileTerminalNotification(source: MobileTerminalView, title: String, body: String) {}
    func mobileTerminalViewportDidUpdate(source: MobileTerminalView) {}
}

public enum MobileTerminalShortcutAction: Equatable, Sendable {
    case newTab
    case closeTab
    case selectTab(Int) // 1...9
    case toggleSearch
    case toggleSplitPane
    case openTextSnapshot
    case openSnippets
}

public enum MobileStickyModifierState: Equatable, Sendable {
    case inactive
    case latched
    case locked

    public var isActive: Bool {
        self != .inactive
    }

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
        if self == .latched {
            self = .inactive
        }
    }
}

public struct MobileTerminalSnippetItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var command: String
    public var category: String

    public init(id: String = UUID().uuidString, title: String, command: String, category: String = "常用") {
        self.id = id
        self.title = title
        self.command = command
        self.category = category
    }
}

public enum MobileTerminalKeySlot: String, CaseIterable, Codable, Identifiable, Sendable {
    case esc = "esc"
    case tab = "tab"
    case ctrl = "ctrl"
    case alt = "alt"
    case cmd = "cmd"
    case up = "up"
    case down = "down"
    case left = "left"
    case right = "right"
    case home = "home"
    case end = "end"
    case pageUp = "pgup"
    case pageDown = "pgdn"
    case ctrlC = "ctrl_c"
    case ctrlD = "ctrl_d"
    case ctrlZ = "ctrl_z"
    case ctrlL = "ctrl_l"
    case ctrlR = "ctrl_r"
    case pipe = "pipe"
    case slash = "slash"
    case dash = "dash"
    case tilde = "tilde"
    case underscore = "underscore"
    case colon = "colon"
    case dollar = "dollar"
    case ampersand = "ampersand"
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

/// First-principles bracketed-paste breakout & control-byte sanitizer for mobile clipboard payloads.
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
            return Inspection(sanitizedText: "", lineCount: 0, isMultiline: false, strippedDangerousControls: false, byteCount: 0)
        }
        var work = raw
        var stripped = false

        let breakoutTokens = [
            "\u{001B}[200~",
            "\u{001B}[201~",
            "\u{009B}200~",
            "\u{009B}201~",
        ]
        for token in breakoutTokens where work.contains(token) {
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
            // Strip NUL (0x00), ESC (0x1B), C1 CSI (0x9B), DEL (0x7F), and other C0/C1 control bytes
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

    /// Encodes sanitized text into terminal wire bytes, wrapping in `ESC[200~ ... ESC[201~` when bracketed paste is active.
    public static func makeWirePayload(for raw: String, bracketedPasteMode: Bool) -> [UInt8] {
        let inspected = inspect(raw)
        guard !inspected.sanitizedText.isEmpty else { return [] }
        let wireBody: String
        if bracketedPasteMode {
            // Inside bracketed paste, modern shells/TUIs expect `\r` or `\n`; `\r` is universally accepted by bash/zsh/fish/vim/Claude.
            wireBody = inspected.sanitizedText.replacingOccurrences(of: "\n", with: "\r")
        } else {
            wireBody = inspected.sanitizedText.replacingOccurrences(of: "\n", with: "\r")
        }
        var out: [UInt8] = []
        out.reserveCapacity(wireBody.utf8.count + (bracketedPasteMode ? 12 : 0))
        if bracketedPasteMode {
            out.append(contentsOf: EscapeSequences.bracketedPasteStart)
        }
        out.append(contentsOf: wireBody.utf8)
        if bracketedPasteMode {
            out.append(contentsOf: EscapeSequences.bracketedPasteEnd)
        }
        return out
    }
}

/// Tuned Obsidian Dark & Quartz Light 256-color ANSI resolver with per-theme cache.
final class MobileTerminalColorPalette {
    private(set) var isDark: Bool = true
    private(set) var epoch: UInt64 = 1
    private var ansiCache: [UIColor?] = Array(repeating: nil, count: 256)

    var defaultBackground = UIColor(red: 0.039, green: 0.047, blue: 0.055, alpha: 1.0)
    var defaultForeground = UIColor(red: 0.93, green: 0.95, blue: 0.94, alpha: 1.0)
    var cursorTint = UIColor(red: 0.78, green: 0.94, blue: 0.42, alpha: 0.90)
    var selectionTint = UIColor(red: 0.50, green: 0.81, blue: 0.86, alpha: 0.28)
    var searchMatchTint = UIColor(red: 0.98, green: 0.76, blue: 0.24, alpha: 0.28)
    var activeSearchMatchTint = UIColor(red: 0.98, green: 0.62, blue: 0.16, alpha: 0.62)

    private static let dark16: [(CGFloat, CGFloat, CGFloat)] = [
        (0.11, 0.13, 0.15), (0.92, 0.36, 0.36), (0.45, 0.86, 0.62), (0.95, 0.72, 0.30),
        (0.38, 0.68, 0.96), (0.76, 0.54, 0.96), (0.35, 0.82, 0.90), (0.85, 0.88, 0.87),
        (0.42, 0.46, 0.49), (1.00, 0.45, 0.45), (0.78, 0.94, 0.42), (1.00, 0.80, 0.38),
        (0.48, 0.76, 1.00), (0.85, 0.66, 1.00), (0.50, 0.81, 0.86), (0.97, 0.98, 0.97),
    ]

    private static let light16: [(CGFloat, CGFloat, CGFloat)] = [
        (0.08, 0.10, 0.13), (0.78, 0.16, 0.19), (0.09, 0.50, 0.25), (0.68, 0.40, 0.02),
        (0.08, 0.38, 0.76), (0.54, 0.20, 0.74), (0.04, 0.45, 0.56), (0.34, 0.39, 0.45),
        (0.44, 0.49, 0.55), (0.84, 0.19, 0.22), (0.12, 0.48, 0.22), (0.76, 0.42, 0.02),
        (0.10, 0.44, 0.85), (0.62, 0.24, 0.82), (0.05, 0.48, 0.60), (0.06, 0.08, 0.11),
    ]

    func invalidate() {
        ansiCache = Array(repeating: nil, count: 256)
        epoch &+= 1
    }

    func applyTheme(isDark: Bool) -> Bool {
        guard isDark != self.isDark else { return false }
        self.isDark = isDark
        if isDark {
            defaultBackground = UIColor(red: 0.039, green: 0.047, blue: 0.055, alpha: 1.0)
            defaultForeground = UIColor(red: 0.93, green: 0.95, blue: 0.94, alpha: 1.0)
            cursorTint = UIColor(red: 0.78, green: 0.94, blue: 0.42, alpha: 0.90)
            selectionTint = UIColor(red: 0.50, green: 0.81, blue: 0.86, alpha: 0.28)
            searchMatchTint = UIColor(red: 0.98, green: 0.76, blue: 0.24, alpha: 0.28)
            activeSearchMatchTint = UIColor(red: 0.98, green: 0.62, blue: 0.16, alpha: 0.62)
        } else {
            defaultBackground = UIColor(red: 0.969, green: 0.973, blue: 0.980, alpha: 1.0)
            defaultForeground = UIColor(red: 0.075, green: 0.098, blue: 0.125, alpha: 1.0)
            cursorTint = UIColor(red: 0.118, green: 0.478, blue: 0.220, alpha: 0.88)
            selectionTint = UIColor(red: 0.055, green: 0.459, blue: 0.569, alpha: 0.22)
            searchMatchTint = UIColor(red: 0.92, green: 0.65, blue: 0.05, alpha: 0.25)
            activeSearchMatchTint = UIColor(red: 0.92, green: 0.48, blue: 0.04, alpha: 0.50)
        }
        invalidate()
        return true
    }

    func resolve(attribute attr: Attribute) -> (fg: UIColor, bg: UIColor?) {
        var fg = uiColor(for: attr.fg, isForeground: true, bold: attr.style.contains(.bold)) ?? defaultForeground
        var bg = uiColor(for: attr.bg, isForeground: false, bold: false)
        if attr.style.contains(.inverse) {
            let invFG = bg ?? defaultBackground
            let invBG = fg
            fg = invFG
            bg = invBG
        }
        if attr.style.contains(.dim) {
            fg = fg.withAlphaComponent(0.62)
        }
        return (fg, bg)
    }

    private func uiColor(for color: Attribute.Color, isForeground: Bool, bold: Bool) -> UIColor? {
        switch color {
        case .defaultColor:
            return isForeground ? defaultForeground : nil
        case .defaultInvertedColor:
            return isForeground ? defaultBackground : nil
        case .trueColor(let r, let g, let b):
            return UIColor(red: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0)
        case .ansi256(let code):
            var idx = Int(code)
            if bold && isForeground && idx < 8 { idx += 8 }
            if idx >= 0 && idx < ansiCache.count, let cached = ansiCache[idx] { return cached }
            let resolved: UIColor
            if idx < 16 {
                let c = isDark ? Self.dark16[idx] : Self.light16[idx]
                resolved = UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1.0)
            } else if idx < 232 {
                let cube = idx - 16
                let levels: [CGFloat] = [0, 0.37, 0.53, 0.69, 0.84, 1.0]
                resolved = UIColor(red: levels[cube / 36], green: levels[(cube % 36) / 6], blue: levels[cube % 6], alpha: 1.0)
            } else {
                let gray = CGFloat(8 + (idx - 232) * 10) / 255.0
                resolved = UIColor(white: gray, alpha: 1.0)
            }
            if idx >= 0 && idx < ansiCache.count { ansiCache[idx] = resolved }
            return resolved
        }
    }
}
#endif
