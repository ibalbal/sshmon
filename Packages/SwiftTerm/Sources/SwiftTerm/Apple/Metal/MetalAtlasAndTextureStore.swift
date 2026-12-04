#if os(macOS)
import Foundation
import CoreText
import Metal
import MetalKit
import AppKit

/// Manages independent grayscale and color glyph atlases (4096px max) with separate caches so
/// resetting one atlas never corrupts or leaks entries in the peer atlas.
final class MetalGlyphAtlasStore {
    let grayscaleAtlas: GlyphAtlas
    let colorAtlas: GlyphAtlas
    let fontCache = MetalFontMetricsCache()

    private let rasterizer = CoreTextGlyphRasterizer()
    private var grayscaleGlyphCache: [GlyphKey: GlyphEntry] = [:]
    private var colorGlyphCache: [GlyphKey: GlyphEntry] = [:]
    private var customGlyphCache: [CustomGlyphKey: CustomGlyphEntry] = [:]

    private(set) var atlasChangedDuringBuild = false

    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    init(device: MTLDevice) throws {
        guard let grayscaleAtlas = GlyphAtlas(device: device, size: 1024, maxSize: 4096, format: .grayscale),
              let colorAtlas = GlyphAtlas(device: device, size: 1024, maxSize: 4096, format: .bgra) else {
            throw MetalError.atlasUnavailable
        }
        self.grayscaleAtlas = grayscaleAtlas
        self.colorAtlas = colorAtlas
    }

    func beginBuildPass() {
        atlasChangedDuringBuild = false
    }

    func scaledFont(for font: CTFont, scale: CGFloat) -> CTFont {
        fontCache.scaledFont(for: font, scale: scale)
    }

    func glyphEntry(for font: CTFont, glyph: CGGlyph) -> GlyphEntry? {
        let info = fontCache.identity(for: font)
        let key = GlyphKey(fontName: info.name, size: info.size, glyph: glyph)
        if let cached = grayscaleGlyphCache[key] {
            return cached
        }
        if let cached = colorGlyphCache[key] {
            return cached
        }
        guard let bitmap = rasterizer.rasterize(font: font, glyph: glyph) else {
            return nil
        }
        let atlasKind: GlyphAtlasKind = bitmap.isColor ? .color : .grayscale
        let atlas = atlasKind == .color ? colorAtlas : grayscaleAtlas
        let previousGeneration = atlas.generation
        guard let region = atlas.ensureRegion(width: bitmap.width, height: bitmap.height) else {
            return nil
        }
        if atlas.generation != previousGeneration || atlas.didReset {
            switch atlasKind {
            case .grayscale:
                grayscaleGlyphCache.removeAll(keepingCapacity: true)
                customGlyphCache.removeAll(keepingCapacity: true)
            case .color:
                colorGlyphCache.removeAll(keepingCapacity: true)
            }
            atlasChangedDuringBuild = true
        }
        atlas.write(region: region, pixels: bitmap.pixels, width: bitmap.width, height: bitmap.height)
        let entry = GlyphEntry(
            region: region,
            size: CGSize(width: bitmap.width, height: bitmap.height),
            bearing: bitmap.bearing,
            isColor: bitmap.isColor,
            atlasKind: atlasKind
        )
        switch atlasKind {
        case .grayscale:
            grayscaleGlyphCache[key] = entry
        case .color:
            colorGlyphCache[key] = entry
        }
        return entry
    }

    func customGlyphEntry(
        codePoint: UInt32,
        cellWidthPx: Int,
        cellHeightPx: Int,
        scale: CGFloat,
        baseThicknessPx: Int,
        antiAlias: Bool
    ) -> CustomGlyphEntry? {
        let key = CustomGlyphKey(
            codePoint: codePoint,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            baseThicknessPx: baseThicknessPx,
            scale: max(1, Int(round(scale))),
            antiAlias: antiAlias
        )
        if let cached = customGlyphCache[key] {
            return cached
        }
        guard let bitmap = renderCustomGlyphBitmap(
            codePoint: codePoint,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            scale: scale,
            baseThicknessPx: baseThicknessPx,
            antiAlias: antiAlias
        ) else {
            return nil
        }
        let previousGeneration = grayscaleAtlas.generation
        guard let region = grayscaleAtlas.ensureRegion(width: bitmap.width, height: bitmap.height) else {
            return nil
        }
        if grayscaleAtlas.generation != previousGeneration || grayscaleAtlas.didReset {
            grayscaleGlyphCache.removeAll(keepingCapacity: true)
            customGlyphCache.removeAll(keepingCapacity: true)
            atlasChangedDuringBuild = true
        }
        grayscaleAtlas.write(region: region, pixels: bitmap.pixels, width: bitmap.width, height: bitmap.height)
        let entry = CustomGlyphEntry(region: region, size: CGSize(width: bitmap.width, height: bitmap.height))
        customGlyphCache[key] = entry
        return entry
    }

    static func renderProceduralOrCustomBitmap(
        codePoint: UInt32,
        cellWidthPx: Int,
        cellHeightPx: Int,
        scale: CGFloat,
        baseThicknessPx: Int,
        antiAlias: Bool
    ) -> CustomGlyphBitmap? {
        guard cellWidthPx > 0, cellHeightPx > 0 else { return nil }
        let safeScale = max(1, scale)
        let bytesPerPixel = 4
        var pixels = Array(repeating: UInt8(0), count: cellWidthPx * cellHeightPx * bytesPerPixel)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let context = CGContext(
                data: base,
                width: cellWidthPx,
                height: cellHeightPx,
                bitsPerComponent: 8,
                bytesPerRow: cellWidthPx * bytesPerPixel,
                space: Self.sRGBColorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }

            let cellSize = CGSize(width: CGFloat(cellWidthPx) / safeScale, height: CGFloat(cellHeightPx) / safeScale)
            switch codePoint {
            case UInt32(BoxDrawingRenderer.lowerBoundary)...UInt32(BoxDrawingRenderer.upperBoundary):
                context.setShouldAntialias(false)
                context.setAllowsAntialiasing(false)
                context.scaleBy(x: safeScale, y: safeScale)
                BoxDrawingRenderer.draw(
                    codePoint: codePoint,
                    in: context,
                    cellOrigin: .zero,
                    cellSize: cellSize,
                    scale: safeScale,
                    color: TTColor.white,
                    baseThicknessPx: baseThicknessPx
                )
                return true
            case UInt32(BlockElementMapping.lowerBoundary)...UInt32(BlockElementMapping.upperBoundary):
                guard let rects = BlockElementMapping.rects(for: codePoint) else { return false }
                context.setShouldAntialias(false)
                context.setAllowsAntialiasing(false)
                for rect in rects {
                    let rx0 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.x0), divisions: 8, totalPx: cellWidthPx)
                    let rx1 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.x1), divisions: 8, totalPx: cellWidthPx)
                    let ry0 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.y0), divisions: 8, totalPx: cellHeightPx)
                    let ry1 = ProceduralGlyphRenderer.gridEdgePx(Int(rect.y1), divisions: 8, totalPx: cellHeightPx)
                    guard rx1 > rx0, ry1 > ry0 else { continue }
                    let drawRect = CGRect(
                        x: CGFloat(rx0),
                        y: CGFloat(cellHeightPx - ry1),
                        width: CGFloat(rx1 - rx0),
                        height: CGFloat(ry1 - ry0)
                    )
                    let alpha = max(0, min(1, rect.alpha.rawValue))
                    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
                    context.fill(drawRect)
                }
                return true
            default:
                guard ProceduralGlyphRenderer.supports(codePoint: codePoint) else { return false }
                context.scaleBy(x: safeScale, y: safeScale)
                return ProceduralGlyphRenderer.draw(
                    codePoint: codePoint,
                    in: context,
                    cellOrigin: .zero,
                    cellSize: cellSize,
                    scale: safeScale,
                    color: TTColor.white,
                    baseThicknessPx: baseThicknessPx
                )
            }
        }
        return drew ? CustomGlyphBitmap(width: cellWidthPx, height: cellHeightPx, pixels: pixels) : nil
    }

    private func renderCustomGlyphBitmap(
        codePoint: UInt32,
        cellWidthPx: Int,
        cellHeightPx: Int,
        scale: CGFloat,
        baseThicknessPx: Int,
        antiAlias: Bool
    ) -> CustomGlyphBitmap? {
        Self.renderProceduralOrCustomBitmap(
            codePoint: codePoint,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            scale: scale,
            baseThicknessPx: baseThicknessPx,
            antiAlias: antiAlias
        )
    }
}

/// Manages GPU textures for inline images (Sixel / iTerm2) and Kitty graphics placements.
final class MetalTextureStore {
    private let device: MTLDevice
    private let textureLoader: MTKTextureLoader
    private let imageTextureCache = NSMapTable<AnyObject, MTLTexture>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private var kittyTextureCache: [UInt32: (signature: KittyImageSignature, texture: MTLTexture)] = [:]

    init(device: MTLDevice) {
        self.device = device
        self.textureLoader = MTKTextureLoader(device: device)
    }

    func texture(for image: TerminalView.AppleImage) -> MTLTexture? {
        if let cached = imageTextureCache.object(forKey: image) {
            return cached
        }
        var texture: MTLTexture?
        if let cgImg = cgImage(from: image.image) {
            texture = try? textureLoader.newTexture(cgImage: cgImg, options: textureOptions())
        }
        if texture == nil, let data = image.image.tiffRepresentation {
            texture = try? textureLoader.newTexture(data: data, options: textureOptions())
        }
        if let texture {
            imageTextureCache.setObject(texture, forKey: image)
        }
        return texture
    }

    func kittyTexture(imageId: UInt32, terminal: Terminal) -> MTLTexture? {
        guard let kittyImage = terminal.kittyGraphicsState.imagesById[imageId] else {
            return nil
        }
        let signature = kittySignature(for: kittyImage.payload)
        if let cached = kittyTextureCache[imageId], cached.signature == signature {
            return cached.texture
        }
        let texture: MTLTexture?
        switch kittyImage.payload {
        case .png(let data):
            texture = try? textureLoader.newTexture(data: data, options: textureOptions())
        case .rgba(let bytes, let width, let height):
            texture = textureFromRGBA(bytes: bytes, width: width, height: height)
        }
        if let texture {
            kittyTextureCache[imageId] = (signature, texture)
        }
        return texture
    }

    func pruneKittyTextures(terminal: Terminal?) {
        guard let terminal else {
            kittyTextureCache.removeAll()
            return
        }
        guard !kittyTextureCache.isEmpty else { return }
        let liveIds = terminal.kittyGraphicsState.imagesById
        let staleIds = kittyTextureCache.keys.filter { liveIds[$0] == nil }
        for id in staleIds {
            kittyTextureCache.removeValue(forKey: id)
        }
    }

    static func kittyAspectFitRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, rect.width > 0, rect.height > 0 else {
            return rect
        }
        let scale = min(rect.width / imageSize.width, rect.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(
            x: rect.origin.x + (rect.width - width) / 2,
            y: rect.origin.y + (rect.height - height) / 2,
            width: width,
            height: height
        )
    }

    private func kittySignature(for payload: KittyGraphicsPayload) -> KittyImageSignature {
        switch payload {
        case .png(let data):
            return KittyImageSignature(kind: 1, width: 0, height: 0, byteCount: data.count, headHash: hashBytes(data, limit: 64))
        case .rgba(let bytes, let width, let height):
            return KittyImageSignature(kind: 2, width: width, height: height, byteCount: bytes.count, headHash: hashBytes(Data(bytes), limit: 64))
        }
    }

    private func hashBytes(_ data: Data, limit: Int) -> UInt32 {
        let count = min(limit, data.count)
        guard count > 0 else { return 0 }
        var hash: UInt32 = 2166136261
        for byte in data.prefix(count) {
            hash ^= UInt32(byte)
            hash &*= 16777619
        }
        return hash
    }

    private func textureFromRGBA(bytes: [UInt8], width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    private func cgImage(from image: TTImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        if let cgImg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
            return cgImg
        }
        guard let data = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data) else {
            return nil
        }
        return bitmap.cgImage
    }

    private func textureOptions() -> [MTKTextureLoader.Option: Any] {
        [
            .SRGB: false,
            .origin: MTKTextureLoader.Origin.bottomLeft
        ]
    }
}
#endif
