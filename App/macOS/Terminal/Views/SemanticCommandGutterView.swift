import AppKit
import CoreGraphics
import Foundation
import SwiftTerm

/// Renders per-command OSC 133 exit-code gutter dots (emerald/coral/amber) in the left margin and
/// execution duration readouts along the right edge, staying pixel-locked during 120Hz smooth scrolling
/// across both Metal and CoreGraphics renderers with zero idle timers.
final class SemanticCommandGutterView: NSView {
    struct VisibleMarker: Equatable {
        let blockID: UInt64
        let bufferRow: Int
        let topY: CGFloat
        let rowHeight: CGFloat
        let phase: SemanticCommandPhase
        let exitCode: Int?
        let durationText: String?
    }

    private static let errorDotColor = NSColor(srgbRed: 0.95, green: 0.37, blue: 0.37, alpha: 0.95).cgColor
    private static let successDotColor = NSColor(srgbRed: 0.30, green: 0.82, blue: 0.54, alpha: 0.90).cgColor
    private static let runningDotColor = NSColor(srgbRed: 0.98, green: 0.62, blue: 0.22, alpha: 0.92).cgColor
    private static let promptDotColorDark = NSColor(calibratedWhite: 1.0, alpha: 0.24).cgColor
    private static let promptDotColorLight = NSColor(calibratedWhite: 0.0, alpha: 0.20).cgColor
    private static let pillBgDark = NSColor(calibratedWhite: 0.12, alpha: 0.78).cgColor
    private static let pillBgLight = NSColor(calibratedWhite: 0.95, alpha: 0.84).cgColor
    private static let badgeFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
    private static let badgeAttrsErrorDark: [NSAttributedString.Key: Any] = [
        .font: badgeFont,
        .foregroundColor: NSColor(srgbRed: 0.95, green: 0.42, blue: 0.42, alpha: 0.92)
    ]
    private static let badgeAttrsErrorLight: [NSAttributedString.Key: Any] = [
        .font: badgeFont,
        .foregroundColor: NSColor(srgbRed: 0.95, green: 0.42, blue: 0.42, alpha: 0.88)
    ]
    private static let badgeAttrsNormalDark: [NSAttributedString.Key: Any] = [
        .font: badgeFont,
        .foregroundColor: NSColor(calibratedWhite: 0.80, alpha: 0.68)
    ]
    private static let badgeAttrsNormalLight: [NSAttributedString.Key: Any] = [
        .font: badgeFont,
        .foregroundColor: NSColor(calibratedWhite: 0.25, alpha: 0.68)
    ]

    weak var terminal: SSHShellView?
    private(set) var visibleMarkers: [VisibleMarker] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func formatDuration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0.05 else { return nil }
        if seconds < 1.0 {
            return "\(Int((seconds * 1_000).rounded()))ms"
        }
        if seconds < 60.0 {
            return String(format: "%.1fs", seconds)
        }
        let mins = Int(seconds) / 60
        let secs = Int(seconds.rounded()) % 60
        return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m"
    }

    func refresh(terminalFrame: NSRect) {
        guard let terminal, !terminal.isAlternateScreen else {
            if !visibleMarkers.isEmpty {
                visibleMarkers.removeAll()
                needsDisplay = true
            }
            return
        }
        let term = terminal.getTerminal()
        let blocks = term.semanticCommandBlocks
        let rowH = max(12, terminal.rowHeight)
        guard !blocks.isEmpty, term.rows > 0, bounds.height > 0 else {
            if !visibleMarkers.isEmpty {
                visibleMarkers.removeAll()
                needsDisplay = true
            }
            return
        }

        let yDisp = term.getTopVisibleRow()
        let subOffset = terminal.subRowPixelOffset
        let minVisibleRow = max(0, yDisp - 1)
        let maxVisibleRow = yDisp + term.rows + 1

        // Blocks are ordered monotonically by `promptStartRow`; bail out early when disjoint.
        if blocks[blocks.count - 1].promptStartRow < minVisibleRow || blocks[0].promptStartRow > maxVisibleRow {
            if !visibleMarkers.isEmpty {
                visibleMarkers.removeAll(keepingCapacity: true)
                needsDisplay = true
            }
            return
        }

        var lo = 0
        var hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if blocks[mid].promptStartRow < minVisibleRow {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        guard lo < blocks.count, blocks[lo].promptStartRow <= maxVisibleRow else {
            if !visibleMarkers.isEmpty {
                visibleMarkers.removeAll(keepingCapacity: true)
                needsDisplay = true
            }
            return
        }

        var nextMarkers: [VisibleMarker] = []
        nextMarkers.reserveCapacity(min(blocks.count - lo, term.rows + 2))
        for idx in lo..<blocks.count {
            let block = blocks[idx]
            let promptRow = block.promptStartRow
            if promptRow > maxVisibleRow { break }
            let rowTopInTerminal = CGFloat(promptRow - yDisp) * rowH - subOffset
            let topY = terminalFrame.minY + rowTopInTerminal
            guard topY + rowH >= 0 && topY <= bounds.height else { continue }

            let durationString = block.duration.flatMap(Self.formatDuration)
            nextMarkers.append(
                VisibleMarker(
                    blockID: block.id,
                    bufferRow: promptRow,
                    topY: topY,
                    rowHeight: rowH,
                    phase: block.phase,
                    exitCode: block.exitCode,
                    durationText: durationString
                )
            )
        }

        if Self.markersDidMeaningfullyChange(visibleMarkers, nextMarkers) {
            visibleMarkers = nextMarkers
            needsDisplay = true
        }
    }

    private static func markersDidMeaningfullyChange(_ lhs: [VisibleMarker], _ rhs: [VisibleMarker]) -> Bool {
        guard lhs.count == rhs.count else { return true }
        for idx in 0..<lhs.count {
            let a = lhs[idx]
            let b = rhs[idx]
            if a.blockID != b.blockID
                || a.bufferRow != b.bufferRow
                || a.phase != b.phase
                || a.exitCode != b.exitCode
                || a.durationText != b.durationText
                || abs(a.rowHeight - b.rowHeight) >= 0.25 {
                return true
            }
            // `draw(_:)` snaps dot & pill vertical positions to integer `centerY`.
            if round(a.topY + a.rowHeight * 0.5) != round(b.topY + b.rowHeight * 0.5) {
                return true
            }
        }
        return false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !visibleMarkers.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = terminal?.appliedColorKey?.paletteIsDark ?? true
        let leftCenterX = max(5.5, min(6.5, bounds.width * 0.015))
        let canDrawBadges = bounds.width >= 260
        let promptDotCG = isDark ? Self.promptDotColorDark : Self.promptDotColorLight
        let pillBgCG = isDark ? Self.pillBgDark : Self.pillBgLight
        let errorAttrs = isDark ? Self.badgeAttrsErrorDark : Self.badgeAttrsErrorLight
        let normalAttrs = isDark ? Self.badgeAttrsNormalDark : Self.badgeAttrsNormalLight

        for marker in visibleMarkers {
            let centerY = round(marker.topY + marker.rowHeight * 0.5)
            let dotRadius: CGFloat = 2.75
            let dotRect = CGRect(
                x: round(leftCenterX - dotRadius),
                y: round(centerY - dotRadius),
                width: dotRadius * 2,
                height: dotRadius * 2
            )

            let dotColor: CGColor
            switch marker.phase {
            case .finished:
                if let code = marker.exitCode, code != 0 {
                    dotColor = Self.errorDotColor
                } else {
                    dotColor = Self.successDotColor
                }
            case .running:
                dotColor = Self.runningDotColor
            case .prompt, .commandInput:
                dotColor = promptDotCG
            }

            ctx.setFillColor(dotColor)
            ctx.fillEllipse(in: dotRect)

            // Draw right-aligned duration + non-zero exit status badge when room permits
            guard canDrawBadges else { continue }
            let nonZeroCode = (marker.exitCode ?? 0) != 0 ? marker.exitCode : nil
            let badgeText: String
            switch (nonZeroCode, marker.durationText) {
            case let (code?, dur?):
                badgeText = "✗ \(code) · \(dur)"
            case let (code?, nil):
                badgeText = "✗ \(code)"
            case let (nil, dur?):
                badgeText = dur
            case (nil, nil):
                continue
            }
            let attrs = nonZeroCode != nil ? errorAttrs : normalAttrs
            let attrStr = NSAttributedString(string: badgeText, attributes: attrs)
            let textSize = attrStr.size()
            let pillPadX: CGFloat = 5
            let pillPadY: CGFloat = 1.5
            let pillWidth = ceil(textSize.width + pillPadX * 2)
            let pillHeight = min(marker.rowHeight - 1, ceil(textSize.height + pillPadY * 2))
            let pillRect = CGRect(
                x: bounds.maxX - pillWidth - 14,
                y: round(centerY - pillHeight * 0.5),
                width: pillWidth,
                height: pillHeight
            )
            let path = CGPath(roundedRect: pillRect, cornerWidth: pillHeight * 0.5, cornerHeight: pillHeight * 0.5, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(pillBgCG)
            ctx.fillPath()
            attrStr.draw(
                at: CGPoint(
                    x: pillRect.minX + pillPadX,
                    y: pillRect.minY + (pillHeight - textSize.height) * 0.5
                )
            )
        }
    }
}
