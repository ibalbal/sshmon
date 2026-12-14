import Foundation

extension TerminalGuardImages {
    struct ComputedImageLayout: Equatable {
        let cols: Int
        let rows: Int
        let pixelWidth: Int
        let pixelHeight: Int
    }

    static func computeLayout(
        naturalWidth: Int,
        naturalHeight: Int,
        widthRequest: ImageSizeRequest,
        heightRequest: ImageSizeRequest,
        preserveAspectRatio: Bool,
        pixelOffsetX: Int,
        pixelOffsetY: Int,
        isKitty: Bool,
        terminalCols: Int,
        terminalRows: Int,
        metrics: TerminalCellMetrics
    ) -> ComputedImageLayout {
        let cellW = Double(metrics.cellWidthPx)
        let cellH = Double(metrics.cellHeightPx)
        let regionW = Double(max(1, terminalCols)) * cellW
        let regionH = Double(max(1, terminalRows)) * cellH
        let natW = Double(max(1, naturalWidth))
        let natH = Double(max(1, naturalHeight))

        func resolvePx(_ req: ImageSizeRequest, region: Double, natural: Double, cell: Double) -> Double {
            switch req {
            case .auto:
                return natural
            case .cells(let n):
                return Double(max(1, n)) * cell
            case .pixels(let n):
                return Double(max(1, n))
            case .percent(let pct):
                return Double(max(1, pct)) * 0.01 * region
            }
        }

        var widthPx = resolvePx(widthRequest, region: regionW, natural: natW, cell: cellW)
        var heightPx = resolvePx(heightRequest, region: regionH, natural: natH, cell: cellH)

        if preserveAspectRatio {
            switch (widthRequest, heightRequest) {
            case (.auto, .auto):
                break
            case (_, .auto):
                heightPx = (widthPx * natH) / natW
            case (.auto, _):
                widthPx = (heightPx * natW) / natH
            case (_, _):
                break
            }
        }

        let offsetX = isKitty ? Double(max(0, pixelOffsetX)) : 0
        let offsetY = isKitty ? Double(max(0, pixelOffsetY)) : 0

        let cols: Int
        let rows: Int
        if isKitty, case .cells(let c) = widthRequest, case .cells(let r) = heightRequest {
            cols = max(1, c)
            rows = max(1, r)
        } else {
            cols = max(1, Int(ceil((widthPx + offsetX) / cellW)))
            rows = max(1, Int(ceil((heightPx + offsetY) / cellH)))
        }

        return ComputedImageLayout(
            cols: cols,
            rows: rows,
            pixelWidth: max(1, Int(widthPx.rounded())),
            pixelHeight: max(1, Int(heightPx.rounded()))
        )
    }

    /// Zero-copy RGBA bitmap attachment path for guarded Kitty placements (`predecodedRGBAData`
    /// already stored in `TerminalGuardImages` or handed directly without `[UInt8]` copies).
    func insertBitmapData(
        terminal: Terminal,
        rgbaData: Data,
        width: Int,
        height: Int,
        metrics: TerminalCellMetrics
    ) {
        let requiredBytes = width.multipliedReportingOverflow(by: height).partialValue
            .multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !requiredBytes.overflow, requiredBytes.partialValue > 0 else {
            return
        }

        guard let context = terminal.kittyPlacementContext else {
            return
        }
        let backingKittyID: UInt32?
        let inlineResource: TerminalImageResource?
        if let imageId = context.imageId,
           kittyResource(for: imageId) != nil {
            backingKittyID = imageId
            inlineResource = nil
        } else {
            guard rgbaData.count >= requiredBytes.partialValue else {
                return
            }
            backingKittyID = nil
            let key = ImageResourceKey(
                sourceGeneration: sourceGeneration,
                resourceID: allocateResourceID(),
                revision: 1
            )
            let data = rgbaData.count == requiredBytes.partialValue
                ? rgbaData
                : rgbaData.prefix(requiredBytes.partialValue)
            inlineResource = TerminalImageResource(
                key: key,
                payload: .rgba(
                    bytes: data,
                    width: width,
                    height: height,
                    isPremultiplied: context.isPremultipliedBitmap
                ),
                pixelWidth: width,
                pixelHeight: height
            )
            bumpImageRevision()
        }
        let effectiveNaturalW = context.croppedNaturalWidth > 0 ? context.croppedNaturalWidth : width
        let effectiveNaturalH = context.croppedNaturalHeight > 0 ? context.croppedNaturalHeight : height
        attachPlacement(
            terminal: terminal,
            backingKittyImageID: backingKittyID,
            inlineResource: inlineResource,
            naturalWidth: effectiveNaturalW,
            naturalHeight: effectiveNaturalH,
            widthRequest: context.widthRequest,
            heightRequest: context.heightRequest,
            preserveAspectRatio: context.preserveAspectRatio,
            context: context,
            metrics: metrics
        )
    }

    func insertBitmapImage(
        terminal: Terminal,
        bytes: inout [UInt8],
        width: Int,
        height: Int,
        metrics: TerminalCellMetrics
    ) {
        let requiredBytes = width.multipliedReportingOverflow(by: height).partialValue
            .multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !requiredBytes.overflow,
              requiredBytes.partialValue > 0, bytes.count >= requiredBytes.partialValue else {
            return
        }

        let context = terminal.kittyPlacementContext
        if let context {
            let backingKittyID: UInt32?
            let inlineResource: TerminalImageResource?
            if let imageId = context.imageId,
               kittyResource(for: imageId) != nil {
                backingKittyID = imageId
                inlineResource = nil
            } else {
                backingKittyID = nil
                let key = ImageResourceKey(
                    sourceGeneration: sourceGeneration,
                    resourceID: allocateResourceID(),
                    revision: 1
                )
                let data = Data(bytes.prefix(requiredBytes.partialValue))
                inlineResource = TerminalImageResource(
                    key: key,
                    payload: .rgba(
                        bytes: data,
                        width: width,
                        height: height,
                        isPremultiplied: context.isPremultipliedBitmap
                    ),
                    pixelWidth: width,
                    pixelHeight: height
                )
                bumpImageRevision()
            }
            let effectiveNaturalW = context.croppedNaturalWidth > 0 ? context.croppedNaturalWidth : width
            let effectiveNaturalH = context.croppedNaturalHeight > 0 ? context.croppedNaturalHeight : height
            attachPlacement(
                terminal: terminal,
                backingKittyImageID: backingKittyID,
                inlineResource: inlineResource,
                naturalWidth: effectiveNaturalW,
                naturalHeight: effectiveNaturalH,
                widthRequest: context.widthRequest,
                heightRequest: context.heightRequest,
                preserveAspectRatio: context.preserveAspectRatio,
                context: context,
                metrics: metrics
            )
            return
        }

        // Sixel bitmap (straight RGBA, clamp oversized width to 100% of terminal width like AppleTerminalView).
        let regionWidthPx = Double(max(1, terminal.cols)) * Double(metrics.cellWidthPx)
        let widthRequest: ImageSizeRequest = Double(width) > regionWidthPx ? .percent(100) : .auto
        let key = ImageResourceKey(
            sourceGeneration: sourceGeneration,
            resourceID: allocateResourceID(),
            revision: 1
        )
        let data = Data(bytes.prefix(requiredBytes.partialValue))
        let resource = TerminalImageResource(
            key: key,
            payload: .rgba(bytes: data, width: width, height: height, isPremultiplied: false),
            pixelWidth: width,
            pixelHeight: height
        )
        bumpImageRevision()
        attachPlacement(
            terminal: terminal,
            backingKittyImageID: nil,
            inlineResource: resource,
            naturalWidth: width,
            naturalHeight: height,
            widthRequest: widthRequest,
            heightRequest: .auto,
            preserveAspectRatio: true,
            context: nil,
            metrics: metrics
        )
    }

    func insertEncodedImage(
        terminal: Terminal,
        data: Data,
        widthRequest: ImageSizeRequest,
        heightRequest: ImageSizeRequest,
        preserveAspectRatio: Bool,
        metrics: TerminalCellMetrics
    ) {
        guard !data.isEmpty else { return }
        let context = terminal.kittyPlacementContext

        if let context {
            let backingKittyID: UInt32?
            let inlineResource: TerminalImageResource?
            let natDims: (width: Int, height: Int)
            if let imageId = context.imageId,
               let existing = kittyResource(for: imageId) {
                guard existing.pixelWidth > 0, existing.pixelHeight > 0 else { return }
                backingKittyID = imageId
                inlineResource = nil
                natDims = (
                    context.croppedNaturalWidth > 0 ? context.croppedNaturalWidth : existing.pixelWidth,
                    context.croppedNaturalHeight > 0 ? context.croppedNaturalHeight : existing.pixelHeight
                )
            } else {
                guard let dims = Self.imagePixelDimensions(from: data) else { return }
                backingKittyID = nil
                let key = ImageResourceKey(
                    sourceGeneration: sourceGeneration,
                    resourceID: allocateResourceID(),
                    revision: 1
                )
                inlineResource = TerminalImageResource(
                    key: key,
                    payload: .png(data),
                    pixelWidth: dims.width,
                    pixelHeight: dims.height
                )
                bumpImageRevision()
                natDims = (
                    context.croppedNaturalWidth > 0 ? context.croppedNaturalWidth : dims.width,
                    context.croppedNaturalHeight > 0 ? context.croppedNaturalHeight : dims.height
                )
            }
            attachPlacement(
                terminal: terminal,
                backingKittyImageID: backingKittyID,
                inlineResource: inlineResource,
                naturalWidth: natDims.width,
                naturalHeight: natDims.height,
                widthRequest: widthRequest,
                heightRequest: heightRequest,
                preserveAspectRatio: preserveAspectRatio,
                context: context,
                metrics: metrics
            )
            return
        }

        // iTerm2 inline image: read header pixel dimensions off-decode and keep encoded bytes.
        guard let dims = Self.imagePixelDimensions(from: data) else { return }
        let key = ImageResourceKey(
            sourceGeneration: sourceGeneration,
            resourceID: allocateResourceID(),
            revision: 1
        )
        let resource = TerminalImageResource(
            key: key,
            payload: .encoded(data: data, pixelWidth: dims.width, pixelHeight: dims.height),
            pixelWidth: dims.width,
            pixelHeight: dims.height
        )
        bumpImageRevision()
        attachPlacement(
            terminal: terminal,
            backingKittyImageID: nil,
            inlineResource: resource,
            naturalWidth: dims.width,
            naturalHeight: dims.height,
            widthRequest: widthRequest,
            heightRequest: heightRequest,
            preserveAspectRatio: preserveAspectRatio,
            context: nil,
            metrics: metrics
        )
    }

    private func attachPlacement(
        terminal: Terminal,
        backingKittyImageID: UInt32?,
        inlineResource: TerminalImageResource?,
        naturalWidth: Int,
        naturalHeight: Int,
        widthRequest: ImageSizeRequest,
        heightRequest: ImageSizeRequest,
        preserveAspectRatio: Bool,
        context: KittyPlacementContext?,
        metrics: TerminalCellMetrics
    ) {
        let buffer = terminal.buffer
        if context == nil && buffer.hasPendingWrap && terminal.wraparound {
            buffer.x = 0
            terminal.cmdLineFeed()
        }

        let isKitty = context != nil
        let pixelOffsetX = context?.pixelOffsetX ?? 0
        let pixelOffsetY = context?.pixelOffsetY ?? 0
        let layout = Self.computeLayout(
            naturalWidth: naturalWidth,
            naturalHeight: naturalHeight,
            widthRequest: widthRequest,
            heightRequest: heightRequest,
            preserveAspectRatio: preserveAspectRatio,
            pixelOffsetX: pixelOffsetX,
            pixelOffsetY: pixelOffsetY,
            isKitty: isKitty,
            terminalCols: terminal.cols,
            terminalRows: terminal.rows,
            metrics: metrics
        )

        let placementCol = terminal.cols > 0 ? max(0, min(buffer.x, terminal.cols - 1)) : 0
        let initialPlacementRow = buffer.y + buffer.yBase
        let initialLinesTop = buffer.linesTop

        let box = GuardedPlacementBox(
            id: allocatePlacementID(),
            kind: isKitty ? .kittyDirect : .inline,
            backingKittyImageID: backingKittyImageID,
            inlineResourceBox: inlineResource.map(GuardedInlineResourceBox.init),
            widthRequest: widthRequest,
            heightRequest: heightRequest,
            preserveAspectRatio: preserveAspectRatio,
            naturalPixelWidth: naturalWidth,
            naturalPixelHeight: naturalHeight,
            cols: layout.cols,
            rows: layout.rows,
            pixelWidth: layout.pixelWidth,
            pixelHeight: layout.pixelHeight,
            pixelOffsetX: pixelOffsetX,
            pixelOffsetY: pixelOffsetY,
            zIndex: context?.zIndex ?? 0,
            kittyImageId: context?.imageId,
            kittyImageNumber: context?.imageNumber,
            kittyPlacementId: context?.placementId,
            uvOriginX: context?.uvOriginX ?? 0,
            uvOriginY: context?.uvOriginY ?? 0,
            uvWidth: context?.uvWidth ?? 1,
            uvHeight: context?.uvHeight ?? 1
        )

        var stripes: [GuardedTerminalImage] = []
        stripes.reserveCapacity(layout.rows)
        var didScroll = false

        for sliceRow in 0..<layout.rows {
            let stripe = GuardedTerminalImage(
                placement: box,
                sliceRow: sliceRow,
                col: placementCol,
                kittyRow: initialPlacementRow
            )
            stripes.append(stripe)
            buffer.attachImage(stripe, toLineAt: buffer.y + buffer.yBase)
            terminal.updateRange(buffer.y)

            // Preserve buffer.x across cmdLineFeed (LNM may alter x), matching AppleTerminalView.
            let savedX = buffer.x
            let previousYBase = buffer.yBase
            let previousLinesTop = buffer.linesTop
            terminal.cmdLineFeed()
            if buffer.yBase != previousYBase || buffer.linesTop != previousLinesTop {
                didScroll = true
            }
            buffer.x = savedX
        }

        let deltaLinesTop = max(0, buffer.linesTop - initialLinesTop)
        let actualTopRow = max(0, initialPlacementRow - deltaLinesTop)
        if deltaLinesTop > 0 {
            for stripe in stripes {
                stripe.kittyRow = actualTopRow
            }
        }

        if let context,
           let imageId = context.imageId,
           let placementId = context.placementId {
            terminal.registerKittyPlacement(
                imageId: imageId,
                placementId: placementId,
                parentImageId: context.parentImageId,
                parentPlacementId: context.parentPlacementId,
                parentOffsetH: context.parentOffsetH,
                parentOffsetV: context.parentOffsetV,
                pixelOffsetX: context.pixelOffsetX,
                pixelOffsetY: context.pixelOffsetY,
                col: placementCol,
                row: actualTopRow,
                cols: layout.cols,
                rows: layout.rows,
                zIndex: context.zIndex,
                isVirtual: false
            )
        }

        if didScroll {
            terminal.updateFullScreen()
        }

        if let context,
           context.cursorPolicy == 0,
           !context.isRelative {
            buffer.x = placementCol + layout.cols
            buffer.y = actualTopRow + layout.rows - buffer.yBase
            terminal.restrictCursor()
        }
    }
}
