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

    /// Builds the effective character -> RGBA palette for `appearance` and contrast setting.
    public func resolvedPalette(
        for appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false
    ) -> [Character: PixelRGBA] {
        var merged = palette
        let overrides = appearance == .dark ? darkPaletteOverrides : lightPaletteOverrides
        for (k, v) in overrides {
            merged[k] = v
        }

        var result: [Character: PixelRGBA] = [:]
        result.reserveCapacity(merged.count)
        for (key, hex) in merged {
            guard key.count == 1, let ch = key.first, let rgba = PixelRGBA(hex: hex) else { continue }
            result[ch] = increasedContrast ? Self.boostedContrast(rgba, appearance: appearance) : rgba
        }
        return result
    }

    /// Rasterizes a frame into premultiplied-ready straight RGBA bytes (`width * height * 4`).
    ///
    /// When `adaptiveRim` is enabled, transparent pixels orthogonally adjacent to low-contrast
    /// silhouette edge pixels receive a subtle translucent contrast rim so dark outlines never
    /// disappear on `#1B1E22` and bright cream/white edges stay crisp on `#EEF0F4`.
    public func rasterizeRGBA(
        pose: PixelSpritePose,
        frameIndex: Int,
        appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false,
        adaptiveRim: Bool = true
    ) -> [UInt8] {
        let width = gridSize.width
        let height = gridSize.height
        let pixelCount = width * height
        var pixels = Array(repeating: PixelRGBA.clear, count: pixelCount)

        if let frames = poses[pose] ?? poses[.idle], !frames.isEmpty {
            let safeIndex = min(max(0, frameIndex), frames.count - 1)
            let frame = frames[safeIndex]
            let lut = resolvedPalette(for: appearance, increasedContrast: increasedContrast)
            for (y, row) in frame.rows.prefix(height).enumerated() {
                for (x, ch) in row.prefix(width).enumerated() {
                    guard ch != "." && ch != " " else { continue }
                    if let color = lut[ch] {
                        pixels[y * width + x] = color
                    }
                }
            }
        }

        if adaptiveRim {
            let backdrop = appearance.referenceBackdrop
            let minContrast: Double = increasedContrast ? 2.8 : 1.95
            let rimColor: PixelRGBA = {
                switch (appearance, increasedContrast, pose == .offline) {
                case (.dark, true, _):
                    return PixelRGBA(r: 0xDC, g: 0xE6, b: 0xF5, a: 0x7A)
                case (.dark, false, true):
                    return PixelRGBA(r: 0xB8, g: 0xCA, b: 0xE0, a: 0x3C)
                case (.dark, false, false):
                    return PixelRGBA(r: 0xC6, g: 0xD8, b: 0xEE, a: 0x2C)
                case (.light, true, _):
                    return PixelRGBA(r: 0x14, g: 0x1C, b: 0x2A, a: 0x6A)
                case (.light, false, true):
                    return PixelRGBA(r: 0x2C, g: 0x36, b: 0x46, a: 0x2A)
                case (.light, false, false):
                    return PixelRGBA(r: 0x1A, g: 0x24, b: 0x36, a: 0x28)
                }
            }()

            let source = pixels
            let neighbors = [(-1, 0), (1, 0), (0, -1), (0, 1)]
            for y in 0..<height {
                for x in 0..<width {
                    let idx = y * width + x
                    guard source[idx].a == 0 else { continue }
                    var needsRim = false
                    for (dx, dy) in neighbors {
                        let nx = x + dx
                        let ny = y + dy
                        guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                        let neighbor = source[ny * width + nx]
                        guard neighbor.a >= 200 else { continue }
                        if neighbor.contrastRatio(against: backdrop) < minContrast {
                            needsRim = true
                            break
                        }
                    }
                    if needsRim {
                        pixels[idx] = rimColor
                    }
                }
            }
        }

        var bytes = [UInt8](repeating: 0, count: pixelCount * 4)
        for i in 0..<pixelCount {
            let p = pixels[i]
            let base = i * 4
            // Premultiplied RGBA8888 matches CGImageAlphaInfo.premultipliedLast.
            if p.a == 255 {
                bytes[base] = p.r
                bytes[base + 1] = p.g
                bytes[base + 2] = p.b
                bytes[base + 3] = 255
            } else if p.a > 0 {
                let alpha = UInt16(p.a)
                bytes[base] = UInt8((UInt16(p.r) * alpha + 127) / 255)
                bytes[base + 1] = UInt8((UInt16(p.g) * alpha + 127) / 255)
                bytes[base + 2] = UInt8((UInt16(p.b) * alpha + 127) / 255)
                bytes[base + 3] = p.a
            }
        }
        return bytes
    }

    private static func boostedContrast(_ c: PixelRGBA, appearance: PixelSpriteAppearance) -> PixelRGBA {
        guard c.a > 0 else { return c }
        let lum = c.relativeLuminance
        switch appearance {
        case .dark:
            // Keep very dark ink dark, gently brighten mid/light pixels against #1B1E22.
            if lum < 0.04 { return c }
            let lift: Double = 1.12
            return PixelRGBA(
                r: UInt8(min(255, Int((Double(c.r) * lift).rounded()))),
                g: UInt8(min(255, Int((Double(c.g) * lift).rounded()))),
                b: UInt8(min(255, Int((Double(c.b) * lift).rounded()))),
                a: c.a
            )
        case .light:
            // Keep pure white speculars bright, gently deepen mid/dark tones against #EEF0F4.
            if lum > 0.88 { return c }
            let factor: Double = 0.88
            return PixelRGBA(
                r: UInt8(max(0, Int((Double(c.r) * factor).rounded()))),
                g: UInt8(max(0, Int((Double(c.g) * factor).rounded()))),
                b: UInt8(max(0, Int((Double(c.b) * factor).rounded()))),
                a: c.a
            )
        }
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

/// Structured validation failures thrown by `PixelSpriteRegistry.loadPack(fromJSON:)`.
public enum PixelSpriteValidationError: Error, LocalizedError, Equatable, Sendable {
    case payloadTooLarge(bytes: Int, maxBytes: Int)
    case invalidJSON(String)
    case unsupportedSchemaVersion(Int)
    case invalidPackID(String)
    case emptyPack
    case tooManySprites(count: Int, maxCount: Int)
    case duplicateSpriteID(String)
    case cannotReplaceBuiltInPack(String)
    case cannotOverrideBuiltInSprite(String)
    case invalidSpriteID(String)
    case unsupportedGridSize(spriteID: String, width: Int, height: Int)
    case invalidAccentHex(spriteID: String, value: String)
    case tooManyPaletteColors(spriteID: String, count: Int, maxCount: Int)
    case invalidPaletteKey(spriteID: String, key: String)
    case invalidPaletteHex(spriteID: String, key: String, value: String)
    case missingRequiredPose(spriteID: String, pose: PixelSpritePose)
    case invalidFrameCount(spriteID: String, pose: PixelSpritePose, count: Int, allowed: ClosedRange<Int>)
    case invalidFrameHeight(spriteID: String, pose: PixelSpritePose, frameIndex: Int, actual: Int, expected: Int)
    case invalidFrameWidth(spriteID: String, pose: PixelSpritePose, frameIndex: Int, rowIndex: Int, actual: Int, expected: Int)
    case unknownPaletteKey(spriteID: String, pose: PixelSpritePose, frameIndex: Int, rowIndex: Int, columnIndex: Int, key: String)

    public var errorDescription: String? {
        switch self {
        case let .payloadTooLarge(bytes, maxBytes):
            return "Sprite pack payload (\(bytes) bytes) exceeds limit of \(maxBytes) bytes."
        case let .invalidJSON(detail):
            return "Invalid sprite pack JSON: \(detail)"
        case let .unsupportedSchemaVersion(version):
            return "Unsupported sprite pack schema version \(version)."
        case let .invalidPackID(id):
            return "Invalid sprite pack identifier '\(id)'."
        case .emptyPack:
            return "Sprite pack contains no sprites."
        case let .tooManySprites(count, maxCount):
            return "Sprite pack contains \(count) sprites (limit \(maxCount))."
        case let .duplicateSpriteID(id):
            return "Duplicate sprite identifier '\(id)' in pack."
        case let .cannotReplaceBuiltInPack(id):
            return "Sprite pack cannot replace built-in pack '\(id)'."
        case let .cannotOverrideBuiltInSprite(id):
            return "Sprite pack cannot override built-in sprite '\(id)'."
        case let .invalidSpriteID(id):
            return "Invalid sprite identifier '\(id)'."
        case let .unsupportedGridSize(spriteID, width, height):
            return "Sprite '\(spriteID)' uses unsupported grid size \(width)×\(height) (expected 16×16)."
        case let .invalidAccentHex(spriteID, value):
            return "Sprite '\(spriteID)' has invalid accent hex '\(value)'."
        case let .tooManyPaletteColors(spriteID, count, maxCount):
            return "Sprite '\(spriteID)' defines \(count) palette colors (limit \(maxCount))."
        case let .invalidPaletteKey(spriteID, key):
            return "Sprite '\(spriteID)' has invalid palette key '\(key)'."
        case let .invalidPaletteHex(spriteID, key, value):
            return "Sprite '\(spriteID)' has invalid hex color '\(value)' for key '\(key)'."
        case let .missingRequiredPose(spriteID, pose):
            return "Sprite '\(spriteID)' is missing required pose '\(pose.rawValue)'."
        case let .invalidFrameCount(spriteID, pose, count, allowed):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' has \(count) frames (expected \(allowed.lowerBound)...\(allowed.upperBound))."
        case let .invalidFrameHeight(spriteID, pose, frameIndex, actual, expected):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) has \(actual) rows (expected \(expected))."
        case let .invalidFrameWidth(spriteID, pose, frameIndex, rowIndex, actual, expected):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) row \(rowIndex) has width \(actual) (expected \(expected))."
        case let .unknownPaletteKey(spriteID, pose, frameIndex, rowIndex, columnIndex, key):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) (\(columnIndex),\(rowIndex)) references unknown palette key '\(key)'."
        }
    }
}
