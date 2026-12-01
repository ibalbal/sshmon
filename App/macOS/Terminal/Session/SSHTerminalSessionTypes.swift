import Foundation
import Observation
import SSHMonCore

extension SSHTerminalSession {
    enum Status { case idle, preview, connecting, connected, ended, failed }

    enum TabActivityState: Equatable {
        case unstarted
        case connecting
        case idlePrompt
        case runningCommand
        case interactiveIdle
        case interactiveTUI
        case abnormal
    }

    enum ForegroundContextMode: Equatable {
        case shellPrompt
        case batchCommand
        case interactiveCLI
        case alternateScreen
    }

    enum OSCTitleActivityHint: Equatable {
        case none
        case idle
        case busy
    }

    @MainActor
    @Observable
    final class CanvasViewState {
        var hasStarted: Bool
        var colorTheme: TerminalColorTheme
        var metalRendererEnabled: Bool

        init(hasStarted: Bool = false, colorTheme: TerminalColorTheme, metalRendererEnabled: Bool = false) {
            self.hasStarted = hasStarted
            self.colorTheme = colorTheme
            self.metalRendererEnabled = metalRendererEnabled
        }
    }

    @MainActor
    @Observable
    final class ViewportDimensionsState {
        var columns = 80
        var rows = 24
    }

    /// Isolates transient scroll/overlay/reconnect/paste UI state from tab strip & canvas structure.
    /// Exposes coarse `isScrolledBack` separately from `historyOffset` so overlay pills do not
    /// re-evaluate on every scrolled line while scrolling deep history.
    @MainActor
    @Observable
    final class ViewportOverlayState {
        var historyOffset = 0 {
            didSet {
                let scrolled = historyOffset > 0
                if isScrolledBack != scrolled {
                    isScrolledBack = scrolled
                }
            }
        }
        private(set) var isScrolledBack = false
        var hasNewOutput = false
        var canCopy = false
        var copiedBannerVisible = false
        var isAutoReconnecting = false
        var autoReconnectAttempt = 0
        var directUpgradePhase: DirectUpgradePhase = .idle
        var pendingMultilinePaste: PendingMultilinePaste?
    }

    static let busyTitleLeaseDurationMilliseconds = 15_000
    static let maxActiveCommandLength = TerminalTitleResolver.maxActiveCommandLength
    static let preferencesDidChangeNotification = Notification.Name("SSHTerminalPreferencesDidChange")
    nonisolated static let metalRendererDefaultsKey = "terminal.metalRenderer.v1"

    nonisolated static func preferredMetalRendererEnabled(defaults: UserDefaults? = .standard) -> Bool {
        defaults?.object(forKey: metalRendererDefaultsKey) as? Bool ?? false
    }

    nonisolated static func savePreferredMetalRendererEnabled(_ enabled: Bool, defaults: UserDefaults? = .standard) {
        defaults?.set(enabled, forKey: metalRendererDefaultsKey)
    }

    enum TabShortcutAction: Equatable {
        case newSameServerTab
        case closeCurrentTab
        case stepTab(Int)
        case selectIndex(Int)
    }

    struct PendingMultilinePaste: Equatable {
        let text: String
        let lineCount: Int
        let preview: String
    }

    // MARK: - Static Forwarding (Source Compatibility for Callers & Tests)

    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        TerminalDirectoryTracker.buildInitialDirectoryCommand(directory)
    }
    static func shortenDirectory(_ raw: String, username: String = "") -> String {
        TerminalDirectoryTracker.shortenDirectory(raw, username: username)
    }
    static func extractDirectoryFromPromptPrefix(_ rawPrefix: String) -> String? {
        TerminalDirectoryTracker.extractDirectoryFromPromptPrefix(rawPrefix)
    }
    static func extractCDTarget(fromEchoedRow rawRow: String) -> String? {
        TerminalDirectoryTracker.extractCDTarget(fromEchoedRow: rawRow)
    }
    static func isGenericInteractiveCLITitle(_ raw: String) -> Bool {
        TerminalTitleResolver.isGenericInteractiveCLITitle(raw)
    }
    static func extractInteractiveCLIPromptTopic(fromEchoedRow rawRow: String) -> (topic: String?, isSessionReset: Bool) {
        TerminalTitleResolver.extractInteractiveCLIPromptTopic(fromEchoedRow: rawRow)
    }
    static func isInteractiveCLICommand(_ rawCommandLine: String) -> Bool {
        TerminalTitleResolver.isInteractiveCLICommand(rawCommandLine)
    }
    static func extractCommandAfterPrompt(fromEchoedRow rawRow: String) -> String? {
        TerminalTitleResolver.extractCommandAfterPrompt(fromEchoedRow: rawRow)
    }
    static func extractCommandSummary(fromEchoedRow rawRow: String) -> String? {
        TerminalTitleResolver.extractCommandSummary(fromEchoedRow: rawRow)
    }
    static func classifyAIOSCTitle(_ rawBody: String) -> OSCTitleActivityHint {
        TerminalTitleResolver.classifyAIOSCTitle(rawBody)
    }
    static func stripLeadingCLISpinnerPrefix(_ raw: String) -> String {
        TerminalTitleResolver.stripLeadingCLISpinnerPrefix(raw)
    }
}
