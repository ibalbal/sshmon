import AppKit
import CoreGraphics
import Foundation
import SSHMonCore
import SwiftTerm

/// Renders per-command OSC 133 exit-code gutter indicators and right-edge duration badges.
///
/// Row pixel geometry is sourced EXCLUSIVELY from `TerminalPresentedSnapshot.line(forAbsoluteRow:)?.lineRect`
/// paired with `TerminalSemanticSnapshot` (P2-00 §13.6.1) — never reading a live `Terminal` or
/// duplicating row-height/scrollback pixel formulas.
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
    private var lastPaletteIsDark = true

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
        refresh(
            terminalFrame: terminalFrame,
            snapshot: terminal?.latestPresentedSnapshot,
            semanticSnapshot: terminal?.cachedSemanticSnapshot,
            isAlternateScreen: terminal?.isAlternateScreen ?? false,
            isDark: terminal?.appliedPaletteIsDark ?? true
        )
    }

    func refresh(
        terminalFrame: NSRect,
        snapshot: TerminalPresentedSnapshot?,
        semanticSnapshot: TerminalSemanticSnapshot?,
        isAlternateScreen: Bool,
        isDark: Bool
    ) {
        lastPaletteIsDark = isDark
        guard !isAlternateScreen,
              let snapshot,
              let blocks = semanticSnapshot?.blocks,
              !blocks.isEmpty,
              !snapshot.visibleLines.isEmpty,
              bounds.height > 0 else {
            if !visibleMarkers.isEmpty {
                visibleMarkers.removeAll()
                needsDisplay = true
            }
            return
        }

        // Convert non-flipped parent `terminalFrame` top edge into this flipped gutter's top-down Y space.
        let terminalTopInGutter = bounds.height - terminalFrame.maxY
        var nextMarkers: [VisibleMarker] = []
        nextMarkers.reserveCapacity(min(blocks.count, snapshot.visibleLines.count))

        for block in blocks {
            guard let line = snapshot.line(forAbsoluteRow: block.promptStartRow) else { continue }
            let rowH = max(1, CGFloat(line.lineRect.height))
            let topY = terminalTopInGutter + CGFloat(line.lineRect.minY)
            guard topY + rowH >= 0 && topY <= bounds.height else { continue }

            let durationString = block.duration.flatMap(Self.formatDuration)
            nextMarkers.append(
                VisibleMarker(
                    blockID: block.id,
                    bufferRow: block.promptStartRow,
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
            if round(a.topY + a.rowHeight * 0.5) != round(b.topY + b.rowHeight * 0.5) {
                return true
            }
        }
        return false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !visibleMarkers.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isDark = lastPaletteIsDark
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
