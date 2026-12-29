import Foundation
import SSHMonCore

extension SSHTerminalSession {
    // MARK: - Single-Source Read-Only Projections & Sub-State Accessors

    var hasStarted: Bool {
        get { canvasState.hasStarted }
        set { setHasStarted(newValue) }
    }

    var status: Status {
        get { tabState.status }
        set { tabState.status = newValue }
    }

    var message: String {
        get { tabState.message }
        set { if tabState.message != newValue { tabState.message = newValue } }
    }

    var columns: Int {
        get { dimensionsState.columns }
        set { if dimensionsState.columns != newValue { dimensionsState.columns = newValue } }
    }

    var rows: Int {
        get { dimensionsState.rows }
        set { if dimensionsState.rows != newValue { dimensionsState.rows = newValue } }
    }

    var allowOSC52Clipboard: Bool {
        get { osc52Policy != .block }
        set { setOSC52Policy(newValue ? .confirmToast : .block) }
    }

    /// Single source of truth for whether this remote pane displays its interactive terminal
    /// canvas (as opposed to the unstarted landing card) and accepts AppKit responder focus.
    var isCanvasInteractive: Bool {
        if canvasState.hasStarted { return true }
        switch tabState.status {
        case .preview, .connecting, .daemonRestarting, .connected:
            return true
        case .idle, .ended, .failed:
            return false
        }
    }

    var isAutoReconnecting: Bool { linkChrome.isAutoReconnecting }

    var remoteDirectory: String {
        get { tabState.remoteDirectory }
        set { if tabState.remoteDirectory != newValue { tabState.remoteDirectory = newValue } }
    }

    var fullRemoteDirectory: String {
        get { tabState.fullRemoteDirectory }
        set { if tabState.fullRemoteDirectory != newValue { tabState.fullRemoteDirectory = newValue } }
    }

    var compactDirectoryLabel: String {
        if !remoteDirectory.isEmpty { return remoteDirectory }
        if !fullRemoteDirectory.isEmpty {
            return TerminalSessionPresentation.shortenDirectory(fullRemoteDirectory, username: server.username)
        }
        return ""
    }

    var bellActive: Bool {
        get { tabState.bellActive }
        set { if tabState.bellActive != newValue { tabState.bellActive = newValue } }
    }

    var activeCommand: String {
        get { tabState.activeCommand }
        set { if tabState.activeCommand != newValue { tabState.activeCommand = newValue } }
    }

    var inAlternateScreen: Bool {
        get { tabState.inAlternateScreen }
        set { if tabState.inAlternateScreen != newValue { tabState.inAlternateScreen = newValue } }
    }

    var hasUnreadOutput: Bool {
        get { tabState.hasUnreadOutput }
        set { if tabState.hasUnreadOutput != newValue { tabState.hasUnreadOutput = newValue } }
    }

    var hasCompletedUnreadTask: Bool {
        get { tabState.hasCompletedUnreadTask }
        set { if tabState.hasCompletedUnreadTask != newValue { tabState.hasCompletedUnreadTask = newValue } }
    }

    // MARK: - Core State Projections (Single Owner: TerminalSessionCore)

    var sessionState: TerminalSessionState? { core?.state }
    var hostedPTYSessionID: String? { core?.hostedPTYSessionID }
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { core?.currentAttachmentIdentity }
    var writeTarget: TerminalWriteTarget? { core?.writeTarget }
    var isRequestingControl: Bool { core?.isRequestingControl == true }
    var isAwaitingDeferredAttach: Bool { core?.isAwaitingDeferredAttach == true }
    var isHistoryOnly: Bool { core?.isHistoryOnly == true || (attachmentTrigger == .request && isAwaitingDeferredAttach) }
    var controllerDeviceName: String? { core?.state.controllerDeviceName }
    var checkpointStatus: TerminalCheckpointStatus {
        core?.state.checkpoint ?? TerminalCheckpointStatus(eligibility: .disabled)
    }
    var queuedInputBytes: Int { core?.state.pendingInputBytes ?? 0 }
    var inputNotice: TerminalInputNotice? { core?.state.inputNotice }
    var restoreGap: Bool { core?.state.restoreGap == true }
    var shellReplacedNotice: Bool { core?.state.shellReplacedNotice == true }
    var detectedLocalhostPort: Int? { core?.state.detectedLocalhostPort }

    var isLiveAttached: Bool {
        guard !isDemo, let state = core?.state, !state.isHistoryOnly, case .attached = state.link else {
            return false
        }
        return true
    }

    var isControllerAttached: Bool {
        guard isLiveAttached else { return false }
        return core?.state.controlState?.role == .controller
    }

    var isTerminateSharedGuestAvailable: Bool {
        onTerminateSharedGuest != nil && (canTerminateSharedGuest?() ?? true)
    }

    var isObserverReadOnly: Bool {
        guard !isDemo, let state = core?.state, !state.isHistoryOnly, case .attached = state.link else {
            return false
        }
        return state.controlState?.role == .observer && !state.canWrite
    }

    /// Authoritative remote PTY grid dimensions when live-attached.
    var remoteGridSize: TerminalSize? {
        guard !isDemo, let state = core?.state, !state.isHistoryOnly, case .attached = state.link else {
            return nil
        }
        return state.gridSize
    }

    /// Current local macOS viewport cell capacity (single `@Observable` owner on `MacTerminalHostBinding`).
    var localViewportCapacity: TerminalSize {
        host.localViewportSize
    }

    /// Single-owner stateless synchronous viewport fit projection (replaces duplicated mismatch booleans).
    var viewportFit: ViewportFit {
        host.viewportFit
    }

    var connectionRoute: AirTTYRoute? {
        if let route = sessionSnapshot?.route { return route }
        if case .attached(let info) = core?.state.link { return info.route }
        return nil
    }

    var connectionLifecycle: AirTTYSessionState? { sessionSnapshot?.state }

    var latencyMilliseconds: Int? {
        guard let route = connectionRoute, route.hasKnownRTT else { return nil }
        return route.rttMs
    }

    var meshRouteKind: AirTTYRouteKind? {
        switch connectionRoute?.kind {
        case .lan, .meshDirect, .meshRelay: connectionRoute?.kind
        default: nil
        }
    }

    var reconnectStartedAt: ContinuousClock.Instant? { linkChrome.reconnectStartedAt }
    var reconnectWaitDuration: Duration? { reconnectStartedAt.map { $0.duration(to: .now) } }

    var recoveryNotice: AirTTYConnectionStatus? {
        let queueFull: Bool
        if case .queueFull = inputNotice { queueFull = true } else { queueFull = false }
        if status == .daemonRestarting {
            return .serviceRestarting(queuedBytes: queuedInputBytes, queueFull: queueFull)
        }
        if let reconnectWaitDuration {
            return .reconnecting(
                queuedBytes: queuedInputBytes,
                queueFull: queueFull,
                elapsedSeconds: Int(reconnectWaitDuration.components.seconds)
            )
        }
        return nil
    }

    var discardedInputNotice: AirTTYConnectionStatus? {
        if case .discarded = inputNotice { return .inputDiscarded }
        return nil
    }

    // MARK: - Derived Labels & Split Container

    /// The tab holding this pane. A pane that left its tab and is shown on its own opens a new tab.
    var splitContainer: TerminalSplitContainer<SSHTerminalSession> {
        if let existing = owningSplitContainer ?? _splitContainer { return existing }
        let created = TerminalSplitContainer(id: TerminalTabID(), primarySession: self)
        _splitContainer = created
        return created
    }

    /// The identity of the tab holding this pane. Tab-level state (selection, registries,
    /// bot bindings, persisted layout) uses this and never the pane's own `id`.
    var tabID: TerminalTabID { splitContainer.id }

    var isPeerDirect: Bool { server.isPeerSelfHost && server.peerNodeID != nil }

    var routeSource: AirTTYRouteBadgeSource {
        switch status {
        case .idle:
            return .host(sessions: [], isMesh: false, peerRoute: nil)
        case .failed, .ended:
            return .session(.init(state: .closed()))
        case .connecting, .connected, .daemonRestarting, .preview:
            return .session(sessionSnapshot)
        }
    }

    var isRelayFallback: Bool { connectionRoute?.kind == .meshRelay }

    var statusText: String {
        if isHistoryOnly { return "上次画面 · 只读" }
        switch status {
        case .idle: return "尚未连接"
        case .preview: return "DEMO · 仅预览"
        case .connecting: return isAutoReconnecting ? "正在重新连接" : "正在连接"
        case .daemonRestarting: return "连接服务重启中…"
        case .connected: return isObserverReadOnly ? "旁观 · 只读" : "已连接"
        case .ended: return "会话已结束"
        case .failed: return "连接失败"
        }
    }

    var userLabel: String {
        if isPeerDirect { return AppLanguageStore.shared.tr("组网节点") }
        return server.username.isEmpty ? (isDemo ? "deploy" : "SSH 配置") : cleanLabel(server.username)
    }

    var tabServerTitle: String { cleanLabel(server.displayName) }
    var tabActivityState: TabActivityState { tabState.activityState }
}
