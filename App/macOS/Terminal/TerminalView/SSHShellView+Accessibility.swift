import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - VoiceOver / NSAccessibility Driven Strictly by `TerminalPresentedSnapshot`

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .textArea
    }

    override func accessibilityLabel() -> String? {
        let baseTitle = driver?.state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (baseTitle?.isEmpty == false ? baseTitle! : "终端")
        guard let state = driver?.state else { return title }
        if state.isHistoryOnly {
            return "\(title)，只读历史"
        }
        if !state.canWrite && state.controlRole == .observer {
            return "\(title)，旁观只读"
        }
        switch state.link {
        case .reconnecting:
            return "\(title)，正在重新连接"
        case .daemonRestarting:
            return "\(title)，服务恢复中"
        case .ended:
            return "\(title)，会话已结束"
        default:
            return title
        }
    }

    override func accessibilityValue() -> Any? {
        latestPresentedSnapshot?.visibleText() ?? ""
    }

    override func accessibilitySelectedText() -> String? {
        latestPresentedSnapshot?.selectedTextInVisibleLines() ?? ""
    }

    override func accessibilityNumberOfCharacters() -> Int {
        (latestPresentedSnapshot?.visibleText() ?? "").utf16.count
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        let len = (latestPresentedSnapshot?.visibleText() ?? "").utf16.count
        return NSRange(location: 0, length: len)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let snapshot = latestPresentedSnapshot else { return .zero }
        var remaining = max(0, range.location)
        for line in snapshot.visibleLines where line.viewportRow >= 0 && line.viewportRow < snapshot.layout.rows {
            let lineLen = line.text.utf16.count
            if remaining <= lineLen {
                let col = line.column(forUTF16Offset: remaining)
                let rect = line.cellRectPoints(column: col, columnSpan: 1, layout: snapshot.layout, clipped: true)
                let local = viewRect(fromTopDown: rect)
                let winRect = convert(local, to: nil)
                return window?.convertToScreen(winRect) ?? winRect
            }
            remaining -= (lineLen + (line.isWrappedFromPrevious ? 0 : 1))
        }
        return .zero
    }

    /// Posts `.valueChanged` ONLY when `TerminalPresentedSnapshot.textContentRevision` advances,
    /// ensuring cursor blink phase and pure theme switches never trigger duplicate VoiceOver speech.
    @discardableResult
    func notifyAccessibilityIfTextContentChanged() -> Bool {
        guard let revision = latestPresentedSnapshot?.textContentRevision,
              revision != lastAnnouncedTextContentRevision else {
            return false
        }
        lastAnnouncedTextContentRevision = revision
        NSAccessibility.post(element: self, notification: .valueChanged)
        return true
    }
}
