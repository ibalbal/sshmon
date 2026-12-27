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
    public static let defaultOSC52Policy: TerminalOSC52Policy = .confirmToast
    public static let osc52PolicyRecordKey = "airtty.terminal.osc52PolicyRecord"
    private static let osc52PolicySchemaVersion = 2

    private struct OSC52PolicyRecord: Codable, Equatable {
        let schemaVersion: Int
        let policy: String
    }

    private enum DecodedOSC52Record {
        case absent
        case invalid
        case current(TerminalOSC52Policy?)
        case legacy(TerminalOSC52Policy?)
        case future(TerminalOSC52Policy?)
    }

    private enum Key: String {
        case fontFamily, fontSize, lineHeightMultiplier, themeIDLight, themeIDDark
        case ligaturesEnabled, cursorStyle, visualBell, scrollToBottomOnInput
        case osc52Policy, osc52PolicyRecord, scrollbackLines

        var name: String { "airtty.terminal." + rawValue }
    }

    public let defaults: AirTTYPreferences
    public private(set) var version: UInt64 = 0
    private let osc52RecordProtectedFutureSchema: Bool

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
        didSet {
            guard osc52Policy != oldValue else { return }
            if osc52RecordProtectedFutureSchema {
                // Honor the user's change in memory for live sessions without downgrading or
                // overwriting unknown future-schema records stored on disk.
                version &+= 1
                return
            }
            defaults.set(Self.encodeOSC52Record(osc52Policy), forKey: Key.osc52PolicyRecord.name)
            defaults.removeObject(forKey: Key.osc52Policy.name)
            version &+= 1
        }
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
        let loadedOSC52 = Self.loadOSC52Policy(from: defaults)
        osc52Policy = loadedOSC52.policy
        osc52RecordProtectedFutureSchema = loadedOSC52.protectedFutureSchema
        storedScrollback = Self.scrollback(read(.scrollbackLines))
    }

    /// Loads OSC 52 policy from a single atomic versioned preference record (`airtty.terminal.osc52PolicyRecord`):
    /// - Fresh defaults (neither atomic record nor legacy key present) return `.confirmToast` without mutating storage.
    /// - Unversioned legacy `airtty.terminal.osc52Policy` is read-only migration input: `"allow"` migrates once
    ///   to an atomic v2 `.confirmToast` record and `"block"` migrates to an atomic v2 `.block` record before
    ///   removing the legacy key, eliminating any interrupted split-write window.
    /// - Schema version `2` preserves explicit user choices (`.allow`, `.confirmToast`, `.block`).
    /// - Unknown future schema versions (`> 2`) fail closed for `"allow"` in memory and mark disk storage protected
    ///   so neither init nor subsequent in-process edits downgrade or overwrite future-schema data.
    private static func loadOSC52Policy(
        from defaults: AirTTYPreferences
    ) -> (policy: TerminalOSC52Policy, protectedFutureSchema: Bool) {
        switch decodeOSC52Record(from: defaults) {
        case .future(let parsed):
            let effective: TerminalOSC52Policy = (parsed == .block) ? .block : defaultOSC52Policy
            return (effective, true)

        case .current(let parsed):
            return (parsed ?? defaultOSC52Policy, false)

        case .legacy(let parsed):
            let migrated: TerminalOSC52Policy = (parsed == .block) ? .block : defaultOSC52Policy
            defaults.set(encodeOSC52Record(migrated), forKey: Key.osc52PolicyRecord.name)
            defaults.removeObject(forKey: Key.osc52Policy.name)
            return (migrated, false)

        case .invalid:
            let legacyParsed = (defaults.object(forKey: Key.osc52Policy.name) as? String)
                .flatMap(TerminalOSC52Policy.init(rawValue:))
            let recovered: TerminalOSC52Policy = (legacyParsed == .block) ? .block : defaultOSC52Policy
            defaults.set(encodeOSC52Record(recovered), forKey: Key.osc52PolicyRecord.name)
            defaults.removeObject(forKey: Key.osc52Policy.name)
            return (recovered, false)

        case .absent:
            guard let legacyRaw = defaults.object(forKey: Key.osc52Policy.name) as? String else {
                return (defaultOSC52Policy, false)
            }
            let migrated: TerminalOSC52Policy = (TerminalOSC52Policy(rawValue: legacyRaw) == .block)
                ? .block
                : defaultOSC52Policy
            defaults.set(encodeOSC52Record(migrated), forKey: Key.osc52PolicyRecord.name)
            defaults.removeObject(forKey: Key.osc52Policy.name)
            return (migrated, false)
        }
    }

    private static func decodeOSC52Record(from defaults: AirTTYPreferences) -> DecodedOSC52Record {
        guard let raw = defaults.object(forKey: Key.osc52PolicyRecord.name) else {
            return .absent
        }
        guard let data = raw as? Data else { return .invalid }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return .invalid
        }
        guard let dict = object as? [String: Any],
              let version = strictInt(dict["schemaVersion"]) else {
            return .invalid
        }
        let parsedPolicy = (dict["policy"] as? String).flatMap(TerminalOSC52Policy.init(rawValue:))
        if version > osc52PolicySchemaVersion {
            return .future(parsedPolicy)
        }
        if version == osc52PolicySchemaVersion {
            return .current(parsedPolicy)
        }
        return .legacy(parsedPolicy)
    }

    private static func encodeOSC52Record(_ policy: TerminalOSC52Policy) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(
                OSC52PolicyRecord(schemaVersion: osc52PolicySchemaVersion, policy: policy.rawValue)
            )
        } catch {
            preconditionFailure("Failed to encode OSC52PolicyRecord: \(error)")
        }
    }

    private static func strictInt(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let intValue = number.intValue
        guard Double(intValue) == number.doubleValue else { return nil }
        return intValue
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
