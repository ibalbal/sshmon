#if os(macOS)
import CoreGraphics
import Metal

struct AtlasRegion {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct GlyphBitmap {
    let width: Int
    let height: Int
    let bearing: CGPoint
    let pixels: [UInt8]
    let isColor: Bool
}

enum GlyphAtlasFormat {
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

final class GlyphAtlas {
    private let device: MTLDevice
    private let format: GlyphAtlasFormat
    private let bytesPerPixel: Int
    private let maxSize: Int
    private let gutter = 1

    private(set) var size: Int
    private(set) var texture: MTLTexture
    private(set) var generation: UInt64 = 0
    private(set) var didReset = false

    private var data: [UInt8]
    private var nextX = 0
    private var nextY = 0
    private var rowHeight = 0

    init?(device: MTLDevice, size: Int = 1024, maxSize: Int = 4096, format: GlyphAtlasFormat = .bgra) {
        self.device = device
        self.format = format
        self.bytesPerPixel = format.bytesPerPixel
        let clampedMin = max(size, 256)
        self.maxSize = max(maxSize, clampedMin)
        self.size = clampedMin
        guard let texture = GlyphAtlas.makeTexture(device: device, size: self.size, format: format) else {
            return nil
        }
        self.texture = texture
        self.data = Array(repeating: UInt8(0), count: self.size * self.size * bytesPerPixel)
    }

    func ensureRegion(width: Int, height: Int) -> AtlasRegion? {
        didReset = false
        if width <= 0 || height <= 0 {
            return nil
        }
        if let region = reserve(width: width, height: height) {
            return region
        }
        let paddedWidth = width + gutter
        let paddedHeight = height + gutter
        if paddedWidth > maxSize || paddedHeight > maxSize {
            return nil
        }
        var newSize = size
        while newSize < maxSize && (newSize < max(paddedWidth, paddedHeight) || !canFit(width: paddedWidth, height: paddedHeight, size: newSize)) {
            newSize *= 2
        }
        if newSize > maxSize {
            newSize = maxSize
        }
        if newSize > size {
            grow(to: newSize)
            if let region = reserve(width: width, height: height) {
                return region
            }
        }
        reset()
        didReset = true
        return reserve(width: width, height: height)
    }

    func write(region: AtlasRegion, pixels: [UInt8], width: Int, height: Int) {
        guard width == region.width, height == region.height else {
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
            let base = raw.baseAddress!.advanced(by: offset)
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

    private func grow(to newSize: Int) {
        guard newSize > size else {
            return
        }
        guard let newTexture = GlyphAtlas.makeTexture(device: device, size: newSize, format: format) else {
            return
        }
        var updatedData = Array(repeating: UInt8(0), count: newSize * newSize * bytesPerPixel)
        let oldStride = size * bytesPerPixel
        let newStride = newSize * bytesPerPixel
        for row in 0..<size {
            let srcOffset = row * oldStride
            let dstOffset = row * newStride
            updatedData[dstOffset..<dstOffset + oldStride] = data[srcOffset..<srcOffset + oldStride]
        }
        size = newSize
        data = updatedData
        texture = newTexture
        generation &+= 1
        data.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size),
                            mipmapLevel: 0,
                            withBytes: raw.baseAddress!,
                            bytesPerRow: size * bytesPerPixel)
        }
    }

    private func reset() {
        nextX = 0
        nextY = 0
        rowHeight = 0
        data = Array(repeating: UInt8(0), count: size * size * bytesPerPixel)
        // Always allocate a fresh texture on reset so in-flight GPU command buffers still
        // referencing the previous texture never sample cleared/overwritten texels.
        if let freshTexture = GlyphAtlas.makeTexture(device: device, size: size, format: format) {
            texture = freshTexture
        } else {
            data.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, size, size),
                                mipmapLevel: 0,
                                withBytes: raw.baseAddress!,
                                bytesPerRow: size * bytesPerPixel)
            }
        }
        generation &+= 1
    }

    private static func makeTexture(device: MTLDevice, size: Int, format: GlyphAtlasFormat) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format.pixelFormat,
                                                                   width: size,
                                                                   height: size,
                                                                   mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }
}
#endif
