import AppKit
import Foundation
import SSHMonCore

/// Unforgeable proof that the user explicitly confirmed process termination inside an `NSAlert`
/// presented by `MacTerminalCloseConfirmation`, carrying the `TerminalAttachmentIdentity`
/// snapshot captured when the confirmation dialog was presented (`P2-0506-confirm-target`).
///
/// Only `MacTerminalCloseConfirmation` can construct this value (`fileprivate init`).
/// Every App-layer call to `forget(.terminating(expecting:))` requires this value.
struct MacConfirmedTermination: Sendable, Equatable {
    let expectedIdentities: [TerminalPaneID: TerminalAttachmentIdentity]

    fileprivate init(expectedIdentities: [TerminalPaneID: TerminalAttachmentIdentity]) {
        self.expectedIdentities = expectedIdentities
    }

    func expectedIdentity(for paneID: TerminalPaneID) -> TerminalAttachmentIdentity? {
        expectedIdentities[paneID]
    }
}

/// Single macOS confirmation presenter for destructive terminal process termination and forget actions.
///
/// Structural invariants:
/// - Captures `TerminalAttachmentIdentity` before showing the `NSAlert` sheet and constructs
///   `MacConfirmedTermination` strictly after the user confirms the destructive button.
/// - Resolves the presentation window as `preferred` (if visible) -> visible `NSApp.keyWindow`
///   -> visible `NSApp.mainWindow`; if no visible window exists, performs NO termination and
///   invokes no destructive callback.
@MainActor
final class MacTerminalCloseConfirmation {
    typealias SheetPresenter = @MainActor (
        NSAlert,
        NSWindow,
        @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) -> Void

    static let defaultSheetPresenter: SheetPresenter = { alert, window, completion in
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                completion(response)
            }
        }
    }

    static let defaultFallbackWindowProvider: @MainActor () -> NSWindow? = {
        if let key = NSApp.keyWindow, key.isVisible { return key }
        if let main = NSApp.mainWindow, main.isVisible { return main }
        return nil
    }

    private let presentSheet: SheetPresenter
    private let fallbackWindowProvider: @MainActor () -> NSWindow?

    init(
        presentSheet: @escaping SheetPresenter = MacTerminalCloseConfirmation.defaultSheetPresenter,
        fallbackWindowProvider: @escaping @MainActor () -> NSWindow? = MacTerminalCloseConfirmation.defaultFallbackWindowProvider
    ) {
        self.presentSheet = presentSheet
        self.fallbackWindowProvider = fallbackWindowProvider
    }

    func resolveVisibleWindow(preferred: NSWindow?) -> NSWindow? {
        if let preferred, preferred.isVisible { return preferred }
        if let fallback = fallbackWindowProvider(), fallback.isVisible { return fallback }
        return nil
    }

    // MARK: - Alert Builders

    static func makeCloseRemoteTabAlert(title: String, livePaneCount: Int) -> NSAlert {
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("结束并关闭「%@」？", title)
        alert.informativeText = livePaneCount > 1
            ? lang.trFormat("该标签包含 %lld 个活跃终端分屏。结束并关闭会终止这些进程；如需保持后台运行，请改用「分离会话」。", livePaneCount)
            : lang.tr("进程将被结束且无法恢复；如需保持后台运行，请改用「分离会话」。")
        let stopButton = alert.addButton(withTitle: lang.tr("结束并关闭"))
        stopButton.hasDestructiveAction = true
        stopButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: lang.tr("取消"))
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    static func makeCloseSplitPaneAlert(title: String) -> NSAlert {
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("结束并关闭分屏「%@」？", title)
        alert.informativeText = lang.tr("该分屏中的进程将被结束且无法恢复。")
        let stopButton = alert.addButton(withTitle: lang.tr("结束并关闭"))
        stopButton.hasDestructiveAction = true
        stopButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: lang.tr("取消"))
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    static func makeCloseLocalSessionAlert(title: String) -> NSAlert {
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("结束并关闭本地会话「%@」？", title)
        alert.informativeText = lang.tr("进程将被结束且无法恢复；如需保持后台运行，请改用「分离标签」。")
        let stopButton = alert.addButton(withTitle: lang.tr("结束进程"))
        stopButton.hasDestructiveAction = true
        stopButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: lang.tr("取消"))
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    static func makeForgetAlert(title: String, hasLiveSessions: Bool) -> NSAlert {
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("忘记会话「%@」？", title)
        alert.informativeText = lang.tr(hasLiveSessions
            ? "将关闭本机显示并删除本地历史，无法恢复。宿主上的进程会继续运行。"
            : "历史画面将被删除且无法恢复。")
        let remove = alert.addButton(withTitle: lang.tr("仅删除历史"))
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: lang.tr("取消")).keyEquivalent = "\u{1b}"
        return alert
    }

    // MARK: - Confirmation Presenters

    func confirmCloseRemoteTab(
        title: String,
        liveIdentities: [TerminalPaneID: TerminalAttachmentIdentity],
        in preferredWindow: NSWindow?,
        onConfirm: @escaping @MainActor (MacConfirmedTermination) -> Void
    ) {
        guard !liveIdentities.isEmpty,
              let window = resolveVisibleWindow(preferred: preferredWindow) else {
            return
        }
        let alert = Self.makeCloseRemoteTabAlert(title: title, livePaneCount: liveIdentities.count)
        presentSheet(alert, window) { response in
            guard response == .alertFirstButtonReturn else { return }
            onConfirm(MacConfirmedTermination(expectedIdentities: liveIdentities))
        }
    }

    func confirmCloseSplitPane(
        title: String,
        paneID: TerminalPaneID,
        identity: TerminalAttachmentIdentity,
        in preferredWindow: NSWindow?,
        onConfirm: @escaping @MainActor (MacConfirmedTermination) -> Void
    ) {
        guard let window = resolveVisibleWindow(preferred: preferredWindow) else { return }
        let alert = Self.makeCloseSplitPaneAlert(title: title)
        let captured = [paneID: identity]
        presentSheet(alert, window) { response in
            guard response == .alertFirstButtonReturn else { return }
            onConfirm(MacConfirmedTermination(expectedIdentities: captured))
        }
    }

    func confirmCloseLocalSession(
        title: String,
        sessionID: TerminalPaneID,
        identity: TerminalAttachmentIdentity,
        in preferredWindow: NSWindow?,
        onConfirm: @escaping @MainActor (MacConfirmedTermination) -> Void
    ) {
        guard let window = resolveVisibleWindow(preferred: preferredWindow) else { return }
        let alert = Self.makeCloseLocalSessionAlert(title: title)
        let captured = [sessionID: identity]
        presentSheet(alert, window) { response in
            guard response == .alertFirstButtonReturn else { return }
            onConfirm(MacConfirmedTermination(expectedIdentities: captured))
        }
    }

    func presentManagement(_ alert: NSAlert, in preferred: NSWindow?,
                           confirmed: @escaping @MainActor () -> Void) {
        guard let window = resolveVisibleWindow(preferred: preferred) else { return }
        presentSheet(alert, window) { response in
            if response == .alertFirstButtonReturn { confirmed() }
        }
    }
}
