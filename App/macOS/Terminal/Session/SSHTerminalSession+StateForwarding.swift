import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHTerminalSession {
    // MARK: - Sub-State Forwarding Accessors

    var status: Status {
        get { tabState.status }
        set {
            let oldValue = tabState.status
            tabState.status = newValue
            if newValue != oldValue {
                TerminalActivityAssertion.shared.setActive(id, active: !isDemo && (newValue == .connecting || newValue == .connected))
                if newValue != .connected && newValue != .preview {
                    resetDirectUpgradeState()
                }
                reconcileActivityTransition()
            }
        }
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

    var historyOffset: Int {
        get { overlayState.historyOffset }
        set { if overlayState.historyOffset != newValue { overlayState.historyOffset = newValue } }
    }

    var hasNewOutput: Bool {
        get { overlayState.hasNewOutput }
        set { if overlayState.hasNewOutput != newValue { overlayState.hasNewOutput = newValue } }
    }

    var canCopy: Bool {
        get { overlayState.canCopy }
        set { if overlayState.canCopy != newValue { overlayState.canCopy = newValue } }
    }

    var allowOSC52Clipboard: Bool {
        get { osc52Policy != .block }
        set {
            let next: TerminalOSC52Policy = newValue ? .allow : .block
            if osc52Policy != next { osc52Policy = next }
            if terminal.osc52Policy != next { terminal.osc52Policy = next }
        }
    }

    var copiedBannerVisible: Bool {
        get { overlayState.copiedBannerVisible }
        set { if overlayState.copiedBannerVisible != newValue { overlayState.copiedBannerVisible = newValue } }
    }

    var directUpgradePhase: DirectUpgradePhase {
        get { overlayState.directUpgradePhase }
        set { if overlayState.directUpgradePhase != newValue { overlayState.directUpgradePhase = newValue } }
    }

    var isAutoReconnecting: Bool {
        get { overlayState.isAutoReconnecting }
        set { if overlayState.isAutoReconnecting != newValue { overlayState.isAutoReconnecting = newValue } }
    }

    var autoReconnectAttempt: Int {
        get { overlayState.autoReconnectAttempt }
        set { if overlayState.autoReconnectAttempt != newValue { overlayState.autoReconnectAttempt = newValue } }
    }

    var pendingMultilinePaste: PendingMultilinePaste? {
        get { overlayState.pendingMultilinePaste }
        set { if overlayState.pendingMultilinePaste != newValue { overlayState.pendingMultilinePaste = newValue } }
    }

    var remoteDirectory: String {
        get { tabState.remoteDirectory }
        set { if tabState.remoteDirectory != newValue { tabState.remoteDirectory = newValue } }
    }

    var fullRemoteDirectory: String {
        get { tabState.fullRemoteDirectory }
        set { if tabState.fullRemoteDirectory != newValue { tabState.fullRemoteDirectory = newValue } }
    }

    var bellActive: Bool {
        get { tabState.bellActive }
        set { if tabState.bellActive != newValue { tabState.bellActive = newValue } }
    }

    var activeCommand: String {
        get { tabState.activeCommand }
        set { if tabState.activeCommand != newValue { tabState.activeCommand = newValue } }
    }

    var isStreamingOutput: Bool {
        get { tabState.isStreamingOutput }
        set {
            activityMachine.isStreamingOutput = newValue
            if tabState.isStreamingOutput != newValue { tabState.isStreamingOutput = newValue }
            publishResolvedActivityState()
        }
    }

    var inAlternateScreen: Bool {
        get { tabState.inAlternateScreen }
        set {
            activityMachine.inAlternateScreen = newValue
            if tabState.inAlternateScreen != newValue { tabState.inAlternateScreen = newValue }
            publishResolvedActivityState()
        }
    }

    var hasUnreadOutput: Bool {
        get { tabState.hasUnreadOutput }
        set { if tabState.hasUnreadOutput != newValue { tabState.hasUnreadOutput = newValue } }
    }

    var hasCompletedUnreadTask: Bool {
        get { tabState.hasCompletedUnreadTask }
        set { if tabState.hasCompletedUnreadTask != newValue { tabState.hasCompletedUnreadTask = newValue } }
    }

    var foregroundMode: ForegroundContextMode {
        get { tabState.foregroundMode }
        set {
            activityMachine.foregroundMode = newValue
            if tabState.foregroundMode != newValue { tabState.foregroundMode = newValue }
            publishResolvedActivityState()
        }
    }

    var oscTitleHint: OSCTitleActivityHint {
        get { tabState.oscTitleHint }
        set {
            activityMachine.oscTitleHint = newValue
            if tabState.oscTitleHint != newValue { tabState.oscTitleHint = newValue }
            publishResolvedActivityState()
        }
    }

    var oscProgressBusy: Bool {
        get { tabState.oscProgressBusy }
        set {
            activityMachine.oscProgressBusy = newValue
            if tabState.oscProgressBusy != newValue { tabState.oscProgressBusy = newValue }
            publishResolvedActivityState()
        }
    }

    var latencyMilliseconds: Int? {
        get { tabState.latencyMilliseconds }
        set { if tabState.latencyMilliseconds != newValue { tabState.latencyMilliseconds = newValue } }
    }

    var meshLinkType: MeshLinkType {
        get { tabState.meshLinkType }
        set {
            if tabState.meshLinkType != newValue {
                tabState.meshLinkType = newValue
                if newValue == .direct, case .fallback = directUpgradePhase {
                    resetDirectUpgradeState()
                }
            }
        }
    }

    // MARK: - Derived Labels & Connection Queries

    var splitContainer: TerminalSplitContainer {
        if let existing = _splitContainer {
            return existing
        }
        let created = TerminalSplitContainer(primarySession: self)
        _splitContainer = created
        return created
    }

    var hasActiveBusyTitleLeaseForTesting: Bool { busyTitleLeaseTask != nil }

    var isPeerDirect: Bool { server.isPeerSelfHost && server.peerNodeID != nil }

    var connectionModeLabel: String {
        if server.peerNodeID != nil {
            return meshLinkType == .relay ? "加密中继" : "加密直连"
        }
        if server.jumpChannelID != nil || connectionDriver.jumpHost != nil {
            return "跳板 SSH"
        }
        return "SSH 直连"
    }

    var isRelayFallback: Bool { server.peerNodeID != nil && meshLinkType == .relay }
    var activeInteractiveConnection: SSHInteractiveConnection? { status == .connected ? connectionDriver.connection : nil }

    var statusText: String {
        switch status {
        case .idle: return "尚未连接"
        case .preview: return "DEMO · 仅预览"
        case .connecting: return "正在连接"
        case .connected: return isPeerDirect ? "直连终端" : "SSH"
        case .ended: return "会话已结束"
        case .failed: return "连接失败"
        }
    }

    var userLabel: String {
        if isPeerDirect { return "组网直连" }
        return server.username.isEmpty ? (isDemo ? "deploy" : "SSH 配置") : cleanLabel(server.username)
    }

    var tabServerTitle: String { cleanLabel(server.displayName) }
    var tabActivityState: TabActivityState { tabState.activityState }

    func setSimulatedLatencyForTesting(_ ms: Int?) { latencyMilliseconds = ms }
    func setSimulatedMeshLinkTypeForTesting(_ linkType: MeshLinkType) { meshLinkType = linkType }
}
