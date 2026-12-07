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
        let raw = try container.decode(String.self)
        self.rawValue = raw
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    // MARK: - Built-in Worker IDs

    public static let coder = PixelSpriteID("coder")
    public static let mechanic = PixelSpriteID("mechanic")
    public static let courier = PixelSpriteID("courier")
    public static let smith = PixelSpriteID("smith")
    public static let archivist = PixelSpriteID("archivist")
    public static let bot = PixelSpriteID("bot")
    public static let captain = PixelSpriteID("captain")
    public static let cat = PixelSpriteID("cat")

    public static let builtInOrder: [PixelSpriteID] = [
        .coder, .mechanic, .courier, .smith, .archivist, .bot, .captain, .cat
    ]
}

/// Visual state pose for a pixel worker character.
///
/// Motion invariant:
/// - Only `.working` loops at 4 Hz (`250ms` per frame).
/// - `.idle`, `.completed`, and `.offline` are strictly static 1-frame poses.
/// - `.waiting` uses a distinct raised-arm silhouette plus high-contrast `!` alert bubble
///   so status is readable without relying on color alone.
public enum PixelSpritePose: String, Codable, CaseIterable, Hashable, Sendable {
    case idle
    case working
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
        case .idle, .completed, .offline:
            return 1...1
        case .working:
            return 1...8
        case .waiting:
            return 1...2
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
        guard raw.allSatisfy({ $0.isHexDigit }) else { return nil }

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
/// and shorthand plain strings (`"My Worker"`) for third-party packs.
public struct PixelSpriteLocalizedText: Codable, Hashable, Sendable {
    public let en: String
    public let zhHans: String

    public init(en: String, zhHans: String) {
        self.en = en
        self.zhHans = zhHans
    }

    private enum CodingKeys: String, CodingKey {
        case en
        case zhHans
        case zhHyphen = "zh-Hans"
        case zh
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

/// Dimensions of a pixel sprite frame (`16×16` standard).
public struct PixelSpriteGridSize: Codable, Hashable, Sendable {
    public let width: Int
    public let height: Int

    public static let standard = PixelSpriteGridSize(width: 16, height: 16)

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

/// Complete data-driven definition for one pixel worker character.
public struct PixelSpriteDefinition: Identifiable, Codable, Hashable, Sendable {
    public let id: PixelSpriteID
    public let displayName: PixelSpriteLocalizedText
    public let roleSummary: PixelSpriteLocalizedText
    public let gridSize: PixelSpriteGridSize
    public let accentHex: String
    public let palette: [String: String]
    public let darkPaletteOverrides: [String: String]
    public let lightPaletteOverrides: [String: String]
    public let poses: [PixelSpritePose: [PixelSpriteFrame]]
    /// Frame index displayed for `.working` when macOS Reduce Motion is enabled.
    public let reducedMotionWorkingFrameIndex: Int

    public init(
        id: PixelSpriteID,
        displayName: PixelSpriteLocalizedText,
        roleSummary: PixelSpriteLocalizedText,
        gridSize: PixelSpriteGridSize = .standard,
        accentHex: String,
        palette: [String: String],
        darkPaletteOverrides: [String: String] = [:],
        lightPaletteOverrides: [String: String] = [:],
        poses: [PixelSpritePose: [PixelSpriteFrame]],
        reducedMotionWorkingFrameIndex: Int = 1
    ) {
        self.id = id
        self.displayName = displayName
        self.roleSummary = roleSummary
        self.gridSize = gridSize
        self.accentHex = accentHex
        self.palette = palette
        self.darkPaletteOverrides = darkPaletteOverrides
        self.lightPaletteOverrides = lightPaletteOverrides
        self.poses = poses
        self.reducedMotionWorkingFrameIndex = reducedMotionWorkingFrameIndex
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, roleSummary, gridSize, accentHex
        case palette, darkPaletteOverrides, lightPaletteOverrides
        case poses, reducedMotionWorkingFrameIndex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(PixelSpriteID.self, forKey: .id)
        displayName = try c.decode(PixelSpriteLocalizedText.self, forKey: .displayName)
        roleSummary = try c.decode(PixelSpriteLocalizedText.self, forKey: .roleSummary)
        gridSize = try c.decodeIfPresent(PixelSpriteGridSize.self, forKey: .gridSize) ?? .standard
        accentHex = try c.decode(String.self, forKey: .accentHex)
        palette = try c.decode([String: String].self, forKey: .palette)
        darkPaletteOverrides = try c.decodeIfPresent([String: String].self, forKey: .darkPaletteOverrides) ?? [:]
        lightPaletteOverrides = try c.decodeIfPresent([String: String].self, forKey: .lightPaletteOverrides) ?? [:]
        let rawPoses = try c.decode([String: [PixelSpriteFrame]].self, forKey: .poses)
        var mapped: [PixelSpritePose: [PixelSpriteFrame]] = [:]
        for (rawKey, frames) in rawPoses {
            guard let pose = PixelSpritePose(rawValue: rawKey) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .poses,
                    in: c,
                    debugDescription: "Unknown sprite pose '\(rawKey)'."
                )
            }
            mapped[pose] = frames
        }
        poses = mapped
        reducedMotionWorkingFrameIndex = try c.decodeIfPresent(Int.self, forKey: .reducedMotionWorkingFrameIndex) ?? 1
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(roleSummary, forKey: .roleSummary)
        try c.encode(gridSize, forKey: .gridSize)
        try c.encode(accentHex, forKey: .accentHex)
        try c.encode(palette, forKey: .palette)
        if !darkPaletteOverrides.isEmpty {
            try c.encode(darkPaletteOverrides, forKey: .darkPaletteOverrides)
        }
        if !lightPaletteOverrides.isEmpty {
            try c.encode(lightPaletteOverrides, forKey: .lightPaletteOverrides)
        }
        var rawPoses: [String: [PixelSpriteFrame]] = [:]
        for (pose, frames) in poses {
            rawPoses[pose.rawValue] = frames
        }
        try c.encode(rawPoses, forKey: .poses)
        if reducedMotionWorkingFrameIndex != 1 {
            try c.encode(reducedMotionWorkingFrameIndex, forKey: .reducedMotionWorkingFrameIndex)
        }
    }

    /// Returns the deterministic frame index for `pose` at `tick`.
    /// `.idle`, `.completed`, and `.offline` ALWAYS resolve to `0`.
    public func frameIndex(
        for pose: PixelSpritePose,
        tick: Int,
        reduceMotion: Bool = false
    ) -> Int {
        guard let frames = poses[pose], !frames.isEmpty else { return 0 }
        switch pose {
        case .working:
            if reduceMotion {
                return min(max(0, reducedMotionWorkingFrameIndex), frames.count - 1)
            }
            let count = frames.count
            let mod = tick % count
            return mod >= 0 ? mod : mod + count
        case .idle, .waiting, .completed, .offline:
            return 0
        }
    }

    /// Resolves the active `PixelSpriteFrame` for `pose`, `tick`, and Reduce Motion preference.
    public func frame(
        for pose: PixelSpritePose,
        tick: Int = 0,
        reduceMotion: Bool = false
    ) -> PixelSpriteFrame? {
        let resolvedFrames = poses[pose] ?? poses[.idle]
        guard let frames = resolvedFrames, !frames.isEmpty else { return nil }
        let idx = frameIndex(for: pose, tick: tick, reduceMotion: reduceMotion)
        return frames[min(idx, frames.count - 1)]
    }
}

/// Extensible collection of `PixelSpriteDefinition` entries loaded from built-in data or JSON.
public struct PixelSpritePack: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let packID: String
    public let displayName: PixelSpriteLocalizedText
    public let author: String?
    public let sprites: [PixelSpriteDefinition]

    public init(
        schemaVersion: Int = PixelSpritePack.currentSchemaVersion,
        packID: String,
        displayName: PixelSpriteLocalizedText,
        author: String? = nil,
        sprites: [PixelSpriteDefinition]
    ) {
        self.schemaVersion = schemaVersion
        self.packID = packID
        self.displayName = displayName
        self.author = author
        self.sprites = sprites
    }
}
