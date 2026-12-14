import Foundation

/// Shared immutable resource handle attached to inline/Sixel/iTerm/cropped-Kitty placements
/// so multi-row attachments never duplicate pixel bitmaps.
final class GuardedInlineResourceBox: Sendable {
    let resource: TerminalImageResource

    init(resource: TerminalImageResource) {
        self.resource = resource
    }
}

/// Guard-owned placement metadata shared across all row stripes of a single direct/inline placement.
/// Mutated strictly under `TerminalStateGuard.lock` and never exposed outside the guard.
final class GuardedPlacementBox {
    let id: UInt64
    let kind: TerminalImagePlacementKind
    let backingKittyImageID: UInt32?
    let inlineResourceBox: GuardedInlineResourceBox?
    let widthRequest: ImageSizeRequest
    let heightRequest: ImageSizeRequest
    let preserveAspectRatio: Bool
    let naturalPixelWidth: Int
    let naturalPixelHeight: Int
    var cols: Int
    var rows: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var pixelOffsetX: Int
    var pixelOffsetY: Int
    var zIndex: Int
    var kittyImageId: UInt32?
    var kittyImageNumber: UInt32?
    var kittyPlacementId: UInt32?
    var uvOriginX: Float
    var uvOriginY: Float
    var uvWidth: Float
    var uvHeight: Float

    init(
        id: UInt64,
        kind: TerminalImagePlacementKind,
        backingKittyImageID: UInt32?,
        inlineResourceBox: GuardedInlineResourceBox?,
        widthRequest: ImageSizeRequest,
        heightRequest: ImageSizeRequest,
        preserveAspectRatio: Bool,
        naturalPixelWidth: Int,
        naturalPixelHeight: Int,
        cols: Int,
        rows: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        pixelOffsetX: Int,
        pixelOffsetY: Int,
        zIndex: Int,
        kittyImageId: UInt32?,
        kittyImageNumber: UInt32?,
        kittyPlacementId: UInt32?,
        uvOriginX: Float = 0,
        uvOriginY: Float = 0,
        uvWidth: Float = 1,
        uvHeight: Float = 1
    ) {
        self.id = id
        self.kind = kind
        self.backingKittyImageID = backingKittyImageID
        self.inlineResourceBox = inlineResourceBox
        self.widthRequest = widthRequest
        self.heightRequest = heightRequest
        self.preserveAspectRatio = preserveAspectRatio
        self.naturalPixelWidth = naturalPixelWidth
        self.naturalPixelHeight = naturalPixelHeight
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.pixelWidth = max(1, pixelWidth)
        self.pixelHeight = max(1, pixelHeight)
        self.pixelOffsetX = pixelOffsetX
        self.pixelOffsetY = pixelOffsetY
        self.zIndex = zIndex
        self.kittyImageId = kittyImageId
        self.kittyImageNumber = kittyImageNumber
        self.kittyPlacementId = kittyPlacementId
        self.uvOriginX = uvOriginX
        self.uvOriginY = uvOriginY
        self.uvWidth = uvWidth
        self.uvHeight = uvHeight
    }
}

/// Lightweight per-row buffer attachment conforming to `KittyPlacementImage` without duplicating pixels.
final class GuardedTerminalImage: KittyPlacementImage {
    let placement: GuardedPlacementBox
    let sliceRow: Int
    var col: Int
    var kittyRow: Int

    init(placement: GuardedPlacementBox, sliceRow: Int, col: Int, kittyRow: Int) {
        self.placement = placement
        self.sliceRow = sliceRow
        self.col = col
        self.kittyRow = kittyRow
    }

    var pixelWidth: Int { placement.pixelWidth }
    var pixelHeight: Int { placement.pixelHeight }

    var kittyIsKitty: Bool {
        get { placement.kind == .kittyDirect }
        set {}
    }

    var kittyImageId: UInt32? {
        get { placement.kittyImageId }
        set { placement.kittyImageId = newValue }
    }

    var kittyImageNumber: UInt32? {
        get { placement.kittyImageNumber }
        set { placement.kittyImageNumber = newValue }
    }

    var kittyPlacementId: UInt32? {
        get { placement.kittyPlacementId }
        set { placement.kittyPlacementId = newValue }
    }

    var kittyZIndex: Int {
        get { placement.zIndex }
        set { placement.zIndex = newValue }
    }

    var kittyCol: Int {
        get { col }
        set { col = newValue }
    }

    var kittyCols: Int {
        get { placement.cols }
        set { placement.cols = max(1, newValue) }
    }

    var kittyRows: Int {
        get { placement.rows }
        set { placement.rows = max(1, newValue) }
    }

    var kittyPixelOffsetX: Int {
        get { placement.pixelOffsetX }
        set { placement.pixelOffsetX = newValue }
    }

    var kittyPixelOffsetY: Int {
        get { placement.pixelOffsetY }
        set { placement.pixelOffsetY = newValue }
    }
}

struct GuardedVirtualPlacement {
    let id: UInt64
    let imageId: UInt32
    let placementId: UInt32
    var col: Int
    var row: Int
    /// Requested Kitty `c` (`0` means implicit grid resolution from image & cell metrics).
    var cols: Int
    /// Requested Kitty `r` (`0` means implicit grid resolution from image & cell metrics).
    var rows: Int
    var pixelOffsetX: Int
    var pixelOffsetY: Int
    var zIndex: Int
    let isAlternateBuffer: Bool
}

struct TerminalGuardImagesHeader: Equatable, Sendable {
    let sourceGeneration: UInt64
    let imageRevision: UInt64
    let placementRevision: UInt64
}
