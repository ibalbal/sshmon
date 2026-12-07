import Foundation

/// Thread-safe registry of built-in and dynamically loaded JSON pixel sprite packs.
public final class PixelSpriteRegistry: @unchecked Sendable {
    public static let maxPackByteSize = 512 * 1024
    public static let maxSpritesPerPack = 64
    public static let maxPaletteColorsPerSprite = 64
    public static let maxIdentifierLength = 64

    public static let shared = PixelSpriteRegistry()

    private let lock = NSLock()
    private var packs: [PixelSpritePack] = []
    private var orderedIDs: [PixelSpriteID] = []
    private var spritesByID: [PixelSpriteID: PixelSpriteDefinition] = [:]
    private var _revision: UInt64 = 1
    private let builtInIDs: Set<PixelSpriteID>
    private let builtInPackID: String

    public init(builtInPack: PixelSpritePack = PixelSpriteCatalog.builtInPack) {
        self.builtInPackID = builtInPack.packID
        self.builtInIDs = Set(builtInPack.sprites.map(\.id))
        installUnlocked(builtInPack)
    }

    // MARK: - Queries

    /// Monotonic counter incremented whenever packs are loaded, replaced, or unloaded.
    /// Renderers use this in O(1) cache keys to automatically drop stale sprites.
    public var revision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _revision
    }

    /// All currently registered sprites in deterministic display order.
    public var allSprites: [PixelSpriteDefinition] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.compactMap { spritesByID[$0] }
    }

    /// All currently loaded sprite packs (built-in pack first).
    public var loadedPacks: [PixelSpritePack] {
        lock.lock()
        defer { lock.unlock() }
        return packs
    }

    /// Looks up a sprite by strongly typed identifier.
    public func sprite(for id: PixelSpriteID?) -> PixelSpriteDefinition? {
        guard let id else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return spritesByID[id]
    }

    /// Looks up a sprite by raw string identifier.
    public func sprite(forRawID rawID: String?) -> PixelSpriteDefinition? {
        guard let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return sprite(for: PixelSpriteID(trimmed))
    }

    /// Resolves an explicit optional `spriteID`, falling back to `defaultSpriteID(...)`
    /// and finally the built-in `coder` character if an unknown pack ID is referenced.
    public func resolveSprite(
        id: String?,
        isLocal: Bool = false,
        isPeerDirect: Bool = false,
        isJump: Bool = false,
        nameHint: String = ""
    ) -> PixelSpriteDefinition {
        if let explicit = sprite(forRawID: id) {
            return explicit
        }
        let fallbackID = Self.defaultSpriteID(
            isLocal: isLocal,
            isPeerDirect: isPeerDirect,
            isJump: isJump,
            nameHint: nameHint
        )
        return sprite(for: fallbackID)
            ?? sprite(for: .coder)
            ?? PixelSpriteCatalog.coder
    }

    // MARK: - Extensible Pack Loading

    /// Decodes, strictly validates, and atomically registers a JSON sprite pack.
    @discardableResult
    public func loadPack(
        fromJSON data: Data,
        allowOverridingBuiltIn: Bool = false
    ) throws -> PixelSpritePack {
        guard data.count <= Self.maxPackByteSize else {
            throw PixelSpriteValidationError.payloadTooLarge(bytes: data.count, maxBytes: Self.maxPackByteSize)
        }
        let pack: PixelSpritePack
        do {
            pack = try JSONDecoder().decode(PixelSpritePack.self, from: data)
        } catch {
            throw PixelSpriteValidationError.invalidJSON(error.localizedDescription)
        }
        try registerPack(pack, allowOverridingBuiltIn: allowOverridingBuiltIn)
        return pack
    }

    /// Validates and atomically installs an in-memory `PixelSpritePack`.
    public func registerPack(
        _ pack: PixelSpritePack,
        allowOverridingBuiltIn: Bool = false
    ) throws {
        try Self.validate(pack: pack)

        lock.lock()
        defer { lock.unlock() }

        guard pack.packID != builtInPackID else {
            throw PixelSpriteValidationError.cannotReplaceBuiltInPack(pack.packID)
        }

        if !allowOverridingBuiltIn {
            for sprite in pack.sprites where builtInIDs.contains(sprite.id) {
                throw PixelSpriteValidationError.cannotOverrideBuiltInSprite(sprite.id.rawValue)
            }
        }

        // Replace existing pack with the same packID cleanly.
        if let existingIndex = packs.firstIndex(where: { $0.packID == pack.packID }) {
            packs[existingIndex] = pack
            rebuildIndexUnlocked()
        } else {
            installUnlocked(pack)
        }
        _revision &+= 1
    }

    /// Removes a previously loaded custom pack. The built-in pack cannot be unloaded.
    @discardableResult
    public func unloadPack(packID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard packID != builtInPackID,
              let index = packs.firstIndex(where: { $0.packID == packID }) else {
            return false
        }
        packs.remove(at: index)
        rebuildIndexUnlocked()
        _revision &+= 1
        return true
    }

    /// Discards all custom packs, keeping only the built-in pack.
    public func resetToBuiltIn() {
        lock.lock()
        defer { lock.unlock() }
        let before = packs.count
        packs = packs.filter { $0.packID == builtInPackID }
        if packs.count != before {
            rebuildIndexUnlocked()
            _revision &+= 1
        }
    }

    // MARK: - Validation

    public static func validate(pack: PixelSpritePack) throws {
        guard pack.schemaVersion == PixelSpritePack.currentSchemaVersion else {
            throw PixelSpriteValidationError.unsupportedSchemaVersion(pack.schemaVersion)
        }
        guard isValidIdentifier(pack.packID) else {
            throw PixelSpriteValidationError.invalidPackID(pack.packID)
        }
        guard !pack.sprites.isEmpty else {
            throw PixelSpriteValidationError.emptyPack
        }
        guard pack.sprites.count <= maxSpritesPerPack else {
            throw PixelSpriteValidationError.tooManySprites(count: pack.sprites.count, maxCount: maxSpritesPerPack)
        }

        var seenIDs = Set<PixelSpriteID>()
        for sprite in pack.sprites {
            guard isValidIdentifier(sprite.id.rawValue) else {
                throw PixelSpriteValidationError.invalidSpriteID(sprite.id.rawValue)
            }
            guard seenIDs.insert(sprite.id).inserted else {
                throw PixelSpriteValidationError.duplicateSpriteID(sprite.id.rawValue)
            }
            try validate(sprite: sprite)
        }
    }

    public static func validate(sprite: PixelSpriteDefinition) throws {
        let id = sprite.id.rawValue
        guard sprite.gridSize == .standard else {
            throw PixelSpriteValidationError.unsupportedGridSize(
                spriteID: id,
                width: sprite.gridSize.width,
                height: sprite.gridSize.height
            )
        }
        guard PixelRGBA(hex: sprite.accentHex) != nil else {
            throw PixelSpriteValidationError.invalidAccentHex(spriteID: id, value: sprite.accentHex)
        }

        try validatePalette(sprite.palette, spriteID: id)
        try validatePalette(sprite.darkPaletteOverrides, spriteID: id)
        try validatePalette(sprite.lightPaletteOverrides, spriteID: id)

        let combinedKeys = Set(sprite.palette.keys)
            .union(sprite.darkPaletteOverrides.keys)
            .union(sprite.lightPaletteOverrides.keys)
        guard combinedKeys.count <= maxPaletteColorsPerSprite else {
            throw PixelSpriteValidationError.tooManyPaletteColors(
                spriteID: id,
                count: combinedKeys.count,
                maxCount: maxPaletteColorsPerSprite
            )
        }

        let validChars = Set(sprite.palette.keys.compactMap(\.first))
        for pose in PixelSpritePose.allCases {
            guard let frames = sprite.poses[pose] else {
                throw PixelSpriteValidationError.missingRequiredPose(spriteID: id, pose: pose)
            }
            let allowed = pose.allowedFrameCount
            guard allowed.contains(frames.count) else {
                throw PixelSpriteValidationError.invalidFrameCount(
                    spriteID: id,
                    pose: pose,
                    count: frames.count,
                    allowed: allowed
                )
            }
            for (frameIndex, frame) in frames.enumerated() {
                guard frame.rows.count == sprite.gridSize.height else {
                    throw PixelSpriteValidationError.invalidFrameHeight(
                        spriteID: id,
                        pose: pose,
                        frameIndex: frameIndex,
                        actual: frame.rows.count,
                        expected: sprite.gridSize.height
                    )
                }
                for (rowIndex, row) in frame.rows.enumerated() {
                    guard row.count == sprite.gridSize.width else {
                        throw PixelSpriteValidationError.invalidFrameWidth(
                            spriteID: id,
                            pose: pose,
                            frameIndex: frameIndex,
                            rowIndex: rowIndex,
                            actual: row.count,
                            expected: sprite.gridSize.width
                        )
                    }
                    for (colIndex, ch) in row.enumerated() {
                        if ch == "." || ch == " " { continue }
                        guard validChars.contains(ch) else {
                            throw PixelSpriteValidationError.unknownPaletteKey(
                                spriteID: id,
                                pose: pose,
                                frameIndex: frameIndex,
                                rowIndex: rowIndex,
                                columnIndex: colIndex,
                                key: String(ch)
                            )
                        }
                    }
                }
            }
        }
    }

    private static func validatePalette(_ map: [String: String], spriteID: String) throws {
        for (key, value) in map {
            guard key.count == 1,
                  key.unicodeScalars.count == 1,
                  let ch = key.first,
                  ch != ".",
                  !ch.isWhitespace,
                  !ch.isNewline else {
                throw PixelSpriteValidationError.invalidPaletteKey(spriteID: spriteID, key: key)
            }
            guard PixelRGBA(hex: value) != nil else {
                throw PixelSpriteValidationError.invalidPaletteHex(spriteID: spriteID, key: key, value: value)
            }
        }
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= maxIdentifierLength else { return false }
        guard let first = value.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first),
              first.isASCII else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (
                (scalar >= "a" && scalar <= "z") ||
                (scalar >= "0" && scalar <= "9") ||
                scalar == "-" || scalar == "_" || scalar == "."
            )
        }
    }

    // MARK: - Smart Role Defaults

    private static let smithTokens: Set<String> = [
        "gpu", "cuda", "build", "builder", "ci", "runner", "forge", "compile", "jenkins", "gitlab"
    ]
    private static let archivistTokens: Set<String> = [
        "db", "database", "pg", "postgres", "postgresql", "mysql", "mariadb",
        "redis", "mongo", "mongodb", "s3", "minio", "nas", "storage", "backup", "vault"
    ]
    private static let botTokens: Set<String> = [
        "bot", "ai", "agent", "llm", "ml", "inference", "ollama", "vllm", "claude", "codex", "copilot", "mcp"
    ]
    private static let captainTokens: Set<String> = [
        "gw", "gateway", "jump", "jumphost", "bastion", "edge", "proxy", "relay", "router", "ingress", "vpn", "nat"
    ]

    /// Assigns a smart default character based on hostname/display-name keywords and transport role.
    public static func defaultSpriteID(
        isLocal: Bool = false,
        isPeerDirect: Bool = false,
        isJump: Bool = false,
        nameHint: String = ""
    ) -> PixelSpriteID {
        let tokens = tokenizeHint(nameHint)
        if !tokens.isEmpty {
            if matches(tokens, exact: smithTokens, substrings: ["build", "cuda", "jenkins", "gitlab"]) {
                return .smith
            }
            if matches(tokens, exact: archivistTokens, substrings: ["postgres", "mysql", "mariadb", "redis", "mongo", "minio", "storage", "backup", "database"]) {
                return .archivist
            }
            if matches(tokens, exact: botTokens, substrings: ["agent", "ollama", "inference", "copilot", "claude", "codex"]) {
                return .bot
            }
            if matches(tokens, exact: captainTokens, substrings: ["gateway", "jumphost", "bastion", "ingress", "router", "proxy"]) {
                return .captain
            }
        }
        if isJump {
            return .captain
        }
        if isLocal {
            return .coder
        }
        if isPeerDirect {
            return .courier
        }
        return .mechanic
    }

    private static func tokenizeHint(_ hint: String) -> [String] {
        guard !hint.isEmpty else { return [] }
        // Split camelCase boundaries as well as punctuation/whitespace (e.g. "prodGPU01" -> ["prod", "gpu01"]).
        var normalized = String()
        normalized.reserveCapacity(hint.count + 4)
        var prevWasLower = false
        for ch in hint {
            if ch.isLetter && ch.isUppercase && prevWasLower {
                normalized.append(" ")
            }
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                normalized.append(ch.lowercased())
                prevWasLower = ch.isLetter && ch.isLowercase
            } else {
                normalized.append(" ")
                prevWasLower = false
            }
        }
        return normalized.split(separator: " ").map(String.init)
    }

    private static func matches(_ tokens: [String], exact: Set<String>, substrings: [String]) -> Bool {
        for token in tokens {
            if exact.contains(token) {
                return true
            }
            let stripped = String(token.reversed().drop(while: \.isNumber).reversed())
            if !stripped.isEmpty && exact.contains(stripped) {
                return true
            }
            for sub in substrings where token.contains(sub) {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Mutation

    private func installUnlocked(_ pack: PixelSpritePack) {
        packs.append(pack)
        for sprite in pack.sprites {
            if spritesByID[sprite.id] == nil {
                orderedIDs.append(sprite.id)
            }
            spritesByID[sprite.id] = sprite
        }
    }

    private func rebuildIndexUnlocked() {
        orderedIDs.removeAll(keepingCapacity: true)
        spritesByID.removeAll(keepingCapacity: true)
        for pack in packs {
            for sprite in pack.sprites {
                if spritesByID[sprite.id] == nil {
                    orderedIDs.append(sprite.id)
                }
                spritesByID[sprite.id] = sprite
            }
        }
    }
}

public extension ServerDefinition {
    /// Smart default sprite ID inferred from this node's name, host, and route type.
    var resolvedDefaultSpriteID: PixelSpriteID {
        let combinedHint = "\(name) \(host)"
        return PixelSpriteRegistry.defaultSpriteID(
            isLocal: false,
            isPeerDirect: isPeerDirect,
            isJump: jumpChannelID != nil,
            nameHint: combinedHint
        )
    }

    /// Effective sprite ID honoring any valid explicit `spriteID` override before falling back to auto-assignment.
    func effectiveSpriteID(in registry: PixelSpriteRegistry = .shared) -> PixelSpriteID {
        if let explicit = registry.sprite(forRawID: spriteID) {
            return explicit.id
        }
        return resolvedDefaultSpriteID
    }
}
