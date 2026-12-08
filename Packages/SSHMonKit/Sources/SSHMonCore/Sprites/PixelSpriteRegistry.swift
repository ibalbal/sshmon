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
    private let reservedBuiltInIDs: Set<PixelSpriteID>
    private let builtInPackID: String

    public init(builtInPack: PixelSpritePack = PixelSpriteCatalog.builtInPack) {
        self.builtInPackID = builtInPack.packID
        let primaryIDs = Set(builtInPack.sprites.map(\.id))
        let aliasIDs = PixelSpriteID.legacyAliases.compactMap { alias, target in
            primaryIDs.contains(target) ? alias : nil
        }
        self.reservedBuiltInIDs = primaryIDs.union(aliasIDs)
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

    /// Looks up a sprite by strongly typed identifier, seamlessly resolving legacy Wave-1 aliases.
    public func sprite(for id: PixelSpriteID?) -> PixelSpriteDefinition? {
        guard let id else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let direct = spritesByID[id] {
            return direct
        }
        if let canonical = PixelSpriteID.legacyAliases[id] {
            return spritesByID[canonical]
        }
        return nil
    }

    /// Alias of `sprite(for:)` matching session-first naming.
    public func definition(for id: PixelSpriteID?) -> PixelSpriteDefinition? {
        sprite(for: id)
    }

    /// Looks up a sprite by raw string identifier, resolving legacy Wave-1 aliases seamlessly.
    public func sprite(forRawID rawID: String?) -> PixelSpriteDefinition? {
        guard let trimmed = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return sprite(for: PixelSpriteID(trimmed))
    }

    /// Alias of `sprite(forRawID:)` matching session-first naming.
    public func definition(forRawID rawID: String?) -> PixelSpriteDefinition? {
        sprite(forRawID: rawID)
    }

    /// Resolves an explicit session `spriteID`, falling back to deterministic round-robin by `fallbackIndex`.
    public func resolveSessionSprite(id: String?, fallbackIndex: Int = 0) -> PixelSpriteDefinition {
        if let explicit = sprite(forRawID: id) {
            return explicit
        }
        let fallbackID = Self.sessionSpriteID(for: fallbackIndex)
        return sprite(for: fallbackID) ?? sprite(for: .mint) ?? PixelSpriteCatalog.mint
    }

    /// Legacy compatibility resolver: resolves explicit `spriteID` (or legacy alias),
    /// falling back to `defaultSpriteID(...)` and finally built-in `.mint`.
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
        return sprite(for: fallbackID) ?? sprite(for: .mint) ?? PixelSpriteCatalog.mint
    }

    // MARK: - Session-First Assignment Helpers

    /// Deterministic round-robin assignment across the 8 colorful built-in session characters.
    public static func sessionSpriteID(for index: Int) -> PixelSpriteID {
        let order = PixelSpriteID.builtInOrder
        let count = order.count
        guard count > 0 else { return .mint }
        let mod = index % count
        return order[mod >= 0 ? mod : mod + count]
    }

    /// Instance forwarder for `sessionSpriteID(for:)`.
    public func sessionSpriteID(for index: Int) -> PixelSpriteID {
        Self.sessionSpriteID(for: index)
    }

    /// Picks the least-used built-in colorful character so concurrent sidebar sessions look distinct.
    /// Legacy alias IDs in `used` are canonicalized before counting, and when tied for lowest usage,
    /// avoids repeating `used.last` so adjacent rows stay visually separated.
    public static func nextSessionSpriteID(avoiding used: [PixelSpriteID]) -> PixelSpriteID {
        let order = PixelSpriteID.builtInOrder
        guard !order.isEmpty else { return .mint }
        var counts: [PixelSpriteID: Int] = Dictionary(uniqueKeysWithValues: order.map { ($0, 0) })
        var lastCanonical: PixelSpriteID?
        for id in used {
            let canonical = id.canonicalBuiltInID()
            if counts[canonical] != nil {
                counts[canonical, default: 0] += 1
                lastCanonical = canonical
            }
        }
        let minCount = counts.values.min() ?? 0
        let candidates = order.filter { counts[$0] == minCount }
        if let last = lastCanonical, let distinct = candidates.first(where: { $0 != last }) {
            return distinct
        }
        return candidates.first ?? .mint
    }

    /// Instance forwarder for `nextSessionSpriteID(avoiding:)`.
    public func nextSessionSpriteID(avoiding used: [PixelSpriteID]) -> PixelSpriteID {
        Self.nextSessionSpriteID(avoiding: used)
    }

    /// Convenience variant accepting optional raw string identifiers.
    public static func nextSessionSpriteID(avoidingRawIDs used: [String?]) -> PixelSpriteID {
        let ids: [PixelSpriteID] = used.compactMap { raw in
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return PixelSpriteID(trimmed)
        }
        return nextSessionSpriteID(avoiding: ids)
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
            for sprite in pack.sprites where reservedBuiltInIDs.contains(sprite.id) {
                throw PixelSpriteValidationError.cannotOverrideBuiltInSprite(sprite.id.rawValue)
            }
        }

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

    // MARK: - Internal Mutation

    private func installUnlocked(_ pack: PixelSpritePack) {
        packs.append(pack)
        for sprite in pack.sprites {
            if spritesByID[sprite.id] == nil { orderedIDs.append(sprite.id) }
            spritesByID[sprite.id] = sprite
        }
    }

    private func rebuildIndexUnlocked() {
        orderedIDs.removeAll(keepingCapacity: true)
        spritesByID.removeAll(keepingCapacity: true)
        for pack in packs {
            for sprite in pack.sprites {
                if spritesByID[sprite.id] == nil { orderedIDs.append(sprite.id) }
                spritesByID[sprite.id] = sprite
            }
        }
    }
}
