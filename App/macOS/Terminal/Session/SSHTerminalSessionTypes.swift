import Foundation
import Metal
import Observation
import SSHMonCore

extension SSHTerminalSession {
    enum Status { case idle, preview, connecting, daemonRestarting, connected, ended, failed }

    typealias QueuedShellCommand = (command: String, execute: Bool)

    enum ShellReadiness {
        case nativePrompt
        case firstOutput
    }

    struct PendingShellStartup {
        let generation: UUID
        let automaticallyInject: Bool
        var command: QueuedShellCommand?
        var readiness: ShellReadiness?
    }

    enum TabActivityState: Equatable, Sendable {
        case unstarted
        case connecting
        case idlePrompt
        case runningCommand
        case waitingApproval
        case interactiveIdle
        case interactiveTUI
        case abnormal
    }

    enum ForegroundContextMode: Equatable, Sendable {
        case shellPrompt
        case batchCommand
        case interactiveCLI
        case alternateScreen
    }

    enum OSCTitleActivityHint: Equatable, Sendable {
        case none
        case idle
        case busy
    }

    enum TerminalOSC52Policy: String, Codable, CaseIterable, Equatable, Sendable {
        case allow
        case confirmToast
        case block

        var title: String {
            switch self {
            case .allow: return "允许直接写入 (Allow)"
            case .confirmToast: return "横幅确认后写入 (Toast Confirm)"
            case .block: return "禁止写入剪贴板 (Block)"
            }
        }
    }

    struct PendingOSC52ClipboardRequest: Equatable, Sendable {
        let text: String
        let byteCount: Int
        let preview: String
    }

    struct PendingLocalhostForwardRequest: Equatable, Sendable {
        let originalURL: URL
        let remotePort: Int
        let displayURLText: String
    }

    struct EphemeralPortForward: Identifiable, Equatable, Sendable {
        var id: Int { remotePort }
        let ruleID: UUID
        let localPort: Int
        let remotePort: Int
        let localURL: URL
    }

    struct StickyCommandBanner: Equatable, Sendable {
        let blockID: UInt64
        let commandText: String
        let isRunning: Bool
        let exitCode: Int?
        let durationText: String?
        let promptBufferRow: Int
    }

    @MainActor
    @Observable
    final class CanvasViewState {
        var hasStarted: Bool
        var colorTheme: TerminalColorTheme
        var metalRendererEnabled: Bool

        init(
            hasStarted: Bool = false,
            colorTheme: TerminalColorTheme,
            metalRendererEnabled: Bool = SSHTerminalSession.isMetalHardwareSupported
        ) {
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

    /// Isolates transient scroll/overlay/reconnect/paste/toast UI state from tab strip & canvas structure.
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
        var statusToastMessage: String?
        var reconnectStartedAt: ContinuousClock.Instant?
        var isAutoReconnecting: Bool { reconnectStartedAt != nil }
        var pendingMultilinePaste: PendingMultilinePaste?
        var pendingOSC52Clipboard: PendingOSC52ClipboardRequest?
        var pendingLocalhostForward: PendingLocalhostForwardRequest?
        var activeEphemeralForwards: [EphemeralPortForward] = []
        var stickyCommandBanner: StickyCommandBanner?
    }

    static let busyTitleLeaseDurationMilliseconds = 15_000
    static let maxActiveCommandLength = TerminalTitleResolver.maxActiveCommandLength
    static let preferencesDidChangeNotification = Notification.Name("SSHTerminalPreferencesDidChange")
    nonisolated static let metalRendererDefaultsKey = "terminal.metalRenderer.v1"

    nonisolated static var isMetalHardwareSupported: Bool {
        MTLCreateSystemDefaultDevice() != nil
    }

    nonisolated static func preferredMetalRendererEnabled(
        defaults: UserDefaults? = .standard,
        hardwareSupported: Bool = isMetalHardwareSupported
    ) -> Bool {
        guard hardwareSupported else { return false }
        return defaults?.object(forKey: metalRendererDefaultsKey) as? Bool ?? true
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
