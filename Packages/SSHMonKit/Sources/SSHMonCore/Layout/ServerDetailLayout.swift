import CoreGraphics
import Foundation

/// Keep the expanded window budget stable; hand the metric column's saved
/// width to the terminal rather than making the overall window larger, and
/// allocate an independent server-info-sized column when SFTP is open.
public enum ServerDetailLayout {
    public static let defaultTerminalWidth: CGFloat = 640
    public static let minimumTerminalWidth: CGFloat = 400
    public static let terminalMonitorWidth: CGFloat = 240
    public static let defaultSFTPWidth: CGFloat = 320
    public static let minimumSFTPWidth: CGFloat = 280

    public static func monitorColumnWidth(
        _ normalWidth: CGFloat,
        terminalExpanded: Bool,
        monitorCollapsed: Bool = false,
        sftpExpanded: Bool = false
    ) -> CGFloat {
        guard terminalExpanded || sftpExpanded else { return normalWidth }
        if monitorCollapsed { return 0 }
        if terminalExpanded {
            return min(normalWidth, terminalMonitorWidth)
        }
        return normalWidth
    }

    public static func sftpColumnWidth(_ preferredWidth: CGFloat = defaultSFTPWidth, sftpExpanded: Bool) -> CGFloat {
        guard sftpExpanded else { return 0 }
        return max(minimumSFTPWidth, preferredWidth)
    }

    public static func minimumWindowWidth(
        monitorWidth: CGFloat,
        terminalExpanded: Bool,
        monitorCollapsed: Bool = false,
        sftpExpanded: Bool = false
    ) -> CGFloat {
        guard terminalExpanded || sftpExpanded else { return monitorWidth }
        let mon = monitorColumnWidth(
            monitorWidth,
            terminalExpanded: terminalExpanded,
            monitorCollapsed: monitorCollapsed,
            sftpExpanded: sftpExpanded
        )
        switch (terminalExpanded, sftpExpanded) {
        case (true, false):
            return monitorCollapsed ? minimumTerminalWidth : (mon + minimumTerminalWidth + 1)
        case (false, true):
            return monitorCollapsed ? minimumSFTPWidth : (mon + minimumSFTPWidth + 1)
        case (true, true):
            let dividers: CGFloat = monitorCollapsed ? 1 : 2
            return mon + minimumTerminalWidth + minimumSFTPWidth + dividers
        case (false, false):
            return monitorWidth
        }
    }

    public static func size(
        monitorWidth: CGFloat,
        terminalExpanded: Bool,
        monitorCollapsed: Bool = false,
        terminalWidth: CGFloat = defaultTerminalWidth,
        sftpExpanded: Bool = false,
        sftpWidth: CGFloat = defaultSFTPWidth,
        height: CGFloat = 680,
        screen: CGSize
    ) -> CGSize {
        let compressed = monitorColumnWidth(
            monitorWidth,
            terminalExpanded: terminalExpanded,
            monitorCollapsed: monitorCollapsed,
            sftpExpanded: sftpExpanded
        )
        let sftp = sftpColumnWidth(sftpWidth, sftpExpanded: sftpExpanded)
        let width: CGFloat
        switch (terminalExpanded, sftpExpanded) {
        case (false, false):
            width = monitorWidth
        case (true, false):
            let divider: CGFloat = monitorCollapsed ? 0 : 1
            let desiredTotal = monitorWidth + terminalWidth + 1
            let requiredMinimum = compressed + minimumTerminalWidth + divider
            width = max(requiredMinimum, desiredTotal)
        case (false, true):
            let divider: CGFloat = monitorCollapsed ? 0 : 1
            width = compressed + sftp + divider
        case (true, true):
            let dividers: CGFloat = monitorCollapsed ? 1 : 2
            let desiredTotal = (monitorWidth + terminalWidth + 1) + 1 + sftp
            let requiredMinimum = compressed + minimumTerminalWidth + sftp + dividers
            width = max(requiredMinimum, desiredTotal)
        }
        return CGSize(width: min(width, max(1, screen.width)), height: min(height, max(1, screen.height - 32)))
    }

    public static func terminalWidthBudget(
        windowWidth: CGFloat,
        monitorWidth: CGFloat,
        monitorCollapsed: Bool = false,
        sftpExpanded: Bool = false,
        sftpWidth: CGFloat = defaultSFTPWidth
    ) -> CGFloat {
        let compressed = monitorColumnWidth(
            monitorWidth,
            terminalExpanded: true,
            monitorCollapsed: monitorCollapsed,
            sftpExpanded: sftpExpanded
        )
        let sftpExtra: CGFloat = sftpExpanded ? (sftpColumnWidth(sftpWidth, sftpExpanded: true) + 1) : 0
        let divider: CGFloat = monitorCollapsed ? 0 : 1
        let minWindow = compressed + minimumTerminalWidth + divider + sftpExtra
        let clampedWindow = max(minWindow, windowWidth)
        return clampedWindow - sftpExtra - monitorWidth - 1
    }

    public static func sftpWidthBudget(
        windowWidth: CGFloat,
        monitorWidth: CGFloat,
        monitorCollapsed: Bool = false
    ) -> CGFloat {
        let mon = monitorCollapsed ? 0 : monitorWidth
        let divider: CGFloat = monitorCollapsed ? 0 : 1
        return max(minimumSFTPWidth, windowWidth - mon - divider)
    }

    public static func resizedFrame(_ frame: CGRect, size: CGSize, screens: [CGRect]) -> CGRect {
        let desired = CGRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
        return PanelLayout.clampedFrame(desired, visibleFrames: screens, minimumSize: CGSize(width: 1, height: 1))
    }
}
