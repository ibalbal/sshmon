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
    let expectedIdentities: [UUID: TerminalAttachmentIdentity]

    fileprivate init(expectedIdentities: [UUID: TerminalAttachmentIdentity]) {
        self.expectedIdentities = expectedIdentities
    }

    func expectedIdentity(for paneID: UUID) -> TerminalAttachmentIdentity? {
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
    enum ForgetDecision: Sendable, Equatable {
        case historyOnly
        case terminateAndForget(MacConfirmedTermination)
    }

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

    static func makeForgetAlert(title: String, hasLiveSessions: Bool, isLocal: Bool = false) -> NSAlert {
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        if hasLiveSessions {
            alert.messageText = isLocal
                ? lang.trFormat("忘记本地会话「%@」？", title)
                : lang.trFormat("忘记会话「%@」？", title)
            alert.informativeText = lang.tr("历史画面将被删除；可选择仅删除历史并保留后台进程，或同时结束正在运行的进程。")
            let historyOnlyBtn = alert.addButton(withTitle: lang.tr("仅删除历史"))
            historyOnlyBtn.keyEquivalent = "\r"
            let killBtn = alert.addButton(withTitle: lang.tr("结束进程并删除"))
            killBtn.hasDestructiveAction = true
            killBtn.keyEquivalent = ""
            let cancelBtn = alert.addButton(withTitle: lang.tr("取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
        } else {
            alert.messageText = isLocal
                ? lang.trFormat("删除本地会话「%@」的历史记录？", title)
                : lang.trFormat("删除会话「%@」的历史记录？", title)
            alert.informativeText = lang.tr("历史画面将被删除且无法恢复。")
            let deleteBtn = alert.addButton(withTitle: lang.tr("删除历史"))
            deleteBtn.hasDestructiveAction = true
            deleteBtn.keyEquivalent = ""
            let cancelBtn = alert.addButton(withTitle: lang.tr("取消"))
            cancelBtn.keyEquivalent = "\u{1b}"
        }
        return alert
    }

    // MARK: - Confirmation Presenters

    func confirmCloseRemoteTab(
        title: String,
        liveIdentities: [UUID: TerminalAttachmentIdentity],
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
        paneID: UUID,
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
        sessionID: UUID,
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

    func confirmForgetRemoteTab(
        title: String,
        liveIdentities: [UUID: TerminalAttachmentIdentity],
        in preferredWindow: NSWindow?,
        onDecision: @escaping @MainActor (ForgetDecision) -> Void
    ) {
        guard let window = resolveVisibleWindow(preferred: preferredWindow) else { return }
        let hasLive = !liveIdentities.isEmpty
        let alert = Self.makeForgetAlert(title: title, hasLiveSessions: hasLive, isLocal: false)
        presentSheet(alert, window) { response in
            if hasLive {
                switch response {
                case .alertFirstButtonReturn:
                    onDecision(.historyOnly)
                case .alertSecondButtonReturn:
                    onDecision(.terminateAndForget(MacConfirmedTermination(expectedIdentities: liveIdentities)))
                default:
                    break
                }
            } else if response == .alertFirstButtonReturn {
                onDecision(.historyOnly)
            }
        }
    }

    func confirmForgetLocalSession(
        title: String,
        sessionID: UUID,
        liveIdentity: TerminalAttachmentIdentity?,
        in preferredWindow: NSWindow?,
        onDecision: @escaping @MainActor (ForgetDecision) -> Void
    ) {
        guard let window = resolveVisibleWindow(preferred: preferredWindow) else { return }
        let hasLive = (liveIdentity != nil)
        let alert = Self.makeForgetAlert(title: title, hasLiveSessions: hasLive, isLocal: true)
        presentSheet(alert, window) { response in
            if let identity = liveIdentity {
                switch response {
                case .alertFirstButtonReturn:
                    onDecision(.historyOnly)
                case .alertSecondButtonReturn:
                    onDecision(.terminateAndForget(MacConfirmedTermination(expectedIdentities: [sessionID: identity])))
                default:
                    break
                }
            } else if response == .alertFirstButtonReturn {
                onDecision(.historyOnly)
            }
        }
    }
}
