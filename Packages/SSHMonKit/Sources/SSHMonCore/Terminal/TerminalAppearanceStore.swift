import SSHMonShared
// Shared preferences from SSHTerminalAppearance, SSHTerminalSession+Appearance and LocalPTYSession.
import Foundation
import Observation

/// Matches the six DECSCUSR variants supported by TerminalOptions.
public enum TerminalCursorStyle: String, CaseIterable, Codable, Sendable {
    case blinkBlock, steadyBlock, blinkUnderline, steadyUnderline, blinkBar, steadyBar
}

/// From SSHTerminalSessionTypes.TerminalOSC52Policy.
public enum TerminalOSC52Policy: String, CaseIterable, Codable, Sendable {
    case allow, confirmToast, block
}

@MainActor @Observable
public final class TerminalAppearanceStore {
    private enum Key: String {
        case fontFamily, fontSize, lineHeightMultiplier, themeIDLight, themeIDDark
        case ligaturesEnabled, cursorStyle, visualBell, scrollToBottomOnInput, osc52Policy, scrollbackLines

        var name: String { "airtty.terminal." + rawValue }
    }

    public let defaults: AirTTYPreferences
    public private(set) var version: UInt64 = 0

    public var fontFamily: String {
        didSet { persist(.fontFamily, fontFamily, replacing: oldValue) }
    }
    public var themeIDLight: String {
        didSet { persist(.themeIDLight, themeIDLight, replacing: oldValue) }
    }
    public var themeIDDark: String {
        didSet { persist(.themeIDDark, themeIDDark, replacing: oldValue) }
    }
    public var ligaturesEnabled: Bool {
        didSet { persist(.ligaturesEnabled, ligaturesEnabled, replacing: oldValue) }
    }
    public var scrollToBottomOnInput: Bool {
        didSet { persist(.scrollToBottomOnInput, scrollToBottomOnInput, replacing: oldValue) }
    }
    public var visualBell: Bool {
        didSet { persist(.visualBell, visualBell, replacing: oldValue) }
    }
    public var cursorStyle: TerminalCursorStyle {
        didSet { persist(.cursorStyle, cursorStyle.rawValue, replacing: oldValue.rawValue) }
    }
    public var osc52Policy: TerminalOSC52Policy {
        didSet { persist(.osc52Policy, osc52Policy.rawValue, replacing: oldValue.rawValue) }
    }

    // Normalize before Observation sees a change, including assignments outside the valid range.
    private var storedFontSize: Double {
        didSet { persist(.fontSize, storedFontSize, replacing: oldValue) }
    }
    public var fontSize: Double {
        get { storedFontSize }
        set { storedFontSize = Self.fontSize(newValue) }
    }
    private var storedLineHeight: Double {
        didSet { persist(.lineHeightMultiplier, storedLineHeight, replacing: oldValue) }
    }
    public var lineHeightMultiplier: Double {
        get { storedLineHeight }
        set { storedLineHeight = Self.lineHeight(newValue) }
    }
    private var storedScrollback: Int {
        didSet { persist(.scrollbackLines, storedScrollback, replacing: oldValue) }
    }
    public var scrollbackLines: Int {
        get { storedScrollback }
        set { storedScrollback = Self.scrollback(newValue) }
    }

    public init(defaults: AirTTYPreferences) {
        self.defaults = defaults
        func read<Value>(_ key: Key) -> Value? { defaults.object(forKey: key.name) as? Value }
        fontFamily = read(.fontFamily) ?? "auto"
        storedFontSize = Self.fontSize(read(.fontSize))
        storedLineHeight = Self.lineHeight(read(.lineHeightMultiplier))
        themeIDLight = read(.themeIDLight) ?? "adaptive"
        themeIDDark = read(.themeIDDark) ?? "adaptive"
        ligaturesEnabled = read(.ligaturesEnabled) ?? true
        cursorStyle = read(.cursorStyle).flatMap(TerminalCursorStyle.init(rawValue:)) ?? .blinkBar
        scrollToBottomOnInput = read(.scrollToBottomOnInput) ?? true
        visualBell = read(.visualBell) ?? true
        osc52Policy = read(.osc52Policy).flatMap(TerminalOSC52Policy.init(rawValue:)) ?? .allow
        storedScrollback = Self.scrollback(read(.scrollbackLines))
    }

    private func persist<Value: Equatable>(_ key: Key, _ value: Value, replacing old: Value) {
        guard value != old else { return }
        defaults.set(value, forKey: key.name)
        version &+= 1
    }

    private static func fontSize(_ size: Double?) -> Double {
        guard let size, size.isFinite else { return 13 }
        return min(22, max(10, size))
    }

    private static func lineHeight(_ height: Double?) -> Double {
        guard let height, height.isFinite else { return 1.12 }
        return min(1.5, max(1, height))
    }

    private static func scrollback(_ lines: Int?) -> Int {
        min(100_000, max(1_000, lines ?? 10_000))
    }
}
