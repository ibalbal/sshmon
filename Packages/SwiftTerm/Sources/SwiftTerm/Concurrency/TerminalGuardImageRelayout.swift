import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

extension TerminalGuardImages {
    /// Resolves Kitty Unicode virtual placement grid dimensions when `c == 0 || r == 0`.
    /// Returns `nil` (omitting the invalid placement) when dimensions cannot be resolved —
    /// NEVER silently clamps missing dimensions to `1x1`.
    static func resolveVirtualGrid(
        entry: GuardedVirtualPlacement,
        resource: TerminalImageResource,
        metrics: TerminalCellMetrics
    ) -> (cols: Int, rows: Int)? {
        if entry.cols > 0 && entry.rows > 0 {
            return (entry.cols, entry.rows)
        }
        guard resource.pixelWidth > 0, resource.pixelHeight > 0 else {
            return nil
        }
        let cellW = Double(metrics.cellWidthPx)
        let cellH = Double(metrics.cellHeightPx)
        let imgW = Double(resource.pixelWidth)
        let imgH = Double(resource.pixelHeight)
        if entry.cols > 0 {
            let widthPx = Double(entry.cols) * cellW
            let heightPx = widthPx * (imgH / imgW)
            return (entry.cols, max(1, Int(ceil((heightPx + Double(entry.pixelOffsetY)) / cellH))))
        }
        if entry.rows > 0 {
            let heightPx = Double(entry.rows) * cellH
            let widthPx = heightPx * (imgW / imgH)
            return (max(1, Int(ceil((widthPx + Double(entry.pixelOffsetX)) / cellW))), entry.rows)
        }
        let cols = max(1, Int(ceil((imgW + Double(entry.pixelOffsetX)) / cellW)))
        let rows = max(1, Int(ceil((imgH + Double(entry.pixelOffsetY)) / cellH)))
        return (cols, rows)
    }

    /// Reads natural pixel dimensions from encoded image headers without decoding pixels.
    /// Fast pure-Swift PNG IHDR path runs first to avoid ImageIO overhead under the guard lock.
    static func imagePixelDimensions(from data: Data) -> (width: Int, height: Int)? {
        if data.count >= 33 {
            let base = data.startIndex
            let isPNG = data[base] == 0x89 && data[base + 1] == 0x50 && data[base + 2] == 0x4E
                && data[base + 3] == 0x47 && data[base + 4] == 0x0D && data[base + 5] == 0x0A
                && data[base + 6] == 0x1A && data[base + 7] == 0x0A
                && data[base + 8] == 0x00 && data[base + 9] == 0x00
                && data[base + 10] == 0x00 && data[base + 11] == 0x0D
                && data[base + 12] == 0x49 && data[base + 13] == 0x48
                && data[base + 14] == 0x44 && data[base + 15] == 0x52
            if isPNG {
                let w = (Int(data[base + 16]) << 24) | (Int(data[base + 17]) << 16)
                    | (Int(data[base + 18]) << 8) | Int(data[base + 19])
                let h = (Int(data[base + 20]) << 24) | (Int(data[base + 21]) << 16)
                    | (Int(data[base + 22]) << 8) | Int(data[base + 23])
                return (w > 0 && h > 0) ? (w, h) : nil
            }
        }
        #if canImport(ImageIO)
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            return (width, height)
        }
        #endif
        return nil
    }

    struct IndexedRelayoutEntry {
        let isAlternate: Bool
        let box: GuardedPlacementBox
        let col: Int
        let topRow: Int
        var existingSlices: Set<Int>
    }

    /// Collects live placements strictly via `Buffer.rowsContainingImages` (never scans full history).
    func collectIndexedRelayoutEntries(terminal: Terminal) -> [IndexedRelayoutEntry] {
        var entries: [IndexedRelayoutEntry] = []
        for (isAlt, buf) in [(false, terminal.normalBuffer), (true, terminal.altBuffer)] where buf.hasAnyImages {
            var byPlacement: [UInt64: IndexedRelayoutEntry] = [:]
            var orderedIDs: [UInt64] = []
            for rowIndex in buf.rowsContainingImages(in: 0..<buf.lines.count) {
                guard let line = buf.lines.existingLine(at: rowIndex),
                      let images = line.images else {
                    continue
                }
                for item in images {
                    guard let guarded = item as? GuardedTerminalImage else { continue }
                    let box = guarded.placement
                    let inferredTop = rowIndex - guarded.sliceRow
                    if var existing = byPlacement[box.id] {
                        existing.existingSlices.insert(guarded.sliceRow)
                        byPlacement[box.id] = existing
                    } else {
                        orderedIDs.append(box.id)
                        byPlacement[box.id] = IndexedRelayoutEntry(
                            isAlternate: isAlt,
                            box: box,
                            col: guarded.col,
                            topRow: inferredTop,
                            existingSlices: [guarded.sliceRow]
                        )
                    }
                }
            }
            for id in orderedIDs {
                if let entry = byPlacement[id] {
                    entries.append(entry)
                }
            }
        }
        return entries
    }

    /// Applies one time-bounded slice of indexed placement relayouts under lock (keeps hold <= 0.25 ms).
    func applyRelayoutSlice(
        entries: [IndexedRelayoutEntry],
        cursor: inout Int,
        terminal: Terminal,
        metrics: TerminalCellMetrics,
        budget: Duration = .microseconds(250),
        retire: (Any) -> Void
    ) -> Bool {
        let deadline = ContinuousClock.now + budget
        var anyChanged = false
        while cursor < entries.count {
            let entry = entries[cursor]
            cursor += 1
            let buffer = entry.isAlternate ? terminal.altBuffer : terminal.normalBuffer
            if applyRelayoutEntry(entry, in: buffer, terminal: terminal, metrics: metrics, retire: retire) {
                anyChanged = true
            }
            if cursor < entries.count && ContinuousClock.now >= deadline {
                break
            }
        }
        return anyChanged
    }

    /// Recomputes placement grid/pixel sizes when `TerminalCellMetrics` changes using indexed rows only.
    func relayoutForCellMetrics(
        terminal: Terminal,
        metrics: TerminalCellMetrics,
        retire: (Any) -> Void
    ) {
        let entries = collectIndexedRelayoutEntries(terminal: terminal)
        var didRelayoutAny = false
        for entry in entries {
            let buffer = entry.isAlternate ? terminal.altBuffer : terminal.normalBuffer
            if applyRelayoutEntry(entry, in: buffer, terminal: terminal, metrics: metrics, retire: retire) {
                didRelayoutAny = true
            }
        }
        if !virtualNormalByImageID.isEmpty || !virtualAltByImageID.isEmpty {
            didRelayoutAny = true
        }
        if didRelayoutAny {
            bumpPlacementRevision()
        }
    }

    private func applyRelayoutEntry(
        _ entry: IndexedRelayoutEntry,
        in buffer: Buffer,
        terminal: Terminal,
        metrics: TerminalCellMetrics,
        retire: (Any) -> Void
    ) -> Bool {
        let box = entry.box
        let layout = Self.computeLayout(
            naturalWidth: box.naturalPixelWidth,
            naturalHeight: box.naturalPixelHeight,
            widthRequest: box.widthRequest,
            heightRequest: box.heightRequest,
            preserveAspectRatio: box.preserveAspectRatio,
            pixelOffsetX: box.pixelOffsetX,
            pixelOffsetY: box.pixelOffsetY,
            isKitty: box.kind == .kittyDirect,
            terminalCols: terminal.cols,
            terminalRows: terminal.rows,
            metrics: metrics
        )
        let oldRows = box.rows
        if layout.cols == box.cols && layout.rows == box.rows
            && layout.pixelWidth == box.pixelWidth && layout.pixelHeight == box.pixelHeight {
            return false
        }
        box.cols = layout.cols
        box.rows = layout.rows
        box.pixelWidth = layout.pixelWidth
        box.pixelHeight = layout.pixelHeight

        if let imageId = box.kittyImageId,
           let placementId = box.kittyPlacementId {
            let key = KittyPlacementKey(imageId: imageId, placementId: placementId)
            if var record = terminal.kittyGraphicsState.placementsByKey[key] {
                record.cols = layout.cols
                record.rows = layout.rows
                terminal.kittyGraphicsState.placementsByKey[key] = record
            }
        }

        if layout.rows > oldRows {
            for slice in oldRows..<layout.rows where !entry.existingSlices.contains(slice) {
                let targetRow = entry.topRow + slice
                guard targetRow >= 0 && targetRow < buffer.lines.count else { continue }
                let stripe = GuardedTerminalImage(
                    placement: box,
                    sliceRow: slice,
                    col: entry.col,
                    kittyRow: max(0, entry.topRow)
                )
                buffer.attachImage(stripe, toLineAt: targetRow)
            }
        } else if layout.rows < oldRows {
            for slice in layout.rows..<oldRows {
                let targetRow = entry.topRow + slice
                guard targetRow >= 0 && targetRow < buffer.lines.count,
                      let line = buffer.lines.existingLine(at: targetRow),
                      let images = line.images else {
                    continue
                }
                var kept: [TerminalImage] = []
                var removed: [TerminalImage] = []
                for img in images {
                    if let g = img as? GuardedTerminalImage, g.placement.id == box.id, g.sliceRow == slice {
                        removed.append(img)
                    } else {
                        kept.append(img)
                    }
                }
                if !removed.isEmpty {
                    retire(removed)
                    if kept.isEmpty {
                        buffer.clearImagesFromLine(at: targetRow)
                    } else {
                        line.images = kept
                    }
                }
            }
        }
        return true
    }
}

/// Lock-held image bridge hooks connecting `Terminal`, `KittyGraphics`, `Buffer`, `SixelDcsHandler`,
/// `TerminalEventCollector`, and `TerminalRenderSource` to `TerminalGuardImages`.
extension TerminalStateGuard {
    /// Installs updated cell pixel metrics ordered with parser queue / resize, re-laying out existing
    /// images by index in bounded lock slices so viewport/copyFrame never waits past budget.
    /// Does not emit `.content` when metrics are unchanged.
    public func setCellMetrics(_ metrics: TerminalCellMetrics) {
        var entries: [TerminalGuardImages.IndexedRelayoutEntry] = []
        var hasVirtual = false
        var shouldExitEarly = false
        var deferredCleanup: [Any] = []
        var shouldNotify = false

        withParserLock { terminal in
            guard owner.cellMetrics != metrics else {
                shouldExitEarly = true
                return
            }
            owner.cellMetrics = metrics
            entries = owner.images.collectIndexedRelayoutEntries(terminal: terminal)
            hasVirtual = !owner.images.virtualNormalByImageID.isEmpty
                || !owner.images.virtualAltByImageID.isEmpty
            if entries.isEmpty {
                if hasVirtual {
                    owner.images.bumpPlacementRevision()
                }
                let publication = finishParserTransactionLocked(terminal)
                shouldNotify = publication.shouldNotify
                deferredCleanup = publication.deferredCleanup
            }
        }
        if shouldExitEarly { return }
        if entries.isEmpty {
            withExtendedLifetime(deferredCleanup) {}
            if shouldNotify { notifyContentInvalidated() }
            return
        }

        var cursor = 0
        var didRelayoutAny = hasVirtual
        while cursor < entries.count {
            var sliceCleanup: [Any] = []
            var sliceNotify = false
            withParserLock { terminal in
                let changed = owner.images.applyRelayoutSlice(
                    entries: entries,
                    cursor: &cursor,
                    terminal: terminal,
                    metrics: metrics,
                    budget: .microseconds(250),
                    retire: { [owner] item in owner.retiredResources.append(item) }
                )
                if changed {
                    didRelayoutAny = true
                }
                if cursor >= entries.count {
                    if didRelayoutAny {
                        owner.images.bumpPlacementRevision()
                    }
                    let publication = finishParserTransactionLocked(terminal)
                    sliceNotify = publication.shouldNotify
                    sliceCleanup = publication.deferredCleanup
                } else {
                    sliceCleanup = owner.drainRetiredResources()
                }
            }
            withExtendedLifetime(sliceCleanup) {}
            if sliceNotify {
                notifyContentInvalidated()
            }
        }
    }

    func retireForOffLockRelease(_ resource: Any) {
        requireLock()
        owner.retiredResources.append(resource)
    }

    func cellSizeInPixelsLocked() -> (width: Int, height: Int) {
        requireLock()
        return (owner.cellMetrics.cellWidthPx, owner.cellMetrics.cellHeightPx)
    }

    func kittyResourcePixelDimensionsLocked(imageId: UInt32) -> (width: Int, height: Int)? {
        requireLock()
        guard let res = owner.images.kittyResource(for: imageId),
              res.pixelWidth > 0, res.pixelHeight > 0 else {
            return nil
        }
        return (res.pixelWidth, res.pixelHeight)
    }

    func handleCreateImageFromBitmapLocked(source: Terminal, bytes: inout [UInt8], width: Int, height: Int) {
        requireLock()
        owner.images.insertBitmapImage(
            terminal: source,
            bytes: &bytes,
            width: width,
            height: height,
            metrics: owner.cellMetrics
        )
    }

    func handleCreateImageLocked(
        source: Terminal,
        data: Data,
        width: ImageSizeRequest,
        height: ImageSizeRequest,
        preserveAspectRatio: Bool
    ) {
        requireLock()
        owner.images.insertEncodedImage(
            terminal: source,
            data: data,
            widthRequest: width,
            heightRequest: height,
            preserveAspectRatio: preserveAspectRatio,
            metrics: owner.cellMetrics
        )
    }

    func imagesInsertBitmapData(
        source: Terminal,
        rgbaData: Data,
        width: Int,
        height: Int
    ) {
        requireLock()
        owner.images.insertBitmapData(
            terminal: source,
            rgbaData: rgbaData,
            width: width,
            height: height,
            metrics: owner.cellMetrics
        )
    }

    func imagesDidStoreKittyImage(
        imageId: UInt32,
        payload: KittyGraphicsPayload,
        replaced: KittyGraphicsImage?,
        predecodedRGBAData: Data? = nil
    ) {
        requireLock()
        owner.images.didStoreKittyImage(
            imageId: imageId,
            payload: payload,
            replaced: replaced,
            predecodedRGBAData: predecodedRGBAData,
            retired: &owner.retiredResources
        )
    }

    func imagesDidRemoveKittyImage(imageId: UInt32, removed: KittyGraphicsImage) {
        requireLock()
        owner.images.didRemoveKittyImage(
            imageId: imageId,
            removed: removed,
            retired: &owner.retiredResources
        )
    }

    func imagesDidClearAllKitty(removedImages: [UInt32: KittyGraphicsImage], hadPlacements: Bool) {
        requireLock()
        owner.images.didClearAllKitty(
            removedImages: removedImages,
            hadPlacements: hadPlacements,
            retired: &owner.retiredResources
        )
    }

    func imagesDidRegisterKittyPlacement(_ record: KittyPlacementRecord) {
        requireLock()
        owner.images.didRegisterKittyPlacement(record)
    }

    func imagesDidUpdateKittyPlacementPosition(key: KittyPlacementKey, row: Int, col: Int, isAlternate: Bool) {
        requireLock()
        owner.images.didUpdateKittyPlacementPosition(key: key, row: row, col: col, isAlternate: isAlternate)
    }

    func imagesDidRemoveKittyPlacementRecords(_ keys: Set<KittyPlacementKey>) {
        requireLock()
        owner.images.didRemoveKittyPlacementRecords(keys)
    }

    func imagesDidMutatePlacements() {
        requireLock()
        owner.images.bumpPlacementRevision()
    }

    func copyVisibleImagesLocked(
        terminal: Terminal,
        lines: [TerminalFrameLine],
        range: Range<Int>
    ) -> TerminalFrameImages {
        requireLock()
        return owner.images.copyVisibleImages(
            terminal: terminal,
            lines: lines,
            range: range,
            cellMetrics: owner.cellMetrics
        )
    }
}
