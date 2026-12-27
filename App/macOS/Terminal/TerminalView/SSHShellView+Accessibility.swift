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

    private static let fallbackAccessibilityAdapter = MacTerminalAccessibilityAdapter(
        isAccessibilityActive: { false }
    )

    private var accessibilityAdapter: MacTerminalAccessibilityAdapter {
        (surfaceHost as? MacTerminalSurfaceView)?.accessibilityAdapter ?? Self.fallbackAccessibilityAdapter
    }

    override func accessibilityValue() -> Any? {
        accessibilityAdapter.accessibilityValue(for: latestPresentedSnapshot)
    }

    override func accessibilitySelectedText() -> String? {
        accessibilityAdapter.accessibilitySelectedText(for: latestPresentedSnapshot)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        accessibilityAdapter.accessibilitySelectedTextRange(for: latestPresentedSnapshot)
    }

    override func accessibilityNumberOfCharacters() -> Int {
        accessibilityAdapter.accessibilityNumberOfCharacters(for: latestPresentedSnapshot)
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        accessibilityAdapter.accessibilityVisibleCharacterRange(for: latestPresentedSnapshot)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        accessibilityAdapter.accessibilityString(for: range, in: latestPresentedSnapshot)
    }

    override func accessibilityLine(for index: Int) -> Int {
        accessibilityAdapter.accessibilityLine(for: index, in: latestPresentedSnapshot)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        accessibilityAdapter.accessibilityRange(forLine: line, in: latestPresentedSnapshot)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let rect = accessibilityAdapter.accessibilityTerminalRect(for: range, in: latestPresentedSnapshot) else {
            return .zero
        }
        let local = viewRect(fromTopDown: rect)
        let winRect = convert(local, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    /// Posts `.valueChanged` ONLY when `TerminalPresentedSnapshot.textContentRevision` advances
    /// and VoiceOver is enabled, ensuring cursor blink phase, pure theme switches, and normal
    /// typing without assistive technology never incur accessibility notification overhead.
    @discardableResult
    func notifyAccessibilityIfTextContentChanged() -> Bool {
        guard let revision = latestPresentedSnapshot?.textContentRevision,
              revision != lastAnnouncedTextContentRevision else {
            return false
        }
        lastAnnouncedTextContentRevision = revision
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
        return true
    }
}
