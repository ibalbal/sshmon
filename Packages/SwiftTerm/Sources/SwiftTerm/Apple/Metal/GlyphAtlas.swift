#if canImport(Metal)
import CoreGraphics
import Metal

struct AtlasRegion: Equatable, Hashable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct GlyphBitmap: Sendable {
    let width: Int
    let height: Int
    let bearing: CGPoint
    let pixels: [UInt8]
    let isColor: Bool
}

enum GlyphAtlasFormat: Equatable, Hashable, Sendable {
    case grayscale
    case bgra

    var bytesPerPixel: Int {
        switch self {
        case .grayscale:
            return 1
        case .bgra:
            return 4
        }
    }

    var pixelFormat: MTLPixelFormat {
        switch self {
        case .grayscale:
            return .r8Unorm
        case .bgra:
            return .bgra8Unorm
        }
    }
}

enum GlyphAtlasEnsureOutcome: Equatable, Sendable {
    case allocated(AtlasRegion, generationChanged: Bool, didReset: Bool)
    case invalidDimensions
    case exceedsMaxTextureSize
    case allocationFailed
    case frameCapacityExhausted
}

/// Render-thread-owned dynamic texture atlas for rasterized and procedural glyphs.
///
/// Safety guarantees:
/// - Growth and reset ALWAYS allocate a brand-new `MTLTexture` before mutating atlas state.
/// - If texture allocation fails, the previous `texture`, `size`, packing cursor, and `generation`
///   remain completely untouched so in-flight GPU command buffers never sample corrupted texels.
/// - Within a single pass (`beginPass()`), at most `maxResetsPerPass` (default 1) reset is allowed;
///   further overflow returns `.frameCapacityExhausted` deterministically to prevent reset-rebuild livelock.
final class GlyphAtlas {
    typealias TextureAllocator = @Sendable (MTLDevice, Int, GlyphAtlasFormat) -> MTLTexture?

    private let device: MTLDevice
    let format: GlyphAtlasFormat
    private let bytesPerPixel: Int
    let maxSize: Int
    private let gutter = 1
    private let maxResetsPerPass: Int
    private let textureAllocator: TextureAllocator

    private(set) var size: Int
    private(set) var texture: MTLTexture
    private(set) var generation: UInt64 = 0
    private(set) var didReset = false
    private(set) var resetsInCurrentPass = 0

    private var data: [UInt8]
    private var nextX = 0
    private var nextY = 0
    private var rowHeight = 0

    init?(
        device: MTLDevice,
        size: Int = 1024,
        maxSize: Int = 4096,
        format: GlyphAtlasFormat = .bgra,
        maxResetsPerPass: Int = 1,
        textureAllocator: @escaping TextureAllocator = { GlyphAtlas.makeTexture(device: $0, size: $1, format: $2) }
    ) {
        self.device = device
        self.format = format
        self.bytesPerPixel = format.bytesPerPixel
        let clampedMin = max(size, 256)
        self.maxSize = max(maxSize, clampedMin)
        self.maxResetsPerPass = max(0, maxResetsPerPass)
        self.textureAllocator = textureAllocator
        self.size = clampedMin
        guard let texture = textureAllocator(device, self.size, format) else {
            return nil
        }
        self.texture = texture
        self.data = Array(repeating: UInt8(0), count: self.size * self.size * bytesPerPixel)
    }

    /// Marks the start of a new frame/build pass, resetting the per-pass reset budget.
    func beginPass() {
        didReset = false
        resetsInCurrentPass = 0
    }

    /// Approximate GPU backing memory footprint of the current atlas texture in bytes.
    var allocatedByteCount: Int {
        size * size * bytesPerPixel
    }

    /// Backward-compatible convenience wrapper returning the allocated region or `nil` on failure.
    func ensureRegion(width: Int, height: Int) -> AtlasRegion? {
        switch ensureRegionResult(width: width, height: height, allowReset: true) {
        case .allocated(let region, _, _):
            return region
        case .invalidDimensions, .exceedsMaxTextureSize, .allocationFailed, .frameCapacityExhausted:
            return nil
        }
    }

    /// Reserves a region of `(width, height)` pixels with deterministic failure and overflow semantics.
    func ensureRegionResult(
        width: Int,
        height: Int,
        allowReset: Bool = true
    ) -> GlyphAtlasEnsureOutcome {
        didReset = false
        guard width > 0, height > 0 else {
            return .invalidDimensions
        }
        if let region = reserve(width: width, height: height) {
            return .allocated(region, generationChanged: false, didReset: false)
        }
        let paddedWidth = width + gutter
        let paddedHeight = height + gutter
        if paddedWidth > maxSize || paddedHeight > maxSize {
            return .exceedsMaxTextureSize
        }

        var newSize = size
        while newSize < maxSize && (newSize < max(paddedWidth, paddedHeight) || !canFit(width: paddedWidth, height: paddedHeight, size: newSize)) {
            newSize *= 2
        }
        if newSize > maxSize {
            newSize = maxSize
        }
        if newSize > size {
            guard tryGrow(to: newSize) else {
                // Preserve existing texture, generation, and packing state on allocation failure.
                return .allocationFailed
            }
            if let region = reserve(width: width, height: height) {
                return .allocated(region, generationChanged: true, didReset: false)
            }
        }

        // At maxSize and current packing cannot fit the glyph.
        guard allowReset, resetsInCurrentPass < maxResetsPerPass else {
            return .frameCapacityExhausted
        }
        guard tryReset() else {
            // Preserve existing texture, generation, and packing state so in-flight GPU work stays safe.
            return .allocationFailed
        }
        resetsInCurrentPass += 1
        didReset = true
        guard let region = reserve(width: width, height: height) else {
            return .exceedsMaxTextureSize
        }
        return .allocated(region, generationChanged: true, didReset: true)
    }

    func write(region: AtlasRegion, pixels: [UInt8], width: Int, height: Int) {
        guard width == region.width,
              height == region.height,
              width > 0,
              height > 0,
              region.x >= 0,
              region.y >= 0,
              region.x + width <= size,
              region.y + height <= size,
              pixels.count >= width * height * 4 else {
            return
        }
        let atlasStride = size * bytesPerPixel
        let srcStride = width * 4
        for row in 0..<height {
            let srcRow = height - 1 - row
            let srcOffset = srcRow * srcStride
            let dstOffset = ((region.y + row) * atlasStride) + (region.x * bytesPerPixel)
            switch format {
            case .bgra:
                data[dstOffset..<dstOffset + srcStride] = pixels[srcOffset..<srcOffset + srcStride]
            case .grayscale:
                for col in 0..<width {
                    let srcIndex = srcOffset + (col * 4)
                    data[dstOffset + col] = pixels[srcIndex + 3]
                }
            }
        }
        let regionMTL = MTLRegionMake2D(region.x, region.y, region.width, region.height)
        let offset = (region.y * atlasStride) + (region.x * bytesPerPixel)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.advanced(by: offset) else { return }
            texture.replace(region: regionMTL, mipmapLevel: 0, withBytes: base, bytesPerRow: atlasStride)
        }
    }

    private func reserve(width: Int, height: Int) -> AtlasRegion? {
        let paddedWidth = width + gutter
        let paddedHeight = height + gutter
        guard paddedWidth <= size, paddedHeight <= size else {
            return nil
        }
        if nextX + paddedWidth > size {
            nextX = 0
            nextY += rowHeight
            rowHeight = 0
        }
        guard nextY + paddedHeight <= size else {
            return nil
        }
        let region = AtlasRegion(x: nextX, y: nextY, width: width, height: height)
        nextX += paddedWidth
        rowHeight = max(rowHeight, paddedHeight)
        return region
    }

    private func canFit(width: Int, height: Int, size: Int) -> Bool {
        guard width <= size, height <= size else {
            return false
        }
        if nextX + width <= size && nextY + height <= size {
            return true
        }
        return (nextY + rowHeight + height) <= size
    }

    private func tryGrow(to newSize: Int) -> Bool {
        guard newSize > size else {
            return false
        }
        guard let newTexture = textureAllocator(device, newSize, format) else {
            return false
        }
        var updatedData = Array(repeating: UInt8(0), count: newSize * newSize * bytesPerPixel)
        let oldStride = size * bytesPerPixel
        let newStride = newSize * bytesPerPixel
        for row in 0..<size {
            let srcOffset = row * oldStride
            let dstOffset = row * newStride
            updatedData[dstOffset..<dstOffset + oldStride] = data[srcOffset..<srcOffset + oldStride]
        }
        updatedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            newTexture.replace(
                region: MTLRegionMake2D(0, 0, newSize, newSize),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: newStride
            )
        }
        size = newSize
        data = updatedData
        texture = newTexture
        generation &+= 1
        return true
    }

    private func tryReset() -> Bool {
        // Always allocate a brand-new texture before mutating any state so in-flight GPU
        // command buffers referencing the previous texture never observe cleared/overwritten texels.
        guard let freshTexture = textureAllocator(device, size, format) else {
            return false
        }
        let clearedData = Array(repeating: UInt8(0), count: size * size * bytesPerPixel)
        clearedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            freshTexture.replace(
                region: MTLRegionMake2D(0, 0, size, size),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: size * bytesPerPixel
            )
        }
        nextX = 0
        nextY = 0
        rowHeight = 0
        data = clearedData
        texture = freshTexture
        generation &+= 1
        return true
    }

    static func makeTexture(device: MTLDevice, size: Int, format: GlyphAtlasFormat) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format.pixelFormat,
            width: size,
            height: size,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }
}
#endif
