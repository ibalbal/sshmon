#if canImport(Metal)
import CoreGraphics
import CoreText
import Foundation
import Metal
import simd

/// Atlas-resolved glyph entry pointing to a specific page, region, and generation.
public struct TerminalResolvedGlyph: Equatable, Sendable {
    public let pageIndex: Int
    public let isColor: Bool
    public let isProcedural: Bool
    let region: AtlasRegion
    public let atlasSize: Int
    public let atlasGeneration: UInt64
    public let width: Int
    public let height: Int
    public let bearingX: Float
    public let bearingY: Float

    public var regionX: Int { region.x }
    public var regionY: Int { region.y }
    public var regionWidth: Int { region.width }
    public var regionHeight: Int { region.height }

    public var uvOrigin: SIMD2<Float> {
        let inv = 1.0 / Float(max(1, atlasSize))
        return SIMD2<Float>(Float(region.x) * inv, Float(region.y) * inv)
    }

    public var uvSize: SIMD2<Float> {
        let inv = 1.0 / Float(max(1, atlasSize))
        return SIMD2<Float>(Float(region.width) * inv, Float(region.height) * inv)
    }
}

public enum TerminalGlyphResolution: Equatable, Sendable {
    case resolved(TerminalResolvedGlyph)
    case empty
    case allocationFailed
    case frameCapacityExhausted
}

public enum TerminalAtlasPrepareOutcome: Equatable, Sendable {
    case ready(atlasGeneration: UInt64, totalBytes: Int, resetsDelta: UInt64)
    case allocationFailed
    case frameCapacityExhausted
}

/// Cross-platform multi-page glyph atlas manager resolving `TerminalLogicalGlyphKey` -> atlas UV
/// at GPU prepare/encode time using fixed `GlyphAtlas`, `CoreTextGlyphRasterizer`, and
/// `ProceduralGlyphRenderer.rasterizeProceduralMask`.
///
/// Overflow & failure guarantees (§5.2.1 & §5.4):
/// - Calls `beginPass()` on all active pages once per frame.
/// - Preserves in-flight textures untouched on `.allocationFailed`.
/// - When a single frame contains more unique glyphs than fit in one atlas page (`.frameCapacityExhausted`),
///   spills deterministically onto bounded overflow pages (up to `maxPagesPerKind`) with ZERO reset-rebuild livelock.
public final class TerminalGlyphAtlasManager {
    private struct FontCacheKey: Hashable {
        let postScriptName: String
        let scaledPointSizeMilli: Int
    }

    private var device: MTLDevice
    private let initialAtlasSize: Int
    private let maxAtlasSize: Int
    private let maxPagesPerKind: Int
    private let textureAllocator: GlyphAtlas.TextureAllocator
    private let rasterizer = CoreTextGlyphRasterizer()

    private var grayscalePages: [GlyphAtlas]
    private var colorPages: [GlyphAtlas]
    private var activeGrayscalePage: Int = 0
    private var activeColorPage: Int = 0

    private var cache: [TerminalLogicalGlyphKey: TerminalResolvedGlyph] = [:]
    private var fontCache: [FontCacheKey: CTFont] = [:]
    private var combinedGen: UInt64 = 1
    private var totalResetCount: UInt64 = 0
    private var didResetDuringCurrentPrepare = false
    private var lastBatchedSceneRevision: UInt64 = 0
    private var lastBatchedSceneSessionID: UInt64 = 0
    private var lastPreparedRequiresBatched = false
    private var isFreshBatchReady = false

    public convenience init(
        device: MTLDevice,
        initialSize: Int = 1024,
        maxSize: Int = 4096,
        maxPagesPerKind: Int = 4
    ) throws {
        try self.init(
            device: device,
            initialSize: initialSize,
            maxSize: maxSize,
            maxPagesPerKind: maxPagesPerKind,
            textureAllocator: { GlyphAtlas.makeTexture(device: $0, size: $1, format: $2) }
        )
    }

    init(
        device: MTLDevice,
        initialSize: Int = 1024,
        maxSize: Int = 4096,
        maxPagesPerKind: Int = 4,
        textureAllocator: @escaping GlyphAtlas.TextureAllocator
    ) throws {
        self.device = device
        self.initialAtlasSize = max(256, initialSize)
        self.maxAtlasSize = max(self.initialAtlasSize, maxSize)
        self.maxPagesPerKind = max(1, maxPagesPerKind)
        self.textureAllocator = textureAllocator
        guard let gray = GlyphAtlas(
            device: device, size: self.initialAtlasSize, maxSize: self.maxAtlasSize,
            format: .grayscale, maxResetsPerPass: 1, textureAllocator: textureAllocator
        ), let color = GlyphAtlas(
            device: device, size: self.initialAtlasSize, maxSize: self.maxAtlasSize,
            format: .bgra, maxResetsPerPass: 1, textureAllocator: textureAllocator
        ) else {
            throw MetalError.atlasUnavailable
        }
        self.grayscalePages = [gray]
        self.colorPages = [color]
    }

    public var combinedGeneration: UInt64 { combinedGen }
    public var resetCount: UInt64 { totalResetCount }
    public var grayscalePageCount: Int { grayscalePages.count }
    public var colorPageCount: Int { colorPages.count }

    public var totalAllocatedBytes: Int {
        grayscalePages.reduce(0) { $0 + $1.allocatedByteCount }
            + colorPages.reduce(0) { $0 + $1.allocatedByteCount }
    }

    public func texture(isColor: Bool, pageIndex: Int) -> MTLTexture? {
        let pages = isColor ? colorPages : grayscalePages
        guard pageIndex >= 0 && pageIndex < pages.count else { return nil }
        return pages[pageIndex].texture
    }

    /// Returns strong references to all currently active atlas textures so submitted command buffers
    /// keep them alive until GPU completion even if subsequent frames grow or reset an atlas.
    public func retainedPageTextures() -> [MTLTexture] {
        var textures: [MTLTexture] = []
        textures.reserveCapacity(grayscalePages.count + colorPages.count)
        for page in grayscalePages { textures.append(page.texture) }
        for page in colorPages { textures.append(page.texture) }
        return textures
    }

    public func beginPass() {
        didResetDuringCurrentPrepare = false
        // Reclaim prior-frame overflow pages (in-flight command buffers retain their MTLTextures strongly)
        // and reset active indices to page 0 so multi-frame overflows never wedge across passes.
        if grayscalePages.count > 1 {
            grayscalePages.removeSubrange(1...)
            cache = cache.filter { $0.value.isColor || $0.value.pageIndex == 0 }
        }
        if colorPages.count > 1 {
            colorPages.removeSubrange(1...)
            cache = cache.filter { !$0.value.isColor || $0.value.pageIndex == 0 }
        }
        activeGrayscalePage = 0
        activeColorPage = 0
        for page in grayscalePages { page.beginPass() }
        for page in colorPages { page.beginPass() }
    }

    /// Ensures every logical glyph referenced by `scene` is resident in an active atlas page.
    /// Bounded to at most 2 passes (handles one primary-page reset cleanly, then spills to overflow pages).
    /// When a single scene genuinely exceeds all `maxPagesPerKind` pages, marks `requiresBatchedEncoding(for:)`
    /// so `TerminalMetalRenderer` switches to deterministic multi-pass batched encoding (B6.4).
    public func prepareScene(_ scene: TerminalRenderScene) -> TerminalAtlasPrepareOutcome {
        let resetsBefore = totalResetCount
        lastPreparedRequiresBatched = false
        beginPass()

        for attempt in 0..<2 {
            didResetDuringCurrentPrepare = false
            if let failure = ensureAllKeys(in: scene) {
                if case .frameCapacityExhausted = failure {
                    lastPreparedRequiresBatched = true
                    lastBatchedSceneRevision = scene.revision
                    lastBatchedSceneSessionID = scene.sessionID
                }
                return failure
            }
            if !didResetDuringCurrentPrepare || attempt == 1 {
                break
            }
        }
        return .ready(
            atlasGeneration: combinedGen,
            totalBytes: totalAllocatedBytes,
            resetsDelta: totalResetCount &- resetsBefore
        )
    }

    public func requiresBatchedEncoding(for scene: TerminalRenderScene) -> Bool {
        lastPreparedRequiresBatched
            && lastBatchedSceneRevision == scene.revision
            && lastBatchedSceneSessionID == scene.sessionID
    }

    /// Allocates brand-new primary gray and color atlas textures (`maxResetsPerPass == 0`) for the
    /// next pass of a deterministic multi-pass batched frame without mutating any previously retained
    /// `MTLTexture` handles (B6.4). Returns `false` ONLY on transient GPU texture allocation failure.
    public func beginFreshBatchPass() -> Bool {
        guard let gray = GlyphAtlas(
            device: device, size: maxAtlasSize, maxSize: maxAtlasSize,
            format: .grayscale, maxResetsPerPass: 0, textureAllocator: textureAllocator
        ), let color = GlyphAtlas(
            device: device, size: maxAtlasSize, maxSize: maxAtlasSize,
            format: .bgra, maxResetsPerPass: 0, textureAllocator: textureAllocator
        ) else {
            return false
        }
        grayscalePages = [gray]
        colorPages = [color]
        activeGrayscalePage = 0
        activeColorPage = 0
        cache.removeAll(keepingCapacity: true)
        combinedGen &+= 1
        didResetDuringCurrentPrepare = false
        isFreshBatchReady = true
        for page in grayscalePages { page.beginPass() }
        for page in colorPages { page.beginPass() }
        return true
    }

    func consumeFreshBatchReady() -> Bool {
        guard isFreshBatchReady else { return false }
        isFreshBatchReady = false
        return true
    }

    /// Resolves a single `TerminalLogicalGlyphKey` into an atlas entry (fast cache lookup or rasterize + pack).
    public func resolve(_ key: TerminalLogicalGlyphKey) -> TerminalGlyphResolution {
        if let cached = cache[key], isCacheEntryValid(cached) {
            return .resolved(cached)
        }
        switch key {
        case .fontGlyph(let fontName, let scaledPointSizeMilli, let glyphID, _):
            let ctFont = resolveCTFont(postScriptName: fontName, scaledPointSizeMilli: scaledPointSizeMilli)
            guard let bitmap = rasterizer.rasterize(font: ctFont, glyph: glyphID) else {
                return .empty
            }
            return packBitmap(
                key: key,
                pixels: bitmap.pixels,
                width: bitmap.width,
                height: bitmap.height,
                bearingX: Float(bitmap.bearing.x),
                bearingY: Float(bitmap.bearing.y),
                isColor: bitmap.isColor,
                isProcedural: false
            )
        case .procedural(let codePoint, let cellWidthPx, let cellHeightPx, let baseThicknessPx, let scaleMilli, let antiAlias):
            guard let pixels = ProceduralGlyphRenderer.rasterizeProceduralMask(
                codePoint: codePoint,
                cellWidthPx: cellWidthPx,
                cellHeightPx: cellHeightPx,
                scale: CGFloat(scaleMilli) / 1000.0,
                baseThicknessPx: baseThicknessPx,
                antiAlias: antiAlias
            ) else {
                return .empty
            }
            return packBitmap(
                key: key,
                pixels: pixels,
                width: cellWidthPx,
                height: cellHeightPx,
                bearingX: 0,
                bearingY: 0,
                isColor: false,
                isProcedural: true
            )
        }
    }

    /// Computes final pixel quad and atlas UV for a prepared glyph, honoring pre-bearing origins,
    /// `fitBox` aspect-fit for oversized isolated glyphs, DEC double-width/height, and clip rect.
    public static func placementGeometry(
        for glyph: TerminalPreparedGlyph,
        resolved: TerminalResolvedGlyph,
        cellHeightPx: Float
    ) -> (x0: Float, y0: Float, x1: Float, y1: Float, u0: Float, v0: Float, u1: Float, v1: Float)? {
        TerminalGlyphPlacementGeometry.compute(for: glyph, resolved: resolved, cellHeightPx: cellHeightPx)
    }

    /// Rebuilds all atlas pages for a new Metal device and drops cached entries.
    public func invalidate(newDevice: MTLDevice) throws {
        guard let gray = GlyphAtlas(
            device: newDevice, size: initialAtlasSize, maxSize: maxAtlasSize,
            format: .grayscale, maxResetsPerPass: 1, textureAllocator: textureAllocator
        ), let color = GlyphAtlas(
            device: newDevice, size: initialAtlasSize, maxSize: maxAtlasSize,
            format: .bgra, maxResetsPerPass: 1, textureAllocator: textureAllocator
        ) else {
            throw MetalError.atlasUnavailable
        }
        device = newDevice
        grayscalePages = [gray]
        colorPages = [color]
        activeGrayscalePage = 0
        activeColorPage = 0
        cache.removeAll(keepingCapacity: true)
        combinedGen &+= 1
    }

    // MARK: - Private Helpers

    private func ensureAllKeys(in scene: TerminalRenderScene) -> TerminalAtlasPrepareOutcome? {
        for placed in scene.rows {
            for glyph in placed.content.glyphs {
                if let failure = resolveOrFail(glyph.key) { return failure }
            }
        }
        if let cursor = scene.cursor {
            for glyph in cursor.blockGlyphs {
                if let failure = resolveOrFail(glyph.key) { return failure }
            }
        }
        if let preedit = scene.preeditOverlay {
            for glyph in preedit.glyphs {
                if let failure = resolveOrFail(glyph.key) { return failure }
            }
        }
        return nil
    }

    private func resolveOrFail(_ key: TerminalLogicalGlyphKey) -> TerminalAtlasPrepareOutcome? {
        switch resolve(key) {
        case .resolved, .empty:
            return nil
        case .allocationFailed:
            return .allocationFailed
        case .frameCapacityExhausted:
            return .frameCapacityExhausted
        }
    }

    private func isCacheEntryValid(_ entry: TerminalResolvedGlyph) -> Bool {
        let pages = entry.isColor ? colorPages : grayscalePages
        guard entry.pageIndex >= 0 && entry.pageIndex < pages.count else { return false }
        let page = pages[entry.pageIndex]
        return page.generation == entry.atlasGeneration && page.size == entry.atlasSize
    }

    private func packBitmap(
        key: TerminalLogicalGlyphKey,
        pixels: [UInt8],
        width: Int,
        height: Int,
        bearingX: Float,
        bearingY: Float,
        isColor: Bool,
        isProcedural: Bool
    ) -> TerminalGlyphResolution {
        let format: GlyphAtlasFormat = isColor ? .bgra : .grayscale
        var pageIndex = isColor ? activeColorPage : activeGrayscalePage
        let page = isColor ? colorPages[pageIndex] : grayscalePages[pageIndex]
        let outcome = page.ensureRegionResult(width: width, height: height, allowReset: pageIndex == 0)

        let region: AtlasRegion
        let finalPage: GlyphAtlas
        switch outcome {
        case .allocated(let allocatedRegion, let genChanged, let didReset):
            if genChanged { combinedGen &+= 1 }
            if didReset {
                totalResetCount &+= 1
                didResetDuringCurrentPrepare = true
                evictCacheEntries(isColor: isColor, pageIndex: pageIndex)
            } else if genChanged {
                // Growth preserves existing texel coordinates, but atlasSize changed so cached normalized UVs must update.
                updateCachedAtlasSize(isColor: isColor, pageIndex: pageIndex, newSize: page.size, newGeneration: page.generation)
            }
            region = allocatedRegion
            finalPage = page
        case .allocationFailed:
            return .allocationFailed
        case .invalidDimensions, .exceedsMaxTextureSize:
            return .empty
        case .frameCapacityExhausted:
            // Spill deterministically to a bounded overflow page (maxResetsPerPass == 0 prevents any livelock).
            let currentCount = isColor ? colorPages.count : grayscalePages.count
            guard currentCount < maxPagesPerKind else {
                return .frameCapacityExhausted
            }
            guard let overflow = GlyphAtlas(
                device: device, size: maxAtlasSize, maxSize: maxAtlasSize,
                format: format, maxResetsPerPass: 0, textureAllocator: textureAllocator
            ) else {
                return .allocationFailed
            }
            overflow.beginPass()
            guard case .allocated(let overflowRegion, _, _) = overflow.ensureRegionResult(
                width: width, height: height, allowReset: false
            ) else {
                return .frameCapacityExhausted
            }
            if isColor {
                colorPages.append(overflow)
                pageIndex = colorPages.count - 1
                activeColorPage = pageIndex
            } else {
                grayscalePages.append(overflow)
                pageIndex = grayscalePages.count - 1
                activeGrayscalePage = pageIndex
            }
            combinedGen &+= 1
            region = overflowRegion
            finalPage = overflow
        }

        finalPage.write(region: region, pixels: pixels, width: width, height: height)
        let entry = TerminalResolvedGlyph(
            pageIndex: pageIndex,
            isColor: isColor,
            isProcedural: isProcedural,
            region: region,
            atlasSize: finalPage.size,
            atlasGeneration: finalPage.generation,
            width: width,
            height: height,
            bearingX: bearingX,
            bearingY: bearingY
        )
        cache[key] = entry
        return .resolved(entry)
    }

    private func evictCacheEntries(isColor: Bool, pageIndex: Int) {
        cache = cache.filter { !($0.value.isColor == isColor && $0.value.pageIndex == pageIndex) }
    }

    private func updateCachedAtlasSize(isColor: Bool, pageIndex: Int, newSize: Int, newGeneration: UInt64) {
        for (key, value) in cache where value.isColor == isColor && value.pageIndex == pageIndex {
            cache[key] = TerminalResolvedGlyph(
                pageIndex: value.pageIndex,
                isColor: value.isColor,
                isProcedural: value.isProcedural,
                region: value.region,
                atlasSize: newSize,
                atlasGeneration: newGeneration,
                width: value.width,
                height: value.height,
                bearingX: value.bearingX,
                bearingY: value.bearingY
            )
        }
    }

    private func resolveCTFont(postScriptName: String, scaledPointSizeMilli: Int) -> CTFont {
        let key = FontCacheKey(postScriptName: postScriptName, scaledPointSizeMilli: scaledPointSizeMilli)
        if let cached = fontCache[key] {
            return cached
        }
        if fontCache.count >= 256 {
            fontCache.removeAll(keepingCapacity: true)
        }
        let pointSize = max(1.0, CGFloat(scaledPointSizeMilli) / 1000.0)
        let font = CTFontCreateWithName(postScriptName as CFString, pointSize, nil)
        fontCache[key] = font
        return font
    }
}
#endif
