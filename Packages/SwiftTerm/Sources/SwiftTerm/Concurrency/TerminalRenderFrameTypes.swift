import Foundation

/// Immutable 16-bit sRGB color snapshot matching SwiftTerm's internal `Color` precision.
/// Never shares mutable `Color` class instances across threads.
public struct TerminalFrameColor: Equatable, Hashable, Sendable {
    /// Red component in `0...65535`.
    public var red: UInt16
    /// Green component in `0...65535`.
    public var green: UInt16
    /// Blue component in `0...65535`.
    public var blue: UInt16

    public init(red: UInt16, green: UInt16, blue: UInt16) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(red8: UInt8, green8: UInt8, blue8: UInt8) {
        self.red = UInt16(red8) * 257
        self.green = UInt16(green8) * 257
        self.blue = UInt16(blue8) * 257
    }

    public init(_ color: Color) {
        self.red = color.red
        self.green = color.green
        self.blue = color.blue
    }

    /// Normalized sRGB component in `[0, 1]`.
    public var redUnit: Float { Float(red) / 65535.0 }
    /// Normalized sRGB component in `[0, 1]`.
    public var greenUnit: Float { Float(green) / 65535.0 }
    /// Normalized sRGB component in `[0, 1]`.
    public var blueUnit: Float { Float(blue) / 65535.0 }

    public static let defaultForeground = TerminalFrameColor(red: 35389, green: 35389, blue: 35389)
    public static let defaultBackground = TerminalFrameColor(red: 0, green: 0, blue: 0)
    public static let black = TerminalFrameColor(red8: 0, green8: 0, blue8: 0)
    public static let white = TerminalFrameColor(red8: 255, green8: 255, blue8: 255)
}

/// Immutable terminal palette snapshot published by the parser on color mutations.
///
/// `copyFrame(into:)` compares `revision` instead of deep-comparing 256 entries.
/// Covers `installPalette`, OSC 4/10/11/12/104/110/111/112, soft/hard reset, and checkpoint restore.
public struct TerminalFramePalette: Equatable, Hashable, Sendable {
    public var revision: UInt64
    /// Exactly 256 ANSI/indexed colors in sRGB 16-bit precision.
    public var ansi: [TerminalFrameColor]
    public var foreground: TerminalFrameColor
    public var background: TerminalFrameColor
    public var cursor: TerminalFrameColor?
    /// Explicit source state for `foreground` (`.default` vs explicit OSC 10 override).
    public var foregroundSource: TerminalColorSource
    /// Explicit source state for `background` (`.default` vs explicit OSC 11 override).
    public var backgroundSource: TerminalColorSource
    /// Explicit source state for `cursor` (`.default` vs explicit OSC 12 override).
    public var cursorSource: TerminalColorSource
    /// Bitset of ANSI indices (`0...255`) explicitly overridden by OSC 4.
    public var explicitAnsiMask: TerminalAnsiOverrideMask

    public init(
        revision: UInt64,
        ansi: [TerminalFrameColor],
        foreground: TerminalFrameColor,
        background: TerminalFrameColor,
        cursor: TerminalFrameColor? = nil,
        foregroundSource: TerminalColorSource = .default,
        backgroundSource: TerminalColorSource = .default,
        cursorSource: TerminalColorSource? = nil,
        explicitAnsiMask: TerminalAnsiOverrideMask = .empty
    ) {
        self.revision = revision
        self.ansi = ansi
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
        self.foregroundSource = foregroundSource
        self.backgroundSource = backgroundSource
        self.cursorSource = cursorSource ?? (cursor != nil ? .explicit : .default)
        self.explicitAnsiMask = explicitAnsiMask
    }

    public func isAnsiColorExplicit(at index: UInt8) -> Bool {
        explicitAnsiMask.contains(index)
    }

    public func ansiColor(at index: UInt8) -> TerminalFrameColor {
        let idx = Int(index)
        guard idx < ansi.count else { return foreground }
        return ansi[idx]
    }

    public static let `default`: TerminalFramePalette = {
        let colors = Color.setupDefaultAnsiColors(initialColors: Color.defaultInstalledColors).map(TerminalFrameColor.init)
        return TerminalFramePalette(
            revision: 0,
            ansi: colors,
            foreground: .defaultForeground,
            background: .defaultBackground,
            cursor: nil
        )
    }()
}

/// Deterministic cell geometry metrics in display-independent points paired with backing scale.
///
/// Installed onto `TerminalStateGuard` in order with resize through the serial parser queue.
/// Before installation, `TerminalCellMetrics.default` provides deterministic placeholder metrics
/// for image sizing and layout until real font metrics arrive.
public struct TerminalCellMetrics: Equatable, Hashable, Sendable {
    /// Logical cell width in points (`> 0`).
    public var widthPoints: Double
    /// Logical cell height in points (`> 0`).
    public var heightPoints: Double
    /// Backing display pixel scale factor (`> 0`, e.g. `1.0`, `2.0`, `3.0`).
    public var scale: Double
    /// Distance in points from the bottom of a cell to the text baseline (`ceil(descent + leading)`).
    public var baselinePoints: Double
    /// Underline thickness in points (`> 0`).
    public var underlineThicknessPoints: Double
    /// Underline offset from baseline in points.
    public var underlineOffsetPoints: Double

    public init(
        widthPoints: Double,
        heightPoints: Double,
        scale: Double,
        baselinePoints: Double,
        underlineThicknessPoints: Double = 1.0,
        underlineOffsetPoints: Double = 2.0
    ) {
        self.widthPoints = max(1.0, widthPoints)
        self.heightPoints = max(1.0, heightPoints)
        self.scale = max(1.0, scale)
        self.baselinePoints = max(0.0, baselinePoints)
        self.underlineThicknessPoints = max(0.5, underlineThicknessPoints)
        self.underlineOffsetPoints = underlineOffsetPoints
    }

    /// Physical cell width in pixels (`widthPoints * scale`).
    public var widthPixels: Double { widthPoints * scale }
    /// Physical cell height in pixels (`heightPoints * scale`).
    public var heightPixels: Double { heightPoints * scale }
    /// Integer-snapped cell width in pixels (`>= 1`).
    public var cellWidthPx: Int { max(1, Int(widthPixels.rounded())) }
    /// Integer-snapped cell height in pixels (`>= 1`).
    public var cellHeightPx: Int { max(1, Int(ceil(heightPixels - 1e-4))) }

    /// Deterministic fallback metrics before platform font metrics are installed.
    public static let `default` = TerminalCellMetrics(
        widthPoints: 8.0,
        heightPoints: 16.0,
        scale: 2.0,
        baselinePoints: 4.0,
        underlineThicknessPoints: 1.0,
        underlineOffsetPoints: 2.0
    )
}

/// Independent input anchor separating logical cursor buffer coordinates from cursor visibility.
///
/// Guarantees IME preedit placement remains accurate even in programs that hide the terminal cursor
/// (e.g. `CSI ?25l`) or while the cursor sits at pending-wrap (`buffer.x == cols`).
public struct TerminalInputAnchor: Equatable, Hashable, Sendable {
    /// Zero-based clamped column (`0..<max(1, cols)`).
    public var col: Int
    /// Zero-based absolute row in the active buffer (`buffer.yBase + buffer.y`).
    public var bufferRow: Int
    /// Viewport-relative row (`bufferRow - yDisp`). May be outside `0..<rows` when scrolled away.
    public var viewportRow: Int
    /// True when the terminal is in pending-wrap state (`buffer.x >= cols`).
    public var isPendingWrap: Bool
    /// True when the normal cursor is both unhidden (`!cursorHidden`) and inside `0..<rows`.
    public var isCursorVisible: Bool

    public init(
        col: Int,
        bufferRow: Int,
        viewportRow: Int,
        isPendingWrap: Bool,
        isCursorVisible: Bool
    ) {
        self.col = col
        self.bufferRow = bufferRow
        self.viewportRow = viewportRow
        self.isPendingWrap = isPendingWrap
        self.isCursorVisible = isCursorVisible
    }

    public static let zero = TerminalInputAnchor(
        col: 0,
        bufferRow: 0,
        viewportRow: 0,
        isPendingWrap: false,
        isCursorVisible: false
    )
}

/// Monotonic parser/guard update metadata enabling non-DEC destructive erase coalescing,
/// DEC + resize crossover protection, and history-anchored selection validation without
/// exposing live `Terminal` flags to any renderer consumer.
public struct TerminalFrameUpdateHint: Equatable, Sendable {
    /// Monotonic counter incremented on every published content/viewport frame change.
    public var contentRevision: UInt64
    /// Monotonic generation incremented when buffer identity resets (ED 3, reset, screen switch, restore).
    public var bufferGeneration: UInt64
    /// Number of scrollback lines trimmed (`buffer.linesTop`) at the moment this frame was copied.
    public var historyTrimmedLines: Int
    /// Monotonic counter incremented when a parser write transaction commits a destructive erase.
    public var eraseRevision: UInt64
    /// Monotonic counter matching `terminal.synchronizedOutputRevision` (DEC 2026 completion/expiry).
    public var synchronizedRevision: UInt64
    /// Monotonic counter incremented when `Terminal.resize` prematurely ends an active DEC 2026 window.
    /// Allows `TerminalRenderSurface` to hold the last complete frame clipped to the new size under
    /// bounded coalescing rather than flashing a half-redrawn intermediate screen.
    public var resizeInterruptedSyncRevision: UInt64
    /// Monotonic counter incremented when width resize reflows lines (`cols` changed).
    public var reflowGeneration: UInt64
    /// Monotonic timestamp of the most recent parser mutation committed into the guard.
    public var lastMutationTime: ContinuousClock.Instant?
    /// Approximate count of lines modified in the latest parser transaction (for low-volume echo detection).
    public var changedRowCount: Int
    /// True when the latest parser transaction moved the cursor or modified the active cursor row
    /// (distinguishes interactive echoes from off-cursor single-row background status/progress bars).
    public var touchesCursorRow: Bool

    public init(
        contentRevision: UInt64 = 0,
        bufferGeneration: UInt64 = 0,
        historyTrimmedLines: Int = 0,
        eraseRevision: UInt64 = 0,
        synchronizedRevision: UInt64 = 0,
        resizeInterruptedSyncRevision: UInt64 = 0,
        reflowGeneration: UInt64 = 0,
        lastMutationTime: ContinuousClock.Instant? = nil,
        changedRowCount: Int = 0,
        touchesCursorRow: Bool = true
    ) {
        self.contentRevision = contentRevision
        self.bufferGeneration = bufferGeneration
        self.historyTrimmedLines = historyTrimmedLines
        self.eraseRevision = eraseRevision
        self.synchronizedRevision = synchronizedRevision
        self.resizeInterruptedSyncRevision = resizeInterruptedSyncRevision
        self.reflowGeneration = reflowGeneration
        self.lastMutationTime = lastMutationTime
        self.changedRowCount = changedRowCount
        self.touchesCursorRow = touchesCursorRow
    }

    public static let initial = TerminalFrameUpdateHint()
}

/// Stable cache key for an immutable terminal image resource (Kitty, Sixel, or iTerm2 inline).
///
/// `sourceGeneration` advances on restore/reset/rebind so replaced or restored sessions can never
/// resurrect stale GPU textures. `revision` advances on same-ID payload replacement and NEVER on LRU access.
public struct ImageResourceKey: Hashable, Sendable {
    public var sourceGeneration: UInt64
    public var resourceID: UInt64
    public var revision: UInt64

    public init(sourceGeneration: UInt64, resourceID: UInt64, revision: UInt64) {
        self.sourceGeneration = sourceGeneration
        self.resourceID = resourceID
        self.revision = revision
    }
}

/// Immutable image payload transferred off-lock from parser resource storage to GPU texture upload.
///
/// Alpha convention (matches `Shaders.metal` `styleParams.y`):
/// - Sixel and Kitty raw `f=32` / `f=24` payloads are straight alpha (`isPremultiplied == false`).
/// - CoreGraphics-decoded RGBA bitmaps are premultiplied alpha (`isPremultiplied == true`).
public enum TerminalImagePayload: Equatable, Sendable {
    /// Encoded PNG bytes (decoded off-lock in the Metal resource layer).
    case png(Data)
    /// 8-bit RGBA pixels (`width * height * 4` bytes) with explicit alpha premultiplication flag.
    case rgba(bytes: Data, width: Int, height: Int, isPremultiplied: Bool = false)
    /// Generic encoded image data (iTerm2 inline images: PNG/JPEG/GIF/TIFF), decoded off-lock.
    case encoded(data: Data, pixelWidth: Int, pixelHeight: Int)

    public var byteCount: Int {
        switch self {
        case .png(let data):
            return data.count
        case .rgba(let bytes, _, _, _):
            return bytes.count
        case .encoded(let data, _, _):
            return data.count
        }
    }

    public var declaredPixelSize: (width: Int, height: Int)? {
        switch self {
        case .png:
            return nil
        case .rgba(_, let width, let height, _):
            return (width, height)
        case .encoded(_, let width, let height):
            return (width > 0 && height > 0) ? (width, height) : nil
        }
    }
}

/// Immutable image resource descriptor referenced by visible placements in a `TerminalRenderFrame`.
public struct TerminalImageResource: Equatable, Sendable {
    public var key: ImageResourceKey
    public var payload: TerminalImagePayload
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var byteSize: Int

    public init(
        key: ImageResourceKey,
        payload: TerminalImagePayload,
        pixelWidth: Int,
        pixelHeight: Int,
        byteSize: Int? = nil
    ) {
        self.key = key
        self.payload = payload
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteSize = byteSize ?? payload.byteCount
    }
}

public enum TerminalImagePlacementKind: UInt8, Equatable, Hashable, Sendable {
    /// Sixel or iTerm2 inline image attached to buffer rows.
    case inline = 0
    /// Kitty regular graphics placement anchored in the buffer.
    case kittyDirect = 1
    /// Kitty Unicode placeholder (`U=1`) virtual placement resolved against placeholder cells.
    case kittyVirtual = 2
}

/// Immutable placement record for visible rows (+ overscan) and active Kitty virtual placements.
public struct TerminalImagePlacement: Equatable, Hashable, Sendable {
    public var id: UInt64
    public var kind: TerminalImagePlacementKind
    public var resourceKey: ImageResourceKey
    /// Kitty protocol image ID (`i=...`) when applicable; used to resolve Unicode placeholder cells.
    public var kittyImageID: UInt32?
    /// Kitty protocol placement ID (`p=...`) when applicable.
    public var kittyPlacementID: UInt32?
    /// Zero-based absolute buffer row where this placement starts (top row).
    public var absoluteRow: Int
    /// Zero-based starting column.
    public var col: Int
    /// Column span occupied by the placement (`>= 1`).
    public var cols: Int
    /// Row span occupied by the placement (`>= 1`).
    public var rows: Int
    /// Sub-cell horizontal pixel offset (`X`).
    public var pixelOffsetX: Int
    /// Sub-cell vertical pixel offset (`Y`).
    public var pixelOffsetY: Int
    /// Explicit pixel width (`0` means derive from `cols * cellWidth`).
    public var pixelWidth: Int
    /// Explicit pixel height (`0` means derive from `rows * cellHeight`).
    public var pixelHeight: Int
    /// Stacking order: `< 0` draws behind text, `>= 0` draws above text.
    public var zIndex: Int
    public var preserveAspectRatio: Bool
    /// Normalized source texture crop origin and extent in `[0, 1]` (avoids copying per-row bitmaps).
    public var uvOriginX: Float
    public var uvOriginY: Float
    public var uvWidth: Float
    public var uvHeight: Float

    public init(
        id: UInt64,
        kind: TerminalImagePlacementKind,
        resourceKey: ImageResourceKey,
        kittyImageID: UInt32? = nil,
        kittyPlacementID: UInt32? = nil,
        absoluteRow: Int,
        col: Int,
        cols: Int,
        rows: Int,
        pixelOffsetX: Int = 0,
        pixelOffsetY: Int = 0,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        zIndex: Int = 0,
        preserveAspectRatio: Bool = true,
        uvOriginX: Float = 0,
        uvOriginY: Float = 0,
        uvWidth: Float = 1,
        uvHeight: Float = 1
    ) {
        self.id = id
        self.kind = kind
        self.resourceKey = resourceKey
        self.kittyImageID = kittyImageID
        self.kittyPlacementID = kittyPlacementID
        self.absoluteRow = absoluteRow
        self.col = col
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.pixelOffsetX = pixelOffsetX
        self.pixelOffsetY = pixelOffsetY
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
        self.zIndex = zIndex
        self.preserveAspectRatio = preserveAspectRatio
        self.uvOriginX = uvOriginX
        self.uvOriginY = uvOriginY
        self.uvWidth = uvWidth
        self.uvHeight = uvHeight
    }
}

/// Frame-scoped image handoff containing ONLY visible (+ overscan) placements and their referenced resources.
/// Never copies the full Kitty image cache and never performs decoding/upload under the viewport lock.
public struct TerminalFrameImages: Equatable, Sendable {
    public var sourceGeneration: UInt64
    /// Advances on resource add/replace/delete/clear; NEVER advances on LRU access tick.
    public var imageRevision: UInt64
    /// Advances on placement add/update/move/delete or line image attach/clear.
    public var placementRevision: UInt64
    public var visiblePlacements: [TerminalImagePlacement]
    public var resources: [ImageResourceKey: TerminalImageResource]

    public init(
        sourceGeneration: UInt64 = 0,
        imageRevision: UInt64 = 0,
        placementRevision: UInt64 = 0,
        visiblePlacements: [TerminalImagePlacement] = [],
        resources: [ImageResourceKey: TerminalImageResource] = [:]
    ) {
        self.sourceGeneration = sourceGeneration
        self.imageRevision = imageRevision
        self.placementRevision = placementRevision
        self.visiblePlacements = visiblePlacements
        self.resources = resources
    }

    public static let empty = TerminalFrameImages()
}
