import Foundation

extension PixelSpriteRegistry {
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
        guard sprite.gridSize.isSupportedCustomGrid else {
            throw PixelSpriteValidationError.unsupportedGridSize(
                spriteID: id, width: sprite.gridSize.width, height: sprite.gridSize.height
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
                spriteID: id, count: combinedKeys.count, maxCount: maxPaletteColorsPerSprite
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
                    spriteID: id, pose: pose, count: frames.count, allowed: allowed
                )
            }
            for (frameIndex, frame) in frames.enumerated() {
                guard frame.rows.count == sprite.gridSize.height else {
                    throw PixelSpriteValidationError.invalidFrameHeight(
                        spriteID: id, pose: pose, frameIndex: frameIndex,
                        actual: frame.rows.count, expected: sprite.gridSize.height
                    )
                }
                for (rowIndex, row) in frame.rows.enumerated() {
                    guard row.count == sprite.gridSize.width else {
                        throw PixelSpriteValidationError.invalidFrameWidth(
                            spriteID: id, pose: pose, frameIndex: frameIndex,
                            rowIndex: rowIndex, actual: row.count, expected: sprite.gridSize.width
                        )
                    }
                    for (colIndex, ch) in row.enumerated() where ch != "." && ch != " " {
                        guard validChars.contains(ch) else {
                            throw PixelSpriteValidationError.unknownPaletteKey(
                                spriteID: id, pose: pose, frameIndex: frameIndex,
                                rowIndex: rowIndex, columnIndex: colIndex, key: String(ch)
                            )
                        }
                    }
                }
            }
        }
    }

    private static func validatePalette(_ map: [String: String], spriteID: String) throws {
        for (key, value) in map {
            guard key.count == 1, key.unicodeScalars.count == 1,
                  let ch = key.first, ch != ".", !ch.isWhitespace, !ch.isNewline else {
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
              CharacterSet.alphanumerics.contains(first), first.isASCII else {
            return false
        }
        return value.unicodeScalars.allSatisfy { s in
            s.isASCII && ((s >= "a" && s <= "z") || (s >= "0" && s <= "9") || s == "-" || s == "_" || s == ".")
        }
    }

    // MARK: - Legacy Node Default Compatibility Helper (to be retired after Wave 2)

    private static let goldTokens: Set<String> = [
        "gpu", "cuda", "build", "builder", "ci", "runner", "forge", "compile", "jenkins", "gitlab"
    ]
    private static let violetTokens: Set<String> = [
        "db", "database", "pg", "postgres", "postgresql", "mysql", "mariadb",
        "redis", "mongo", "mongodb", "s3", "minio", "nas", "storage", "backup", "vault"
    ]
    private static let coralTokens: Set<String> = [
        "bot", "ai", "agent", "llm", "ml", "inference", "ollama", "vllm", "claude", "codex", "copilot", "mcp"
    ]
    private static let roseTokens: Set<String> = [
        "gw", "gateway", "jump", "jumphost", "bastion", "edge", "proxy", "relay", "router", "ingress", "vpn", "nat"
    ]

    /// Legacy compatibility helper returning a canonical colorful worker ID from route/name hints.
    /// Prefer `sessionSpriteID(for:)` and `nextSessionSpriteID(avoiding:)` for new session UI.
    public static func defaultSpriteID(
        isLocal: Bool = false,
        isPeerDirect: Bool = false,
        isJump: Bool = false,
        nameHint: String = ""
    ) -> PixelSpriteID {
        let tokens = tokenizeHint(nameHint)
        if !tokens.isEmpty {
            if matches(tokens, exact: goldTokens, substrings: ["build", "cuda", "jenkins", "gitlab"]) { return .gold }
            if matches(tokens, exact: violetTokens, substrings: ["postgres", "mysql", "mariadb", "redis", "mongo", "minio", "storage", "backup", "database"]) { return .violet }
            if matches(tokens, exact: coralTokens, substrings: ["agent", "ollama", "inference", "copilot", "claude", "codex"]) { return .coral }
            if matches(tokens, exact: roseTokens, substrings: ["gateway", "jumphost", "bastion", "ingress", "router", "proxy"]) { return .rose }
        }
        if isJump { return .rose }
        if isLocal { return .mint }
        if isPeerDirect { return .cyan }
        return .cobalt
    }

    private static func tokenizeHint(_ hint: String) -> [String] {
        guard !hint.isEmpty else { return [] }
        var normalized = String()
        normalized.reserveCapacity(hint.count + 4)
        var prevWasLower = false
        for ch in hint {
            if ch.isLetter && ch.isUppercase && prevWasLower { normalized.append(" ") }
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
            if exact.contains(token) { return true }
            let stripped = String(token.reversed().drop(while: \.isNumber).reversed())
            if !stripped.isEmpty && exact.contains(stripped) { return true }
            if substrings.contains(where: token.contains) { return true }
        }
        return false
    }
}

public extension ServerDefinition {
    /// Legacy default sprite ID inferred from node metadata (retained until Wave 2 session migration).
    var resolvedDefaultSpriteID: PixelSpriteID {
        PixelSpriteRegistry.defaultSpriteID(
            isLocal: false,
            isPeerDirect: isPeerDirect,
            isJump: jumpChannelID != nil,
            nameHint: "\(name) \(host)"
        )
    }

    /// Legacy effective sprite ID honoring any valid explicit `spriteID` (including Wave-1 aliases).
    func effectiveSpriteID(in registry: PixelSpriteRegistry = .shared) -> PixelSpriteID {
        if let explicit = registry.sprite(forRawID: spriteID) {
            return explicit.id
        }
        return resolvedDefaultSpriteID
    }
}
