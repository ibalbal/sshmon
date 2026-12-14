import Foundation

/// Guard-owned M2 image resource & placement state.
///
/// Accessed exclusively while holding `TerminalStateGuard.lock`. Produces immutable
/// `TerminalFrameImages` slices containing ONLY placements intersecting `start..<end`
/// (visible + overscan) and their referenced immutable resources, with zero ImageIO calls,
/// zero unnecessary heap allocations on the 0/1-image hot path, and off-lock retirement of
/// all replaced or deleted resources.
final class TerminalGuardImages {
    /// Stack-allocated deduplicator avoiding `Set<UInt64>` heap allocation on the 0/1-placement hot path.
    private struct SeenPlacementTracker {
        private var firstID: UInt64 = 0
        private var hasFirst = false
        private var overflow: Set<UInt64>?

        mutating func insert(_ id: UInt64) -> Bool {
            if !hasFirst {
                firstID = id
                hasFirst = true
                return true
            }
            if id == firstID { return false }
            if overflow == nil {
                var set = Set<UInt64>()
                set.reserveCapacity(4)
                set.insert(firstID)
                set.insert(id)
                overflow = set
                return true
            }
            return overflow!.insert(id).inserted
        }
    }

    private(set) var sourceGeneration: UInt64 = 1
    private(set) var imageRevision: UInt64 = 0
    private(set) var placementRevision: UInt64 = 0
    private var nextResourceID: UInt64 = 0
    private var nextPlacementID: UInt64 = 0
    private var kittyMetaByImageID: [UInt32: (resourceID: UInt64, revision: UInt64)] = [:]
    private var kittyResources: [UInt32: TerminalImageResource] = [:]
    var virtualNormalByImageID: [UInt32: [UInt32: GuardedVirtualPlacement]] = [:]
    var virtualAltByImageID: [UInt32: [UInt32: GuardedVirtualPlacement]] = [:]

    init(terminal: Terminal) {
        var ignored: [Any] = []
        if !terminal.kittyGraphicsState.imagesById.isEmpty {
            for (imageId, entry) in terminal.kittyGraphicsState.imagesById {
                didStoreKittyImage(imageId: imageId, payload: entry.payload, replaced: nil, retired: &ignored)
            }
        }
        if !terminal.kittyGraphicsState.placementsByKey.isEmpty {
            for record in terminal.kittyGraphicsState.placementsByKey.values where record.isVirtual {
                didRegisterKittyPlacement(record)
            }
        }
    }

    var header: TerminalGuardImagesHeader {
        TerminalGuardImagesHeader(
            sourceGeneration: sourceGeneration,
            imageRevision: imageRevision,
            placementRevision: placementRevision
        )
    }

    func allocateResourceID() -> UInt64 {
        nextResourceID &+= 1
        return nextResourceID
    }

    func allocatePlacementID() -> UInt64 {
        nextPlacementID &+= 1
        return nextPlacementID
    }

    func bumpImageRevision() { imageRevision &+= 1 }
    func bumpPlacementRevision() { placementRevision &+= 1 }

    func kittyResource(for imageId: UInt32) -> TerminalImageResource? {
        kittyResources[imageId]
    }

    /// Stores or replaces a Kitty image resource under lock without ImageIO overhead.
    /// Pass `predecodedRGBAData` when the caller already holds an immutable `Data` buffer for raw RGBA
    /// to avoid copying pixel bytes under the guard lock.
    func didStoreKittyImage(
        imageId: UInt32,
        payload: KittyGraphicsPayload,
        replaced: KittyGraphicsImage?,
        predecodedRGBAData: Data? = nil,
        retired: inout [Any]
    ) {
        if let replaced { retired.append(replaced) }

        let meta: (resourceID: UInt64, revision: UInt64)
        if let existing = kittyMetaByImageID[imageId] {
            meta = (existing.resourceID, existing.revision &+ 1)
        } else {
            meta = (allocateResourceID(), 1)
        }
        kittyMetaByImageID[imageId] = meta

        let key = ImageResourceKey(
            sourceGeneration: sourceGeneration,
            resourceID: meta.resourceID,
            revision: meta.revision
        )
        let resource: TerminalImageResource
        switch payload {
        case .png(let data):
            // Fast O(1) pure-Swift PNG IHDR parse avoids ImageIO/CoreGraphics overhead under lock.
            let dims = Self.parsePNGHeaderDimensionsFast(from: data)
                ?? Self.imagePixelDimensions(from: data)
                ?? (width: 0, height: 0)
            resource = TerminalImageResource(
                key: key,
                payload: .png(data),
                pixelWidth: dims.width,
                pixelHeight: dims.height
            )
        case .rgba(let bytes, let width, let height):
            let required = width > 0 && height > 0 ? width * height * 4 : 0
            let rgbaData: Data
            if let predecodedRGBAData, required > 0, predecodedRGBAData.count >= required {
                rgbaData = predecodedRGBAData
            } else {
                rgbaData = Data(bytes)
            }
            resource = TerminalImageResource(
                key: key,
                payload: .rgba(bytes: rgbaData, width: width, height: height, isPremultiplied: false),
                pixelWidth: width,
                pixelHeight: height
            )
        }
        if let oldResource = kittyResources.updateValue(resource, forKey: imageId) {
            retired.append(oldResource)
        }
        imageRevision &+= 1
    }

    func didRemoveKittyImage(
        imageId: UInt32,
        removed: KittyGraphicsImage,
        retired: inout [Any]
    ) {
        retired.append(removed)
        if let oldResource = kittyResources.removeValue(forKey: imageId) {
            retired.append(oldResource)
        }
        imageRevision &+= 1
    }

    func didClearAllKitty(
        removedImages: [UInt32: KittyGraphicsImage],
        hadPlacements: Bool,
        retired: inout [Any]
    ) {
        let hadResources = !removedImages.isEmpty || !kittyResources.isEmpty
        let hadVirtual = !virtualNormalByImageID.isEmpty || !virtualAltByImageID.isEmpty
        if !removedImages.isEmpty { retired.append(removedImages) }
        if !kittyResources.isEmpty {
            retired.append(kittyResources)
            kittyResources.removeAll(keepingCapacity: false)
        }
        if !virtualNormalByImageID.isEmpty {
            retired.append(virtualNormalByImageID)
            virtualNormalByImageID.removeAll(keepingCapacity: false)
        }
        if !virtualAltByImageID.isEmpty {
            retired.append(virtualAltByImageID)
            virtualAltByImageID.removeAll(keepingCapacity: false)
        }
        if hadResources { imageRevision &+= 1 }
        if hadPlacements || hadVirtual { placementRevision &+= 1 }
    }

    func didRegisterKittyPlacement(_ record: KittyPlacementRecord) {
        if record.isVirtual {
            let entry = GuardedVirtualPlacement(
                id: allocatePlacementID(),
                imageId: record.imageId,
                placementId: record.placementId,
                col: record.col,
                row: record.row,
                cols: record.cols,
                rows: record.rows,
                pixelOffsetX: record.pixelOffsetX,
                pixelOffsetY: record.pixelOffsetY,
                zIndex: record.zIndex,
                isAlternateBuffer: record.isAlternateBuffer
            )
            if record.isAlternateBuffer {
                virtualAltByImageID[record.imageId, default: [:]][record.placementId] = entry
            } else {
                virtualNormalByImageID[record.imageId, default: [:]][record.placementId] = entry
            }
        } else {
            removeVirtualKey(imageId: record.imageId, placementId: record.placementId)
        }
        placementRevision &+= 1
    }

    func didUpdateKittyPlacementPosition(
        key: KittyPlacementKey,
        row: Int,
        col: Int,
        isAlternate: Bool
    ) {
        if isAlternate {
            virtualAltByImageID[key.imageId]?[key.placementId]?.row = row
            virtualAltByImageID[key.imageId]?[key.placementId]?.col = col
        } else {
            virtualNormalByImageID[key.imageId]?[key.placementId]?.row = row
            virtualNormalByImageID[key.imageId]?[key.placementId]?.col = col
        }
        placementRevision &+= 1
    }

    func didRemoveKittyPlacementRecords(_ keys: Set<KittyPlacementKey>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            removeVirtualKey(imageId: key.imageId, placementId: key.placementId)
        }
        placementRevision &+= 1
    }

    func didRestoreState(retired: inout [Any]) {
        invalidateAllSources(retired: &retired)
    }

    func didReset(retired: inout [Any]) {
        invalidateAllSources(retired: &retired)
    }

    private func invalidateAllSources(retired: inout [Any]) {
        if !kittyResources.isEmpty {
            retired.append(kittyResources)
            kittyResources.removeAll(keepingCapacity: false)
        }
        if !virtualNormalByImageID.isEmpty {
            retired.append(virtualNormalByImageID)
            virtualNormalByImageID.removeAll(keepingCapacity: false)
        }
        if !virtualAltByImageID.isEmpty {
            retired.append(virtualAltByImageID)
            virtualAltByImageID.removeAll(keepingCapacity: false)
        }
        sourceGeneration &+= 1
        imageRevision &+= 1
        placementRevision &+= 1
    }

    private func removeVirtualKey(imageId: UInt32, placementId: UInt32) {
        if virtualNormalByImageID[imageId]?.removeValue(forKey: placementId) != nil,
           virtualNormalByImageID[imageId]?.isEmpty == true {
            virtualNormalByImageID.removeValue(forKey: imageId)
        }
        if virtualAltByImageID[imageId]?.removeValue(forKey: placementId) != nil,
           virtualAltByImageID[imageId]?.isEmpty == true {
            virtualAltByImageID.removeValue(forKey: imageId)
        }
    }

    private static func parsePNGHeaderDimensionsFast(from data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 24 else { return nil }
        let b = data.startIndex
        guard data[b] == 0x89, data[b + 1] == 0x50, data[b + 2] == 0x4E, data[b + 3] == 0x47,
              data[b + 4] == 0x0D, data[b + 5] == 0x0A, data[b + 6] == 0x1A, data[b + 7] == 0x0A,
              data[b + 12] == 0x49, data[b + 13] == 0x48, data[b + 14] == 0x44, data[b + 15] == 0x52 else {
            return nil
        }
        let w = (Int(data[b + 16]) << 24) | (Int(data[b + 17]) << 16) | (Int(data[b + 18]) << 8) | Int(data[b + 19])
        let h = (Int(data[b + 20]) << 24) | (Int(data[b + 21]) << 16) | (Int(data[b + 22]) << 8) | Int(data[b + 23])
        return (w > 0 && h > 0) ? (w, h) : nil
    }

    /// Extracts ONLY placements intersecting `range` (`start..<end`, visible + overscan) and their
    /// referenced immutable resources. Strictly O(visible rows + visible placements).
    func copyVisibleImages(
        terminal: Terminal,
        lines: [TerminalFrameLine],
        range: Range<Int>,
        cellMetrics: TerminalCellMetrics
    ) -> TerminalFrameImages {
        let buffer = terminal.buffer
        let activeVirtualMap = terminal.isCurrentBufferAlternate ? virtualAltByImageID : virtualNormalByImageID
        if !buffer.hasAnyImages && activeVirtualMap.isEmpty {
            return TerminalFrameImages(
                sourceGeneration: sourceGeneration,
                imageRevision: imageRevision,
                placementRevision: placementRevision,
                visiblePlacements: [],
                resources: [:]
            )
        }

        var visiblePlacements: [TerminalImagePlacement] = []
        var resources: [ImageResourceKey: TerminalImageResource] = [:]
        var seen = SeenPlacementTracker()

        if buffer.hasAnyImages {
            collectVisibleDirectPlacements(
                buffer: buffer,
                range: range,
                cellHeightPx: cellMetrics.cellHeightPx,
                seen: &seen,
                placements: &visiblePlacements,
                resources: &resources
            )
        }
        if !activeVirtualMap.isEmpty {
            collectVisibleVirtualPlacements(
                lines: lines,
                activeVirtualMap: activeVirtualMap,
                cellMetrics: cellMetrics,
                seen: &seen,
                placements: &visiblePlacements,
                resources: &resources
            )
        }

        if visiblePlacements.count > 1 {
            visiblePlacements.sort { lhs, rhs in
                if lhs.zIndex != rhs.zIndex { return lhs.zIndex < rhs.zIndex }
                if lhs.absoluteRow != rhs.absoluteRow { return lhs.absoluteRow < rhs.absoluteRow }
                if lhs.col != rhs.col { return lhs.col < rhs.col }
                return lhs.id < rhs.id
            }
        }

        return TerminalFrameImages(
            sourceGeneration: sourceGeneration,
            imageRevision: imageRevision,
            placementRevision: placementRevision,
            visiblePlacements: visiblePlacements,
            resources: resources
        )
    }

    private func collectVisibleDirectPlacements(
        buffer: Buffer,
        range: Range<Int>,
        cellHeightPx: Int,
        seen: inout SeenPlacementTracker,
        placements: inout [TerminalImagePlacement],
        resources: inout [ImageResourceKey: TerminalImageResource]
    ) {
        let sourceLines = buffer.lines
        for absRow in range {
            guard let line = sourceLines.existingLine(at: absRow),
                  let lineImages = line.images,
                  !lineImages.isEmpty else {
                continue
            }
            for item in lineImages {
                guard let guarded = item as? GuardedTerminalImage else { continue }
                let box = guarded.placement
                guard seen.insert(box.id) else { continue }
                let resource: TerminalImageResource
                if let kittyID = box.backingKittyImageID {
                    guard let live = kittyResources[kittyID] else { continue }
                    resource = live
                } else if let inlineBox = box.inlineResourceBox {
                    resource = inlineBox.resource
                } else {
                    continue
                }

                let rawTopRow = absRow - guarded.sliceRow
                let topRow: Int
                let rowsSpan: Int
                let pxHeight: Int
                let pxOffsetY: Int
                let uvY: Float
                let uvH: Float
                if rawTopRow >= 0 {
                    topRow = rawTopRow
                    rowsSpan = box.rows
                    pxHeight = box.pixelHeight
                    pxOffsetY = box.pixelOffsetY
                    uvY = box.uvOriginY
                    uvH = box.uvHeight
                } else {
                    let trimmedTop = -rawTopRow
                    rowsSpan = max(1, box.rows - trimmedTop)
                    let totalH = max(1, box.pixelHeight)
                    let trimmedPx = max(0, min(totalH - 1, trimmedTop * cellHeightPx - box.pixelOffsetY))
                    let remainingPx = max(1, totalH - trimmedPx)
                    // Normalized texture UVs are bottom-left (v = 0 bottom, v = 1 top); trimming top rows
                    // retains the bottom `[uvOriginY, uvOriginY + uvHeight * remainingPx / totalH]` span.
                    uvY = box.uvOriginY
                    uvH = box.uvHeight * (Float(remainingPx) / Float(totalH))
                    topRow = 0
                    pxHeight = remainingPx
                    pxOffsetY = 0
                }

                placements.append(
                    TerminalImagePlacement(
                        id: box.id,
                        kind: box.kind,
                        resourceKey: resource.key,
                        kittyImageID: box.kittyImageId,
                        kittyPlacementID: box.kittyPlacementId,
                        absoluteRow: topRow,
                        col: guarded.col,
                        cols: box.cols,
                        rows: rowsSpan,
                        pixelOffsetX: box.pixelOffsetX,
                        pixelOffsetY: pxOffsetY,
                        pixelWidth: box.pixelWidth,
                        pixelHeight: pxHeight,
                        zIndex: box.zIndex,
                        preserveAspectRatio: box.preserveAspectRatio,
                        uvOriginX: box.uvOriginX,
                        uvOriginY: uvY,
                        uvWidth: box.uvWidth,
                        uvHeight: uvH
                    )
                )
                resources[resource.key] = resource
            }
        }
    }

    private func collectVisibleVirtualPlacements(
        lines: [TerminalFrameLine],
        activeVirtualMap: [UInt32: [UInt32: GuardedVirtualPlacement]],
        cellMetrics: TerminalCellMetrics,
        seen: inout SeenPlacementTracker,
        placements: inout [TerminalImagePlacement],
        resources: inout [ImageResourceKey: TerminalImageResource]
    ) {
        for frameLine in lines {
            let refs = frameLine.kittyPlaceholderRefs
            guard !refs.isEmpty else { continue }
            for ref in refs {
                guard let placementsByPID = activeVirtualMap[ref.imageID],
                      let resource = kittyResources[ref.imageID] else {
                    continue
                }
                if ref.placementID != 0 {
                    if let entry = placementsByPID[ref.placementID] {
                        appendVirtualPlacement(
                            entry, resource: resource, metrics: cellMetrics,
                            seen: &seen, placements: &placements, resources: &resources
                        )
                    }
                } else {
                    for entry in placementsByPID.values {
                        appendVirtualPlacement(
                            entry, resource: resource, metrics: cellMetrics,
                            seen: &seen, placements: &placements, resources: &resources
                        )
                    }
                }
            }
        }
    }

    private func appendVirtualPlacement(
        _ entry: GuardedVirtualPlacement,
        resource: TerminalImageResource,
        metrics: TerminalCellMetrics,
        seen: inout SeenPlacementTracker,
        placements: inout [TerminalImagePlacement],
        resources: inout [ImageResourceKey: TerminalImageResource]
    ) {
        guard seen.insert(entry.id) else { return }
        guard let grid = Self.resolveVirtualGrid(entry: entry, resource: resource, metrics: metrics) else {
            return
        }
        placements.append(
            TerminalImagePlacement(
                id: entry.id,
                kind: .kittyVirtual,
                resourceKey: resource.key,
                kittyImageID: entry.imageId,
                kittyPlacementID: entry.placementId,
                absoluteRow: max(0, entry.row),
                col: max(0, entry.col),
                cols: grid.cols,
                rows: grid.rows,
                pixelOffsetX: entry.pixelOffsetX,
                pixelOffsetY: entry.pixelOffsetY,
                pixelWidth: 0,
                pixelHeight: 0,
                zIndex: entry.zIndex,
                preserveAspectRatio: true
            )
        )
        resources[resource.key] = resource
    }
}
