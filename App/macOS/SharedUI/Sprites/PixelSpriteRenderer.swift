import AppKit
import CoreGraphics
import Foundation
import SSHMonCore

/// Thread-safe bounded cache rasterizing crisp nearest-neighbor `12×12` (or custom `8...16`)
/// RGBA `CGImage` frames with zero antialiasing and adaptive dark/light edge contrast rims.
final class PixelSpriteRenderer: @unchecked Sendable {
    static let shared = PixelSpriteRenderer()

    private struct CacheKey: Hashable {
        let spriteID: PixelSpriteID
        let gridSize: PixelSpriteGridSize
        let pose: PixelSpritePose
        let frameIndex: Int
        let appearance: PixelSpriteAppearance
        let increasedContrast: Bool
        let adaptiveRim: Bool
        let registryRevision: UInt64
    }

    private struct CacheEntry {
        let image: CGImage
        var lastAccess: UInt64
    }

    private let maxEntries: Int
    private let lock = NSLock()
    private var entries: [CacheKey: CacheEntry] = [:]
    private var accessCounter: UInt64 = 0
    private let colorSpace: CGColorSpace

    init(maxEntries: Int = 512) {
        self.maxEntries = max(32, maxEntries)
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Returns a cached crisp RGBA `CGImage` (`12×12` standard) for the given sprite frame and appearance.
    func cgImage(
        for definition: PixelSpriteDefinition,
        pose: PixelSpritePose,
        frameIndex: Int,
        appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false,
        adaptiveRim: Bool = true,
        registryRevision: UInt64 = 0
    ) -> CGImage? {
        let clampedIndex = max(0, frameIndex)
        let key = CacheKey(
            spriteID: definition.id,
            gridSize: definition.gridSize,
            pose: pose,
            frameIndex: clampedIndex,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim,
            registryRevision: registryRevision
        )

        lock.lock()
        if var hit = entries[key] {
            accessCounter &+= 1
            hit.lastAccess = accessCounter
            entries[key] = hit
            lock.unlock()
            return hit.image
        }
        lock.unlock()

        guard let created = makeCGImage(
            definition: definition,
            pose: pose,
            frameIndex: clampedIndex,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim
        ) else {
            return nil
        }

        lock.lock()
        if entries.count >= maxEntries, entries[key] == nil {
            evictLeastRecentlyUsedUnlocked()
        }
        accessCounter &+= 1
        entries[key] = CacheEntry(image: created, lastAccess: accessCounter)
        lock.unlock()

        return created
    }

    /// Convenience `NSImage` wrapper configured for crisp nearest-neighbor scaling in AppKit surfaces.
    func nsImage(
        for definition: PixelSpriteDefinition,
        pose: PixelSpritePose,
        frameIndex: Int,
        size: CGFloat,
        appearance: PixelSpriteAppearance,
        increasedContrast: Bool = false,
        adaptiveRim: Bool = true,
        registryRevision: UInt64 = 0
    ) -> NSImage? {
        guard let cg = cgImage(
            for: definition,
            pose: pose,
            frameIndex: frameIndex,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim,
            registryRevision: registryRevision
        ) else {
            return nil
        }
        let targetSize = NSSize(width: size, height: size)
        let image = NSImage(size: targetSize, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(false)
            ctx.setShouldAntialias(false)
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: rect)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Clears all cached `CGImage` frames.
    func clearCache() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private func makeCGImage(
        definition: PixelSpriteDefinition,
        pose: PixelSpritePose,
        frameIndex: Int,
        appearance: PixelSpriteAppearance,
        increasedContrast: Bool,
        adaptiveRim: Bool
    ) -> CGImage? {
        let width = definition.gridSize.width
        let height = definition.gridSize.height
        guard width > 0, height > 0 else { return nil }

        let bytes = definition.rasterizeRGBA(
            pose: pose,
            frameIndex: frameIndex,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim
        )
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func evictLeastRecentlyUsedUnlocked() {
        // Evict the oldest 25% batch to amortize eviction overhead.
        let removeCount = max(1, entries.count / 4)
        let victims = entries.sorted { $0.value.lastAccess < $1.value.lastAccess }.prefix(removeCount)
        for (key, _) in victims {
            entries.removeValue(forKey: key)
        }
    }
}
