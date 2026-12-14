import Foundation

/// Per-row prepared M2 image draws and cache invalidation signature.
struct TerminalRowImageBundle: Sendable {
    let underImages: [TerminalPreparedImageDraw]
    let placeholderImages: [TerminalPreparedImageDraw]
    let overImages: [TerminalPreparedImageDraw]
    let kittyPlaceholderColumns: Set<Int>
    let signature: UInt64

    static let empty = TerminalRowImageBundle(
        underImages: [],
        placeholderImages: [],
        overImages: [],
        kittyPlaceholderColumns: [],
        signature: 0
    )
}

/// Maps frame-scoped M2 image placements (Kitty regular + Unicode virtual placements, Sixel,
/// iTerm2 inline) into atlas/texture-free `TerminalPreparedImageDraw` instructions per row.
enum TerminalImagePlacementBuilder {
    struct IndexedFrameImages {
        let directPlacements: [TerminalImagePlacement]
        let virtualByImageID: [UInt32: [TerminalImagePlacement]]
        let resources: [ImageResourceKey: TerminalImageResource]
        let isEmpty: Bool

        init(frameImages: TerminalFrameImages) {
            self.resources = frameImages.resources
            guard !frameImages.visiblePlacements.isEmpty else {
                self.directPlacements = []
                self.virtualByImageID = [:]
                self.isEmpty = true
                return
            }
            var direct: [TerminalImagePlacement] = []
            var virtualMap: [UInt32: [TerminalImagePlacement]] = [:]
            direct.reserveCapacity(frameImages.visiblePlacements.count)
            for placement in frameImages.visiblePlacements {
                switch placement.kind {
                case .inline, .kittyDirect:
                    direct.append(placement)
                case .kittyVirtual:
                    if let imageID = placement.kittyImageID {
                        virtualMap[imageID, default: []].append(placement)
                    }
                }
            }
            self.directPlacements = direct
            self.virtualByImageID = virtualMap
            self.isEmpty = direct.isEmpty && virtualMap.isEmpty
        }
    }

    static func buildRowImages(
        line: TerminalFrameLine,
        absoluteRow: Int,
        cols: Int,
        indexedImages: IndexedFrameImages,
        layout: TerminalLayoutSnapshot
    ) -> TerminalRowImageBundle {
        let placeholders = decodeKittyPlaceholders(in: line, absoluteRow: absoluteRow, cols: cols)
        let placeholderColumns = Set(placeholders.map(\.col))

        guard !indexedImages.isEmpty else {
            if placeholderColumns.isEmpty {
                return .empty
            }
            return TerminalRowImageBundle(
                underImages: [],
                placeholderImages: [],
                overImages: [],
                kittyPlaceholderColumns: placeholderColumns,
                signature: 0
            )
        }

        let cellWPx = layout.cellMetrics.widthPixels
        let cellHPx = layout.cellMetrics.heightPixels
        let renderMode = line.renderMode
        let rowWidthPx = Float(Double(cols) * cellWPx)
        let clipRect: TerminalGPUClipRect? = (renderMode == .doubledTop || renderMode == .doubledDown)
            ? TerminalGPUClipRect(minX: 0, minY: 0, maxX: rowWidthPx, maxY: Float(cellHPx))
            : nil
        let pivotY: Double = (renderMode == .doubledTop) ? cellHPx : 0.0

        var under: [TerminalPreparedImageDraw] = []
        var over: [TerminalPreparedImageDraw] = []
        var placeholderDraws: [TerminalPreparedImageDraw] = []
        var hasher = Hasher()
        var hasAnyImage = false

        // 1. Direct & inline placements intersecting `absoluteRow`.
        for placement in indexedImages.directPlacements {
            guard absoluteRow >= placement.absoluteRow && absoluteRow < placement.absoluteRow + placement.rows else {
                continue
            }
            let resource = indexedImages.resources[placement.resourceKey]
            hashPlacement(&hasher, placement: placement, resource: resource)
            hasAnyImage = true

            guard let draw = buildDirectSlice(
                placement: placement,
                resource: resource,
                rowOffset: absoluteRow - placement.absoluteRow,
                cellWPx: cellWPx,
                cellHPx: cellHPx,
                renderMode: renderMode,
                pivotY: pivotY,
                clipRect: clipRect
            ) else {
                continue
            }
            if draw.zIndex < 0 {
                under.append(draw)
            } else {
                over.append(draw)
            }
        }

        // 2. Kitty Unicode placeholder cells (`U+10EEEE`) resolved against `.kittyVirtual` placements.
        for placeholder in placeholders {
            guard let candidates = indexedImages.virtualByImageID[placeholder.imageId],
                  let placement = candidates.first(where: { candidate in
                      (placeholder.placementId == 0 || candidate.kittyPlacementID == placeholder.placementId)
                          && candidate.cols > placeholder.placeholderCol
                          && candidate.rows > placeholder.placeholderRow
                  }) else {
                continue
            }
            let resource = indexedImages.resources[placement.resourceKey]
            hashPlacement(&hasher, placement: placement, resource: resource)
            hasher.combine(placeholder.col)
            hasher.combine(placeholder.placeholderRow)
            hasher.combine(placeholder.placeholderCol)
            hasAnyImage = true

            if let draw = buildVirtualPlaceholderCell(
                placeholder: placeholder,
                placement: placement,
                resource: resource,
                cellWPx: cellWPx,
                cellHPx: cellHPx,
                renderMode: renderMode,
                pivotY: pivotY,
                clipRect: clipRect
            ) {
                placeholderDraws.append(draw)
            }
        }

        let sortOrder: (TerminalPreparedImageDraw, TerminalPreparedImageDraw) -> Bool = { lhs, rhs in
            if lhs.zIndex != rhs.zIndex { return lhs.zIndex < rhs.zIndex }
            return lhs.placementID < rhs.placementID
        }
        under.sort(by: sortOrder)
        over.sort(by: sortOrder)

        let signature: UInt64 = hasAnyImage ? UInt64(bitPattern: Int64(hasher.finalize())) : 0
        return TerminalRowImageBundle(
            underImages: under,
            placeholderImages: placeholderDraws,
            overImages: over,
            kittyPlaceholderColumns: placeholderColumns,
            signature: signature
        )
    }

    // MARK: - Placement Geometry

    private static func buildDirectSlice(
        placement: TerminalImagePlacement,
        resource: TerminalImageResource?,
        rowOffset: Int,
        cellWPx: Double,
        cellHPx: Double,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?
    ) -> TerminalPreparedImageDraw? {
        let boxW = placement.pixelWidth > 0 ? Double(placement.pixelWidth) : Double(placement.cols) * cellWPx
        let boxH = placement.pixelHeight > 0 ? Double(placement.pixelHeight) : Double(placement.rows) * cellHPx
        guard boxW > 0, boxH > 0 else { return nil }

        let boxX = Double(placement.col) * cellWPx + Double(placement.pixelOffsetX)
        let boxTopTD = Double(placement.pixelOffsetY)

        let fittedX: Double
        let fittedTopTD: Double
        let fittedW: Double
        let fittedH: Double
        if placement.preserveAspectRatio,
           placement.pixelWidth == 0,
           placement.pixelHeight == 0,
           let res = resource, res.pixelWidth > 0, res.pixelHeight > 0 {
            let imgW = max(1.0, Double(res.pixelWidth) * Double(max(0.0001, placement.uvWidth)))
            let imgH = max(1.0, Double(res.pixelHeight) * Double(max(0.0001, placement.uvHeight)))
            let fit = min(boxW / imgW, boxH / imgH)
            fittedW = imgW * fit
            fittedH = imgH * fit
            fittedX = boxX + (boxW - fittedW) * 0.5
            fittedTopTD = boxTopTD + (boxH - fittedH) * 0.5
        } else {
            fittedX = boxX
            fittedTopTD = boxTopTD
            fittedW = boxW
            fittedH = boxH
        }
        let fittedBotTD = fittedTopTD + fittedH

        let rowTopTD = Double(rowOffset) * cellHPx
        let rowBotTD = rowTopTD + cellHPx
        let visTopTD = max(rowTopTD, fittedTopTD)
        let visBotTD = min(rowBotTD, fittedBotTD)
        guard visBotTD > visTopTD else { return nil }

        // Row-local bottom-left pixels: y = 0 at row bottom, y = cellHPx at row top.
        let rectY0 = rowBotTD - visBotTD
        let rectY1 = rowBotTD - visTopTD
        let rectX0 = fittedX
        let rectX1 = fittedX + fittedW

        // Bottom-left normalized UV matching `Shaders.metal` (`v = 0` bottom, `v = 1` top).
        let fracBottom = (fittedBotTD - visBotTD) / fittedH
        let fracTop = (fittedBotTD - visTopTD) / fittedH
        let uvX0 = placement.uvOriginX
        let uvX1 = placement.uvOriginX + placement.uvWidth
        let uvY0 = placement.uvOriginY + Float(fracBottom) * placement.uvHeight
        let uvY1 = placement.uvOriginY + Float(fracTop) * placement.uvHeight

        let deferAspectFitToGPU = placement.preserveAspectRatio
            && placement.pixelWidth == 0
            && placement.pixelHeight == 0
            && (resource == nil || resource!.pixelWidth <= 0 || resource!.pixelHeight <= 0)

        return makePreparedImageDraw(
            placement: placement,
            rectX0: rectX0, rectY0: rectY0, rectX1: rectX1, rectY1: rectY1,
            uvX0: uvX0, uvY0: uvY0, uvX1: uvX1, uvY1: uvY1,
            isPlaceholder: false,
            preserveAspectRatio: deferAspectFitToGPU,
            renderMode: renderMode,
            pivotY: pivotY,
            clipRect: clipRect
        )
    }

    private static func buildVirtualPlaceholderCell(
        placeholder: KittyPlaceholderCell,
        placement: TerminalImagePlacement,
        resource: TerminalImageResource?,
        cellWPx: Double,
        cellHPx: Double,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?
    ) -> TerminalPreparedImageDraw? {
        let placeW = Double(placement.cols) * cellWPx
        let placeH = Double(placement.rows) * cellHPx
        guard placeW > 0, placeH > 0 else { return nil }

        // Row-local bottom-left coordinates (`+Y` upward): positive Kitty `pixelOffsetY` shifts downward.
        let placeX0 = Double(placeholder.col - placeholder.placeholderCol) * cellWPx + Double(placement.pixelOffsetX)
        let placeY0 = Double(placeholder.placeholderRow - (placement.rows - 1)) * cellHPx - Double(placement.pixelOffsetY)

        let imgX0: Double
        let imgY0: Double
        let imgW: Double
        let imgH: Double
        if placement.preserveAspectRatio, let res = resource, res.pixelWidth > 0, res.pixelHeight > 0 {
            let rw = Double(res.pixelWidth)
            let rh = Double(res.pixelHeight)
            let fit = min(placeW / rw, placeH / rh)
            imgW = rw * fit
            imgH = rh * fit
            imgX0 = placeX0 + (placeW - imgW) * 0.5
            imgY0 = placeY0 + (placeH - imgH) * 0.5
        } else {
            imgX0 = placeX0
            imgY0 = placeY0
            imgW = placeW
            imgH = placeH
        }

        let cellX0 = Double(placeholder.col) * cellWPx
        let cellX1 = cellX0 + cellWPx
        let visX0 = max(cellX0, imgX0)
        let visX1 = min(cellX1, imgX0 + imgW)
        let visY0 = max(0.0, imgY0)
        let visY1 = min(cellHPx, imgY0 + imgH)
        guard visX1 > visX0, visY1 > visY0 else { return nil }

        let uvX0 = placement.uvOriginX + Float((visX0 - imgX0) / imgW) * placement.uvWidth
        let uvX1 = placement.uvOriginX + Float((visX1 - imgX0) / imgW) * placement.uvWidth
        let uvY0 = placement.uvOriginY + Float((visY0 - imgY0) / imgH) * placement.uvHeight
        let uvY1 = placement.uvOriginY + Float((visY1 - imgY0) / imgH) * placement.uvHeight

        return makePreparedImageDraw(
            placement: placement,
            rectX0: visX0, rectY0: visY0, rectX1: visX1, rectY1: visY1,
            uvX0: uvX0, uvY0: uvY0, uvX1: uvX1, uvY1: uvY1,
            isPlaceholder: true,
            preserveAspectRatio: placement.preserveAspectRatio,
            renderMode: renderMode,
            pivotY: pivotY,
            clipRect: clipRect
        )
    }

    private static func makePreparedImageDraw(
        placement: TerminalImagePlacement,
        rectX0: Double, rectY0: Double, rectX1: Double, rectY1: Double,
        uvX0: Float, uvY0: Float, uvX1: Float, uvY1: Float,
        isPlaceholder: Bool,
        preserveAspectRatio: Bool,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?
    ) -> TerminalPreparedImageDraw? {
        let t = TerminalRowGeometry.transformRect(
            x0: rectX0, y0: rectY0, x1: rectX1, y1: rectY1,
            renderMode: renderMode, pivotY: pivotY
        )
        guard let clipped = TerminalRowGeometry.clipUVRect(
            x0: t.0, y0: t.1, x1: t.2, y1: t.3,
            u0: uvX0, v0: uvY0, u1: uvX1, v1: uvY1,
            clip: clipRect
        ) else {
            return nil
        }
        return TerminalPreparedImageDraw(
            placementID: placement.id,
            resourceKey: placement.resourceKey,
            rectX0: clipped.x0,
            rectY0: clipped.y0,
            rectX1: clipped.x1,
            rectY1: clipped.y1,
            uvX0: clipped.u0,
            uvY0: clipped.v0,
            uvX1: clipped.u1,
            uvY1: clipped.v1,
            zIndex: placement.zIndex,
            isPlaceholder: isPlaceholder,
            preserveAspectRatio: preserveAspectRatio,
            clip: nil
        )
    }

    private static func decodeKittyPlaceholders(
        in line: TerminalFrameLine,
        absoluteRow: Int,
        cols: Int
    ) -> [KittyPlaceholderCell] {
        let limit = min(cols, line.cells.count)
        var result: [KittyPlaceholderCell] = []
        var previous: KittyPlaceholderCell?
        var previousAttr: Attribute?

        var col = 0
        while col < limit {
            let cell = line.cells[col]
            let span = max(1, Int(cell.width))
            if cell.width == 0 {
                col += 1
                continue
            }
            let character: Character
            if let grapheme = line.graphemes[col], let first = grapheme.first {
                character = first
            } else if cell.code != 0 {
                character = cell.getCharacter()
            } else {
                previous = nil
                previousAttr = nil
                col += span
                continue
            }

            if character.unicodeScalars.first?.value == KittyPlaceholder.baseScalar,
               let decoded = KittyPlaceholderDecoder.decode(
                character: character,
                attribute: cell.attribute,
                row: absoluteRow,
                col: col,
                previous: previous,
                previousAttribute: previousAttr
               ) {
                result.append(decoded)
                previous = decoded
                previousAttr = cell.attribute
            } else {
                previous = nil
                previousAttr = nil
            }
            col += span
        }
        return result
    }

    private static func hashPlacement(
        _ hasher: inout Hasher,
        placement: TerminalImagePlacement,
        resource: TerminalImageResource?
    ) {
        hasher.combine(placement)
        if let res = resource {
            hasher.combine(res.pixelWidth)
            hasher.combine(res.pixelHeight)
        }
    }
}
