import Foundation
import SSHMonShared

/// String-backed sprite identifier so future and third-party JSON sprite packs
/// can register new characters without modifying compiled code.
public struct PixelSpriteID: RawRepresentable, Codable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rawValue = try container.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    // MARK: - Canonical Session Worker IDs (v3)

    public static let mint = PixelSpriteID("mint")
    public static let cobalt = PixelSpriteID("cobalt")
    public static let coral = PixelSpriteID("coral")
    public static let amber = PixelSpriteID("amber")
    public static let violet = PixelSpriteID("violet")
    public static let cyan = PixelSpriteID("cyan")
    public static let gold = PixelSpriteID("gold")
    public static let rose = PixelSpriteID("rose")

    /// Deterministic display & round-robin order across the 8 colorful session workers.
    public static let builtInOrder: [PixelSpriteID] = [
        .mint, .cobalt, .coral, .amber, .violet, .cyan, .gold, .rose
    ]

    // MARK: - Legacy Wave-1 Alias IDs (rawValues preserved for persisted data & Wave-0 callers)

    public static let coder = PixelSpriteID("coder")
    public static let mechanic = PixelSpriteID("mechanic")
    public static let bot = PixelSpriteID("bot")
    public static let cat = PixelSpriteID("cat")
    public static let archivist = PixelSpriteID("archivist")
    public static let courier = PixelSpriteID("courier")
    public static let smith = PixelSpriteID("smith")
    public static let captain = PixelSpriteID("captain")

    /// Seamless mapping from legacy Wave-1 worker IDs to canonical v3 session worker IDs.
    public static let legacyAliases: [PixelSpriteID: PixelSpriteID] = [
        .coder: .mint,
        .mechanic: .cobalt,
        .bot: .coral,
        .cat: .amber,
        .archivist: .violet,
        .courier: .cyan,
        .smith: .gold,
        .captain: .rose
    ]

    /// Resolves legacy Wave-1 IDs to their canonical v3 built-in ID; returns `self` otherwise.
    public func canonicalBuiltInID() -> PixelSpriteID {
        Self.legacyAliases[self] ?? self
    }
}

/// Visual state pose for a session pixel character.
///
/// Motion invariant:
/// - ONLY `.working` loops (~3.85 Hz / `260ms` per frame).
/// - `.idle`, `.pausedQuota`, `.waiting`, `.completed`, and `.offline` are strictly static
///   1-frame poses (`0% CPU`).
/// - Status is always communicated with distinct shapes/badges, never color alone.
public enum PixelSpritePose: String, Codable, CaseIterable, Hashable, Sendable {
    case idle
    case working
    case pausedQuota
    case waiting
    case completed
    case offline

    /// Whether this pose subscribes to the shared animation clock by default.
    public var isAnimated: Bool {
        self == .working
    }

    /// Valid frame count range enforced during sprite pack validation.
    public var allowedFrameCount: ClosedRange<Int> {
        switch self {
        case .working:
            return 1...8
        case .idle, .pausedQuota, .waiting, .completed, .offline:
            return 1...1
        }
    }

    /// Bilingual human-readable status label suitable for VoiceOver and tooltips.
    public func localizedStatusLabel(languageCode: String? = nil) -> String {
        let isChinese = (languageCode ?? L10n.resolvedLanguageCode).lowercased().hasPrefix("zh")
        switch self {
        case .idle:
            return isChinese ? "待机" : "Idle"
        case .working:
            return isChinese ? "运行中" : "Working"
        case .pausedQuota:
            return isChinese ? "等待额度重置" : "Paused waiting for quota"
        case .waiting:
            return isChinese ? "等待输入" : "Waiting for input"
        case .completed:
            return isChinese ? "已完成" : "Completed"
        case .offline:
            return isChinese ? "离线" : "Offline"
        }
    }
}

/// Target surface brightness used to select outline/accent overrides and adaptive edge rim.
public enum PixelSpriteAppearance: String, Codable, Hashable, Sendable {
    case dark
    case light

    /// Reference sidebar backdrop color (`#1B1E22` dark, `#EEF0F4` light).
    public var referenceBackdrop: PixelRGBA {
        switch self {
        case .dark:
            return PixelRGBA(r: 0x1B, g: 0x1E, b: 0x22, a: 0xFF)
        case .light:
            return PixelRGBA(r: 0xEE, g: 0xF0, b: 0xF4, a: 0xFF)
        }
    }
}

/// Straight-alpha 8-bit sRGB pixel color.
public struct PixelRGBA: Codable, Hashable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8
    public let a: UInt8

    public static let clear = PixelRGBA(r: 0, g: 0, b: 0, a: 0)

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// Parses `#RGB`, `#RRGGBB`, or `#RRGGBBAA` (leading `#` optional).
    public init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard raw.allSatisfy(\.isHexDigit) else { return nil }

        switch raw.count {
        case 3:
            let chars = Array(raw)
            guard let r4 = UInt8(String([chars[0], chars[0]]), radix: 16),
                  let g4 = UInt8(String([chars[1], chars[1]]), radix: 16),
                  let b4 = UInt8(String([chars[2], chars[2]]), radix: 16) else { return nil }
            self.init(r: r4, g: g4, b: b4, a: 255)
        case 6:
            guard let value = UInt32(raw, radix: 16) else { return nil }
            self.init(
                r: UInt8((value >> 16) & 0xFF),
                g: UInt8((value >> 8) & 0xFF),
                b: UInt8(value & 0xFF),
                a: 255
            )
        case 8:
            guard let value = UInt32(raw, radix: 16) else { return nil }
            self.init(
                r: UInt8((value >> 24) & 0xFF),
                g: UInt8((value >> 16) & 0xFF),
                b: UInt8((value >> 8) & 0xFF),
                a: UInt8(value & 0xFF)
            )
        default:
            return nil
        }
    }

    public var hexString: String {
        if a == 255 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    /// Relative WCAG sRGB luminance in `[0, 1]`.
    public var relativeLuminance: Double {
        func linearize(_ channel: UInt8) -> Double {
            let s = Double(channel) / 255.0
            return s <= 0.04045 ? (s / 12.92) : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// WCAG 2.1 contrast ratio against another opaque color (`1.0` to `21.0`).
    public func contrastRatio(against other: PixelRGBA) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// Clean bilingual label supporting both structured JSON (`{"en": "...", "zh-Hans": "..."}`)
/// and shorthand plain strings (`"My Buddy"`) for third-party packs.
public struct PixelSpriteLocalizedText: Codable, Hashable, Sendable {
    public let en: String
    public let zhHans: String

    public init(en: String, zhHans: String) {
        self.en = en
        self.zhHans = zhHans
    }

    private enum CodingKeys: String, CodingKey {
        case en, zhHans, zh
        case zhHyphen = "zh-Hans"
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let plain = try? single.decode(String.self) {
            self.en = plain
            self.zhHans = plain
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedEn = try container.decodeIfPresent(String.self, forKey: .en)
        let decodedZh = try container.decodeIfPresent(String.self, forKey: .zhHans)
            ?? container.decodeIfPresent(String.self, forKey: .zhHyphen)
            ?? container.decodeIfPresent(String.self, forKey: .zh)
        guard let fallback = decodedEn ?? decodedZh else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Expected 'en' or 'zh-Hans' text.")
            )
        }
        self.en = decodedEn ?? fallback
        self.zhHans = decodedZh ?? fallback
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(en, forKey: .en)
        try container.encode(zhHans, forKey: .zhHyphen)
    }

    public func localized(languageCode: String? = nil) -> String {
        let code = (languageCode ?? L10n.resolvedLanguageCode).lowercased()
        return code.hasPrefix("zh") ? zhHans : en
    }
}

/// Dimensions of a pixel sprite frame (`12×12` standard; custom JSON packs allow square `8...16`).
public struct PixelSpriteGridSize: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public static let standard = PixelSpriteGridSize(width: 12, height: 12)
    public static let supportedDimensionRange: ClosedRange<Int> = 8...16

    public var isSupportedCustomGrid: Bool {
        width == height && Self.supportedDimensionRange.contains(width)
    }

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// One string-grid frame (`height` rows of `width` single-character palette keys; `.` or space = transparent).
public struct PixelSpriteFrame: Codable, Hashable, Sendable {
    public let rows: [String]

    public init(_ rows: [String]) {
        self.rows = rows
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rows = try container.decode([String].self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rows)
    }
}
