#if os(macOS)
import Foundation
import Metal
import AppKit

extension MetalRowBuilder {
    func appendCustomBoxAndBlockGlyphs(
        lineInfo: ViewLineInfo,
        terminalView: TerminalView,
        cellWidthPx: CGFloat,
        cellHeightPx: CGFloat,
        baseCellWidthPx: Int,
        baseCellHeightPx: Int,
        scale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        output: inout [TextCell]
    ) {
        let minThicknessPx = max(1, Int(round(scale)))
        let baseThicknessPx = max(minThicknessPx, Int(round(scale * terminalView.fontSet.underlineThickness() * 1.35)))
        let antiAliasBlocks = terminalView.antiAliasCustomBlockGlyphs

        let proceduralStyle = SIMD4<Float>(0, 0, 1, 0)
        let exactRowHeightPx = max(1, Int(ceil(cellHeightPx - 1e-4)))

        for item in lineInfo.boxDrawings {
            let pxX0 = Int(round(CGFloat(item.column) * cellWidthPx))
            let pxX1 = Int(round(CGFloat(item.column + item.columnWidth) * cellWidthPx))
            let itemWidthPx = max(1, pxX1 - pxX0)
            guard let entry = atlasStore.customGlyphEntry(
                codePoint: item.codePoint, cellWidthPx: itemWidthPx, cellHeightPx: exactRowHeightPx,
                scale: scale, baseThicknessPx: baseThicknessPx, antiAlias: false
            ) else { continue }
            let curAtlasSize = Float(atlasStore.grayscaleAtlas.size)
            let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                x0: CGFloat(pxX0), y0: 0, x1: CGFloat(pxX1), y1: CGFloat(exactRowHeightPx), renderMode: renderMode, pivotY: pivotY
            )
            let u0 = Float(entry.region.x) / curAtlasSize
            let v0 = Float(entry.region.y) / curAtlasSize
            let u1 = Float(entry.region.x + entry.region.width) / curAtlasSize
            let v1 = Float(entry.region.y + entry.region.height) / curAtlasSize
            if let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, u0, v0, u1, v1, clipRect) {
                output.append(MetalGeometry.makeTextCell(
                    x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
                    u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
                    color: MetalGeometry.colorToSIMD(item.foregroundColor),
                    styleParams: proceduralStyle
                ))
            }
        }

        for element in lineInfo.blockElements {
            let pxX0 = Int(round(CGFloat(element.column) * cellWidthPx))
            let pxX1 = Int(round(CGFloat(element.column + element.columnWidth) * cellWidthPx))
            let itemWidthPx = max(1, pxX1 - pxX0)
            guard let entry = atlasStore.customGlyphEntry(
                codePoint: element.codePoint, cellWidthPx: itemWidthPx, cellHeightPx: exactRowHeightPx,
                scale: scale, baseThicknessPx: 0, antiAlias: antiAliasBlocks
            ) else { continue }
            let curAtlasSize = Float(atlasStore.grayscaleAtlas.size)
            let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                x0: CGFloat(pxX0), y0: 0, x1: CGFloat(pxX1), y1: CGFloat(exactRowHeightPx), renderMode: renderMode, pivotY: pivotY
            )
            let u0 = Float(entry.region.x) / curAtlasSize
            let v0 = Float(entry.region.y) / curAtlasSize
            let u1 = Float(entry.region.x + entry.region.width) / curAtlasSize
            let v1 = Float(entry.region.y + entry.region.height) / curAtlasSize
            if let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, u0, v0, u1, v1, clipRect) {
                output.append(MetalGeometry.makeTextCell(
                    x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
                    u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
                    color: MetalGeometry.colorToSIMD(element.foregroundColor),
                    styleParams: proceduralStyle
                ))
            }
        }

        for item in lineInfo.proceduralGlyphs {
            let pxX0 = Int(round(CGFloat(item.column) * cellWidthPx))
            let pxX1 = Int(round(CGFloat(item.column + item.columnWidth) * cellWidthPx))
            let itemWidthPx = max(1, pxX1 - pxX0)
            guard let entry = atlasStore.customGlyphEntry(
                codePoint: item.codePoint, cellWidthPx: itemWidthPx, cellHeightPx: exactRowHeightPx,
                scale: scale, baseThicknessPx: baseThicknessPx, antiAlias: true
            ) else { continue }
            let curAtlasSize = Float(atlasStore.grayscaleAtlas.size)
            let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                x0: CGFloat(pxX0), y0: 0, x1: CGFloat(pxX1), y1: CGFloat(exactRowHeightPx), renderMode: renderMode, pivotY: pivotY
            )
            let u0 = Float(entry.region.x) / curAtlasSize
            let v0 = Float(entry.region.y) / curAtlasSize
            let u1 = Float(entry.region.x + entry.region.width) / curAtlasSize
            let v1 = Float(entry.region.y + entry.region.height) / curAtlasSize
            if let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, u0, v0, u1, v1, clipRect) {
                output.append(MetalGeometry.makeTextCell(
                    x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
                    u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
                    color: MetalGeometry.colorToSIMD(item.foregroundColor),
                    styleParams: proceduralStyle
                ))
            }
        }
    }

    func appendLineImages(
        images: [TerminalImage],
        terminalView: TerminalView,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        scale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        under: inout [ImageDraw],
        over: inout [ImageDraw],
        other: inout [ImageDraw]
    ) {
        var underImages: [TerminalView.AppleImage] = []
        var overImages: [TerminalView.AppleImage] = []
        var plainImages: [TerminalView.AppleImage] = []
        for item in images {
            guard let img = item as? TerminalView.AppleImage else { continue }
            if img.kittyIsKitty {
                if img.kittyZIndex < 0 { underImages.append(img) } else { overImages.append(img) }
            } else {
                plainImages.append(img)
            }
        }
        let sortKitty: (TerminalView.AppleImage, TerminalView.AppleImage) -> Bool = { lhs, rhs in
            if lhs.kittyZIndex != rhs.kittyZIndex { return lhs.kittyZIndex < rhs.kittyZIndex }
            return (lhs.kittyImageId ?? 0) < (rhs.kittyImageId ?? 0)
        }
        underImages.sort(by: sortKitty)
        overImages.sort(by: sortKitty)

        let offsetScale = terminalView.getImageScale()
        let unitUV = CGRect(x: 0, y: 0, width: 1, height: 1)

        for img in underImages {
            guard let tex = textureStore.texture(for: img) else { continue }
            let rect = CGRect(
                x: CGFloat(img.col) * cellWidth + CGFloat(img.kittyPixelOffsetX) / offsetScale,
                y: cellHeight - CGFloat(img.pixelHeight) + CGFloat(img.kittyPixelOffsetY) / offsetScale,
                width: CGFloat(img.pixelWidth), height: CGFloat(img.pixelHeight)
            )
            if let draw = makeImageDraw(texture: tex, rect: rect, uvRect: unitUV, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, scale: scale) {
                under.append(draw)
            }
        }
        for img in overImages {
            guard let tex = textureStore.texture(for: img) else { continue }
            let rect = CGRect(
                x: CGFloat(img.col) * cellWidth + CGFloat(img.kittyPixelOffsetX) / offsetScale,
                y: cellHeight - CGFloat(img.pixelHeight) + CGFloat(img.kittyPixelOffsetY) / offsetScale,
                width: CGFloat(img.pixelWidth), height: CGFloat(img.pixelHeight)
            )
            if let draw = makeImageDraw(texture: tex, rect: rect, uvRect: unitUV, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, scale: scale) {
                over.append(draw)
            }
        }
        for img in plainImages {
            guard let tex = textureStore.texture(for: img) else { continue }
            let rect = CGRect(
                x: CGFloat(img.col) * cellWidth,
                y: cellHeight - CGFloat(img.pixelHeight),
                width: CGFloat(img.pixelWidth), height: CGFloat(img.pixelHeight)
            )
            if let draw = makeImageDraw(texture: tex, rect: rect, uvRect: unitUV, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, scale: scale) {
                other.append(draw)
            }
        }
    }

    func appendKittyPlaceholders(
        placeholders: [KittyPlaceholderCell],
        virtualPlacementsByImageId: [UInt32: [KittyPlacementRecord]],
        terminalView: TerminalView,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        scale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        output: inout [ImageDraw]
    ) {
        let offsetScale = terminalView.getImageScale()
        for placeholder in placeholders {
            guard let records = virtualPlacementsByImageId[placeholder.imageId],
                  let record = records.first(where: { r in
                      (placeholder.placementId == 0 || r.placementId == placeholder.placementId)
                          && r.cols > placeholder.placeholderCol && r.rows > placeholder.placeholderRow
                          && r.cols > 0 && r.rows > 0
                  }),
                  let tex = textureStore.kittyTexture(imageId: placeholder.imageId, terminal: terminalView.terminal) else {
                continue
            }
            let placementRect = CGRect(
                x: CGFloat(placeholder.col - placeholder.placeholderCol) * cellWidth + CGFloat(record.pixelOffsetX) / offsetScale,
                y: CGFloat(placeholder.placeholderRow - (record.rows - 1)) * cellHeight + CGFloat(record.pixelOffsetY) / offsetScale,
                width: CGFloat(record.cols) * cellWidth,
                height: CGFloat(record.rows) * cellHeight
            )
            guard placementRect.width > 0, placementRect.height > 0 else { continue }
            let imageSize = CGSize(width: CGFloat(tex.width) / scale, height: CGFloat(tex.height) / scale)
            let imageRect = MetalTextureStore.kittyAspectFitRect(imageSize: imageSize, in: placementRect)
            let cellRect = CGRect(x: CGFloat(placeholder.col) * cellWidth, y: 0, width: cellWidth, height: cellHeight)
            let visible = imageRect.intersection(cellRect)
            guard !visible.isEmpty else { continue }
            let uvRect = CGRect(
                x: (visible.minX - imageRect.minX) / imageRect.width,
                y: (visible.minY - imageRect.minY) / imageRect.height,
                width: visible.width / imageRect.width,
                height: visible.height / imageRect.height
            )
            if let draw = makeImageDraw(texture: tex, rect: visible, uvRect: uvRect, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, scale: scale) {
                output.append(draw)
            }
        }
    }

    private func makeImageDraw(
        texture: MTLTexture,
        rect: CGRect,
        uvRect: CGRect,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        scale: CGFloat
    ) -> ImageDraw? {
        let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
            x0: rect.minX * scale, y0: rect.minY * scale,
            x1: rect.maxX * scale, y1: rect.maxY * scale,
            renderMode: renderMode, pivotY: pivotY
        )
        guard let clipped = MetalGeometry.clipRect(
            tx0, ty0, tx1, ty1,
            Float(uvRect.minX), Float(uvRect.minY), Float(uvRect.maxX), Float(uvRect.maxY),
            clipRect
        ) else {
            return nil
        }
        let vertices = MetalGeometry.glyphQuadVertices(
            x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
            u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
            color: SIMD4<Float>(1, 1, 1, 1)
        )
        return ImageDraw(texture: texture, vertices: vertices)
    }
}
#endif
