import Foundation

/// Keep the expanded window budget stable; hand the metric column's saved
/// width to the terminal rather than making the overall window larger.
public enum ServerDetailLayout {
    public static let defaultTerminalWidth: CGFloat = 640
    public static let minimumTerminalWidth: CGFloat = 400
    public static let terminalMonitorWidth: CGFloat = 240

    public static func monitorColumnWidth(_ normalWidth: CGFloat, terminalExpanded: Bool, monitorCollapsed: Bool = false) -> CGFloat {
        guard terminalExpanded else { return normalWidth }
        if monitorCollapsed { return 0 }
        return min(normalWidth, terminalMonitorWidth)
    }

    public static func size(monitorWidth: CGFloat, terminalExpanded: Bool, monitorCollapsed: Bool = false,
                            terminalWidth: CGFloat = defaultTerminalWidth,
                            height: CGFloat = 680, screen: CGSize) -> CGSize {
        let compressed = monitorColumnWidth(monitorWidth, terminalExpanded: terminalExpanded, monitorCollapsed: monitorCollapsed)
        let divider: CGFloat = (terminalExpanded && !monitorCollapsed) ? 1 : 0
        let width: CGFloat
        if terminalExpanded {
            let desiredTotal = monitorWidth + terminalWidth + 1
            let requiredMinimum = compressed + minimumTerminalWidth + divider
            width = max(requiredMinimum, desiredTotal)
        } else {
            width = monitorWidth
        }
        return CGSize(width: min(width, max(1, screen.width)), height: min(height, max(1, screen.height - 32)))
    }

    public static func terminalWidthBudget(windowWidth: CGFloat, monitorWidth: CGFloat, monitorCollapsed: Bool = false) -> CGFloat {
        let compressed = monitorColumnWidth(monitorWidth, terminalExpanded: true, monitorCollapsed: monitorCollapsed)
        let divider: CGFloat = monitorCollapsed ? 0 : 1
        let minWindow = compressed + minimumTerminalWidth + divider
        let clampedWindow = max(minWindow, windowWidth)
        return clampedWindow - monitorWidth - 1
    }

    public static func resizedFrame(_ frame: CGRect, size: CGSize, screens: [CGRect]) -> CGRect {
        let desired = CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        return PanelLayout.clampedFrame(desired, visibleFrames: screens, minimumSize: CGSize(width: 1, height: 1))
    }
}
