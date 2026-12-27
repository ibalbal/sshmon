import Foundation
import SwiftTerm

/// Theme default colors owned by the terminal engine (§13.4).
/// Updating the theme replaces engine default colors only while preserving explicit
/// OSC 4 / 10 / 11 / 12 overrides until the terminal protocol resets them.
public struct TerminalEnginePalette: Sendable, Equatable {
    public let ansi16: [TerminalFrameColor]
    public let foreground: TerminalFrameColor
    public let background: TerminalFrameColor
    public let cursor: TerminalFrameColor?

    public init(
        ansi16: [TerminalFrameColor],
        foreground: TerminalFrameColor,
        background: TerminalFrameColor,
        cursor: TerminalFrameColor? = nil
    ) {
        self.ansi16 = ansi16
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
    }
}

/// Provenance of the terminal process bound to a `TerminalSessionCore`.
/// Determines the default automatic escape-sequence query response policy:
/// - `.local`: trusted host local PTY (`This Mac`) -> `.localFull`
/// - `.remote`: remote SSH / Mesh peer PTY -> `.remoteSafe` (fail-closed)
public enum TerminalSessionProvenance: Sendable, Equatable, Hashable {
    case local
    case remote

    public var defaultQueryResponsePolicy: TerminalQueryResponsePolicy {
        switch self {
        case .local: return .localFull
        case .remote: return .remoteSafe
        }
    }
}

/// Complete, monotonic engine configuration submitted by platform layers (§13.4).
public struct TerminalEngineConfiguration: Sendable, Equatable {
    public let revision: UInt64
    public let layout: TerminalLayoutSnapshot
    public let palette: TerminalEnginePalette
    public let scrollbackLines: Int
    public let cursorStyle: TerminalCursorStyle
    public let osc52Policy: TerminalOSC52Policy
    /// Optional explicit override for the session's centralized terminal query response policy.
    /// When `nil`, the session preserves its active policy initialized from `TerminalSessionProvenance`.
    public let queryResponsePolicy: TerminalQueryResponsePolicy?

    public init(
        revision: UInt64,
        layout: TerminalLayoutSnapshot,
        palette: TerminalEnginePalette,
        scrollbackLines: Int,
        cursorStyle: TerminalCursorStyle,
        osc52Policy: TerminalOSC52Policy,
        queryResponsePolicy: TerminalQueryResponsePolicy? = nil
    ) {
        self.revision = revision
        self.layout = layout
        self.palette = palette
        self.scrollbackLines = scrollbackLines
        self.cursorStyle = cursorStyle
        self.osc52Policy = osc52Policy
        self.queryResponsePolicy = queryResponsePolicy
    }
}

/// Settlement outcome for `TerminalSessionCore.applyConfiguration(_:)` (§13.4).
/// `.applied` certifies local engine commit only; it does not claim remote PTY resize confirmation.
public enum TerminalConfigurationResult: Sendable, Equatable {
    case applied
    case unchanged
    case superseded
    case invalid
    case closed
}

extension TerminalEngineConfiguration {
    static let minColumns = 2
    static let minRows = 1
    static let maxGridDimension = Int(UInt16.max)
    static let minScrollbackLines = 1_000
    static let maxScrollbackLines = 100_000
    private static let maxSafePixelDimension = Double(Int32.max)

    var isValid: Bool {
        guard (Self.minColumns...Self.maxGridDimension).contains(layout.columns),
              (Self.minRows...Self.maxGridDimension).contains(layout.rows),
              palette.ansi16.count == 16,
              (Self.minScrollbackLines...Self.maxScrollbackLines).contains(scrollbackLines) else {
            return false
        }
        guard layout.scale.isFinite, layout.scale > 0,
              layout.subrowOffset.isFinite,
              layout.drawableSize.width >= 0, layout.drawableSize.height >= 0,
              layout.contentInsets.top.isFinite, layout.contentInsets.top >= 0,
              layout.contentInsets.leading.isFinite, layout.contentInsets.leading >= 0,
              layout.contentInsets.bottom.isFinite, layout.contentInsets.bottom >= 0,
              layout.contentInsets.trailing.isFinite, layout.contentInsets.trailing >= 0 else {
            return false
        }
        let metrics = layout.cellMetrics
        guard metrics.widthPoints.isFinite, metrics.widthPoints > 0,
              metrics.heightPoints.isFinite, metrics.heightPoints > 0,
              metrics.scale.isFinite, metrics.scale > 0,
              metrics.baselinePoints.isFinite, metrics.baselinePoints >= 0,
              metrics.underlineThicknessPoints.isFinite, metrics.underlineThicknessPoints > 0,
              metrics.underlineOffsetPoints.isFinite else {
            return false
        }
        let cellWPx = metrics.widthPoints * metrics.scale
        let cellHPx = metrics.heightPoints * metrics.scale
        let layoutWPx = metrics.widthPoints * layout.scale
        let layoutHPx = metrics.heightPoints * layout.scale
        guard cellWPx.isFinite, cellWPx > 0, cellWPx.rounded() <= Self.maxSafePixelDimension,
              cellHPx.isFinite, cellHPx > 0, ceil(cellHPx - 1e-4) <= Self.maxSafePixelDimension,
              layoutWPx.isFinite, layoutWPx > 0, layoutWPx.rounded() <= Self.maxSafePixelDimension,
              layoutHPx.isFinite, layoutHPx > 0, ceil(layoutHPx - 1e-4) <= Self.maxSafePixelDimension else {
            return false
        }
        let snappedW = max(1, Int(cellWPx.rounded()))
        let snappedH = max(1, Int(ceil(cellHPx - 1e-4)))
        guard !layout.columns.multipliedReportingOverflow(by: snappedW).overflow,
              !layout.rows.multipliedReportingOverflow(by: snappedH).overflow else {
            return false
        }
        return true
    }

    func makeGuardUpdate(colsOverride: Int? = nil, rowsOverride: Int? = nil) -> TerminalGuardConfigurationUpdate {
        TerminalGuardConfigurationUpdate(
            cols: colsOverride ?? layout.columns,
            rows: rowsOverride ?? layout.rows,
            cellMetrics: layout.cellMetrics,
            palette: TerminalGuardThemePalette(
                ansi16: palette.ansi16,
                foreground: palette.foreground,
                background: palette.background,
                cursor: palette.cursor
            ),
            cursorStyle: TerminalSessionCore.mapCursorStyle(cursorStyle),
            scrollbackLines: scrollbackLines,
            queryResponsePolicy: queryResponsePolicy
        )
    }

    /// Builds a non-grid configuration update preserving the authoritative host grid size.
    func makeGuardUpdate(preservingGridSize gridSize: TerminalSize) -> TerminalGuardConfigurationUpdate {
        makeGuardUpdate(colsOverride: gridSize.cols, rowsOverride: gridSize.rows)
    }
}
