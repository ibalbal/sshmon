import Foundation

/// Complete data-driven definition for one pixel session character.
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
                    forKey: .poses, in: c, debugDescription: "Unknown sprite pose '\(rawKey)'."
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
        if !darkPaletteOverrides.isEmpty { try c.encode(darkPaletteOverrides, forKey: .darkPaletteOverrides) }
        if !lightPaletteOverrides.isEmpty { try c.encode(lightPaletteOverrides, forKey: .lightPaletteOverrides) }
        let rawPoses = Dictionary(uniqueKeysWithValues: poses.map { ($0.key.rawValue, $0.value) })
        try c.encode(rawPoses, forKey: .poses)
        if reducedMotionWorkingFrameIndex != 1 {
            try c.encode(reducedMotionWorkingFrameIndex, forKey: .reducedMotionWorkingFrameIndex)
        }
    }

    /// Returns the deterministic frame index for `pose` at `tick`.
    /// Every static pose (`.idle`, `.pausedQuota`, `.waiting`, `.completed`, `.offline`) ALWAYS returns `0`.
    public func frameIndex(for pose: PixelSpritePose, tick: Int, reduceMotion: Bool = false) -> Int {
        guard let frames = poses[pose], !frames.isEmpty else { return 0 }
        switch pose {
        case .working:
            if reduceMotion {
                return min(max(0, reducedMotionWorkingFrameIndex), frames.count - 1)
            }
            let count = frames.count
            let mod = tick % count
            return mod >= 0 ? mod : mod + count
        case .idle, .pausedQuota, .waiting, .completed, .offline:
            return 0
        }
    }

    /// Resolves the active `PixelSpriteFrame` for `pose`, `tick`, and Reduce Motion preference.
    public func frame(for pose: PixelSpritePose, tick: Int = 0, reduceMotion: Bool = false) -> PixelSpriteFrame? {
        guard let frames = poses[pose] ?? poses[.idle], !frames.isEmpty else { return nil }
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
