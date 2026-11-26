import AppKit
import Combine
import Observation
import SwiftTerm
import SSHMonCore

/// Owns one interactive shell session, coordinating `SSHShellView`, `TerminalTabState`,
/// `TerminalActivityStateMachine`, `TerminalTitleResolver`, `TerminalDirectoryTracker`, and `TerminalConnectionDriver`.
@MainActor
@Observable
final class SSHTerminalSession: Identifiable, @preconcurrency LocalProcessTerminalViewDelegate {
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
        fileprivate(set) var hasStarted: Bool
        fileprivate(set) var colorTheme: TerminalColorTheme
        fileprivate(set) var metalRendererEnabled: Bool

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
    static let busyTitleLeaseDurationMilliseconds = 15_000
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

    let id: UUID
    let instanceNumber: Int
    let server: ServerDefinition
    let isDemo: Bool
    let terminal: SSHShellView
    let canvasState: CanvasViewState
    let dimensionsState = ViewportDimensionsState()
    let tabState = TerminalTabState()

    private(set) var status: Status {
        get { tabState.status }
        set {
            let oldValue = tabState.status
            tabState.status = newValue
            if newValue != oldValue {
                TerminalActivityAssertion.shared.setActive(id, active: !isDemo && (newValue == .connecting || newValue == .connected))
                reconcileActivityTransition()
            }
        }
    }
    private(set) var message: String {
        get { tabState.message }
        set { if tabState.message != newValue { tabState.message = newValue } }
    }
    private(set) var columns: Int {
        get { dimensionsState.columns }
        set { if dimensionsState.columns != newValue { dimensionsState.columns = newValue } }
    }
    private(set) var rows: Int {
        get { dimensionsState.rows }
        set { if dimensionsState.rows != newValue { dimensionsState.rows = newValue } }
    }
    private(set) var fontSize: CGFloat
    private(set) var historyOffset = 0
    private(set) var hasNewOutput = false
    private(set) var canCopy = false
    private(set) var hasStarted = false {
        didSet {
            if canvasState.hasStarted != hasStarted {
                canvasState.hasStarted = hasStarted
            }
        }
    }
    var inputFocused = false
    var isPinned = true
    private(set) var optionAsMeta = false
    private(set) var confirmMultilinePaste = true
    private(set) var copyOnSelect = true
    private(set) var allowOSC52Clipboard = true
    private(set) var allowMouseReporting = true
    private(set) var allowRightClickMouseReporting = false
    private(set) var autoReconnectEnabled = true
    private(set) var antiIdleEnabled = false
    private(set) var copiedBannerVisible = false
    private(set) var isAutoReconnecting = false
    private(set) var autoReconnectAttempt = 0
    private(set) var pendingMultilinePaste: PendingMultilinePaste?
    private(set) var colorTheme: TerminalColorTheme {
        didSet {
            if canvasState.colorTheme != colorTheme {
                canvasState.colorTheme = colorTheme
            }
        }
    }
    private(set) var metalRendererEnabled: Bool {
        didSet {
            if canvasState.metalRendererEnabled != metalRendererEnabled {
                canvasState.metalRendererEnabled = metalRendererEnabled
            }
        }
    }
    private(set) var fontFamily: String
    private(set) var remoteDirectory: String {
        get { tabState.remoteDirectory }
        set { if tabState.remoteDirectory != newValue { tabState.remoteDirectory = newValue } }
    }
    private(set) var fullRemoteDirectory: String {
        get { tabState.fullRemoteDirectory }
        set { if tabState.fullRemoteDirectory != newValue { tabState.fullRemoteDirectory = newValue } }
    }
    private(set) var bellActive: Bool {
        get { tabState.bellActive }
        set { if tabState.bellActive != newValue { tabState.bellActive = newValue } }
    }
    private(set) var activeCommand: String {
        get { tabState.activeCommand }
        set { if tabState.activeCommand != newValue { tabState.activeCommand = newValue } }
    }
    private(set) var isStreamingOutput: Bool {
        get { tabState.isStreamingOutput }
        set {
            activityMachine.isStreamingOutput = newValue
            if tabState.isStreamingOutput != newValue { tabState.isStreamingOutput = newValue }
        }
    }
    private(set) var inAlternateScreen: Bool {
        get { tabState.inAlternateScreen }
        set {
            activityMachine.inAlternateScreen = newValue
            if tabState.inAlternateScreen != newValue { tabState.inAlternateScreen = newValue }
        }
    }
    private(set) var hasUnreadOutput: Bool {
        get { tabState.hasUnreadOutput }
        set { if tabState.hasUnreadOutput != newValue { tabState.hasUnreadOutput = newValue } }
    }
    private(set) var hasCompletedUnreadTask: Bool {
        get { tabState.hasCompletedUnreadTask }
        set { if tabState.hasCompletedUnreadTask != newValue { tabState.hasCompletedUnreadTask = newValue } }
    }
    private(set) var foregroundMode: ForegroundContextMode {
        get { tabState.foregroundMode }
        set {
            activityMachine.foregroundMode = newValue
            if tabState.foregroundMode != newValue { tabState.foregroundMode = newValue }
        }
    }
    private(set) var oscTitleHint: OSCTitleActivityHint {
        get { tabState.oscTitleHint }
        set {
            activityMachine.oscTitleHint = newValue
            if tabState.oscTitleHint != newValue { tabState.oscTitleHint = newValue }
        }
    }
    private(set) var oscProgressBusy: Bool {
        get { tabState.oscProgressBusy }
        set {
            activityMachine.oscProgressBusy = newValue
            if tabState.oscProgressBusy != newValue { tabState.oscProgressBusy = newValue }
        }
    }
    private(set) var latencyMilliseconds: Int? {
        get { tabState.latencyMilliseconds }
        set { if tabState.latencyMilliseconds != newValue { tabState.latencyMilliseconds = newValue } }
    }
    private(set) var meshLinkType: MeshLinkType {
        get { tabState.meshLinkType }
        set { if tabState.meshLinkType != newValue { tabState.meshLinkType = newValue } }
    }

    @ObservationIgnored private let connectionDriver: TerminalConnectionDriver
    @ObservationIgnored private let presenter: AuthenticationPresenter
    @ObservationIgnored private let storedJumpHost: SSHJumpChannel?
    @ObservationIgnored private let useSavedCredentialsProvider: () -> Bool
    @ObservationIgnored private let netdURLProvider: () -> URL?
    @ObservationIgnored private let meshControlSocketProvider: () -> String?
    @ObservationIgnored private let ensureMeshDaemonReadyProvider: () async -> Bool
    @ObservationIgnored private var _splitContainer: TerminalSplitContainer?
    var splitContainer: TerminalSplitContainer {
        if let existing = _splitContainer {
            return existing
        }
        let created = TerminalSplitContainer(primarySession: self)
        _splitContainer = created
        return created
    }
    @ObservationIgnored private let directoryTracker = TerminalDirectoryTracker()
    @ObservationIgnored private var activityMachine = TerminalActivityStateMachine()

    @ObservationIgnored private(set) var streamQuietTask: Task<Void, Never>?
    @ObservationIgnored private var streamQuietToken = UUID()
    @ObservationIgnored private var busyTitleLeaseTask: Task<Void, Never>?
    var hasActiveBusyTitleLeaseForTesting: Bool { busyTitleLeaseTask != nil }
    @ObservationIgnored private var busyTitleLeaseToken = UUID()
    @ObservationIgnored private var progressTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var progressTimeoutToken = UUID()
    @ObservationIgnored private var bellTask: Task<Void, Never>?
    @ObservationIgnored private var bellToken = UUID()
    @ObservationIgnored private var copiedBannerTask: Task<Void, Never>?
    @ObservationIgnored private var copiedBannerToken = UUID()
    @ObservationIgnored private var autoReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var autoReconnectToken = UUID()
    @ObservationIgnored private var antiIdleTask: Task<Void, Never>?
    @ObservationIgnored private var antiIdleToken = UUID()
    @ObservationIgnored private var userInitiatedStop = false
    @ObservationIgnored private var lastConnectedDirectory: String?
    @ObservationIgnored private var queuedCommandAfterConnect: (command: String, execute: Bool)?
    private static let preferencesDidChangeNotification = Notification.Name("SSHTerminalPreferencesDidChange")
    @ObservationIgnored private var preferencesCancellable: AnyCancellable?
    @ObservationIgnored private var previewShown = false

    @ObservationIgnored var isPresented = false {
        didSet {
            if isPresented {
                if hasUnreadOutput { hasUnreadOutput = false }
                if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
                if !isDemo && status == .connected && latencyMilliseconds == nil {
                    startLatencyMonitoring()
                }
            }
            _splitContainer?.setPresented(isPresented)
        }
    }
    @ObservationIgnored var didConnect: (() -> Void)?
    @ObservationIgnored var onRemoteDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var onHeuristicDirectoryChanged: ((String) -> Void)?
    @ObservationIgnored var shouldLiveSyncDirectory: (() -> Bool)?
    @ObservationIgnored var onTabShortcut: ((TabShortcutAction) -> Void)?
    @ObservationIgnored var onOpenTabInCurrentDirectory: (() -> Void)? {
        didSet {
            terminal.newTabInCurrentDirectoryRequested = onOpenTabInCurrentDirectory
        }
    }
    @ObservationIgnored var onOpenSFTP: (() -> Void)? {
        didSet {
            terminal.openSFTPRequested = onOpenSFTP
        }
    }
    @ObservationIgnored var onUpgradePeerDirect: (() -> Void)? {
        didSet {
            terminal.upgradePeerDirectRequested = onUpgradePeerDirect
        }
    }

    static let maxActiveCommandLength = TerminalTitleResolver.maxActiveCommandLength

    static func installTabShortcutHandler(
        for session: SSHTerminalSession,
        tabsProvider: @escaping () -> [SSHTerminalSession],
        addSameServerTab: @escaping () -> Void,
        openTabInCurrentDirectory: ((UUID) -> Void)? = nil,
        closeTab: @escaping (UUID) -> Void,
        selectTab: @escaping (UUID) -> Void
    ) {
        let sessionID = session.id
        if let openTabInCurrentDirectory {
            session.onOpenTabInCurrentDirectory = {
                openTabInCurrentDirectory(sessionID)
            }
        }
        session.onTabShortcut = { action in
            switch action {
            case .newSameServerTab:
                addSameServerTab()
            case .closeCurrentTab:
                closeTab(sessionID)
            case .stepTab(let delta):
                let list = tabsProvider()
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.id == sessionID }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
            case .selectIndex(let oneBased):
                let list = tabsProvider()
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.splitContainer.markAllRead()
                selectTab(target.id)
            }
        }
    }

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
    var isRelayFallback: Bool {
        server.peerNodeID != nil && meshLinkType == .relay
    }
    var activeInteractiveConnection: SSHInteractiveConnection? {
        status == .connected ? connectionDriver.connection : nil
    }

    init(
        id: UUID = UUID(),
        instanceNumber: Int = 1,
        server: ServerDefinition,
        isDemo: Bool,
        presenter: AuthenticationPresenter,
        jumpHost: SSHJumpChannel? = nil,
        useSavedCredentials: @escaping () -> Bool = { true },
        netdURLProvider: @escaping () -> URL? = { SSHAppSupport.netdURL() },
        meshControlSocketProvider: @escaping () -> String? = { nil },
        ensureMeshDaemonReady: @escaping () async -> Bool = { true }
    ) {
        self.id = id
        self.instanceNumber = max(1, instanceNumber)
        self.server = server
        self.isDemo = isDemo
        self.presenter = presenter
        self.storedJumpHost = jumpHost
        self.useSavedCredentialsProvider = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReadyProvider = ensureMeshDaemonReady
        self.connectionDriver = TerminalConnectionDriver(
            server: server,
            jumpHost: jumpHost,
            presenter: presenter,
            useSavedCredentials: useSavedCredentials,
            netdURLProvider: netdURLProvider,
            meshControlSocketProvider: meshControlSocketProvider,
            ensureMeshDaemonReady: ensureMeshDaemonReady
        )
        let initialFontSize = isDemo ? SSHTerminalAppearance.defaultFontSize : SSHTerminalAppearance.preferredFontSize()
        let initialOptionAsMeta = isDemo ? false : SSHTerminalAppearance.preferredOptionAsMeta()
        let initialConfirmPaste = isDemo ? true : SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let initialCopyOnSelect = isDemo ? true : SSHTerminalAppearance.preferredCopyOnSelect()
        let initialAllowOSC52 = isDemo ? true : SSHTerminalAppearance.preferredAllowOSC52Clipboard()
        let initialAllowMouseReporting = isDemo ? true : SSHTerminalAppearance.preferredAllowMouseReporting()
        let initialRightClickMouseReporting = isDemo ? false : SSHTerminalAppearance.preferredRightClickMouseReporting()
        let initialAutoReconnect = isDemo ? false : SSHTerminalAppearance.preferredAutoReconnect()
        let initialAntiIdle = isDemo ? false : SSHTerminalAppearance.preferredAntiIdleEnabled()
        let initialTheme = isDemo ? .adaptive : SSHTerminalAppearance.preferredTheme()
        let initialMetal = isDemo ? false : Self.preferredMetalRendererEnabled()
        let initialFontFamily = isDemo ? SSHTerminalAppearance.autoFontID : SSHTerminalAppearance.preferredFontFamily()
        fontSize = initialFontSize
        optionAsMeta = initialOptionAsMeta
        confirmMultilinePaste = initialConfirmPaste
        copyOnSelect = initialCopyOnSelect
        allowOSC52Clipboard = initialAllowOSC52
        allowMouseReporting = initialAllowMouseReporting
        allowRightClickMouseReporting = initialRightClickMouseReporting
        autoReconnectEnabled = initialAutoReconnect
        antiIdleEnabled = initialAntiIdle
        colorTheme = initialTheme
        metalRendererEnabled = initialMetal
        canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme, metalRendererEnabled: initialMetal)
        fontFamily = initialFontFamily
        tabState.status = .idle
        if isDemo, server.peerNodeID != nil {
            tabState.meshLinkType = .direct
            tabState.latencyMilliseconds = server.isPeerSelfHost ? 5 : 12
        }
        terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 350))
        terminal.processDelegate = self
        terminal.acceptsShellInput = false
        terminal.optionAsMetaKey = initialOptionAsMeta
        terminal.confirmMultilinePasteEnabled = initialConfirmPaste
        terminal.copyOnSelectEnabled = initialCopyOnSelect
        terminal.allowOSC52ClipboardEnabled = initialAllowOSC52
        terminal.allowMouseReporting = initialAllowMouseReporting
        terminal.allowRightClickMouseReporting = initialRightClickMouseReporting
        terminal.metalRendererEnabled = initialMetal
        SSHTerminalAppearance.apply(
            to: terminal,
            fontSize: initialFontSize,
            fontFamily: initialFontFamily,
            theme: initialTheme,
            isDark: AppAppearanceStore.shared.resolvedIsDark(for: terminal)
        )
        terminal.appearanceChanged = { [weak self] in self?.refreshAppearance() }
        terminal.windowAttachmentChanged = { [weak self] attached in
            if attached { self?.applyMetalRendererPreference() }
        }
        terminal.didBecomeFirstResponder = { [weak self] in
            guard let self else { return }
            self.splitContainer.focus(self.id, makeFirstResponder: false)
        }
        preferencesCancellable = NotificationCenter.default.publisher(for: Self.preferencesDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self, let sender = notification.object as? SSHTerminalSession, self !== sender, !self.isDemo else { return }
                self.syncSharedPreferences()
            }
        terminal.viewportChanged = { [weak self] offset, newOutput in self?.updateViewport(offset: offset, newOutput: newOutput) }
        terminal.selectionDidChange = { [weak self] selected in
            if self?.canCopy != selected { self?.canCopy = selected }
        }
        terminal.fontAdjustment = { [weak self] amount in self?.changeFont(by: amount) }
        terminal.resetFontRequested = { [weak self] in self?.resetFont() }
        terminal.clearRequested = { [weak self] in self?.clearScreen() }
        terminal.toggleOptionAsMetaRequested = { [weak self] in self?.toggleOptionAsMeta() }
        terminal.toggleCopyOnSelectRequested = { [weak self] in self?.toggleCopyOnSelect() }
        terminal.toggleAllowOSC52Requested = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        terminal.toggleAllowMouseReportingRequested = { [weak self] in self?.toggleAllowMouseReporting() }
        terminal.toggleRightClickMouseReportingRequested = { [weak self] in self?.toggleAllowRightClickMouseReporting() }
        terminal.toggleMetalRendererRequested = { [weak self] in self?.toggleMetalRenderer() }
        terminal.resetTerminalStateRequested = { [weak self] in self?.resetTerminalState() }
        terminal.clipboardCopiedFeedback = { [weak self] in self?.flashCopiedBanner() }
        terminal.splitRightRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.split(axis: .horizontal, from: self.id)
        }
        terminal.splitDownRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.split(axis: .vertical, from: self.id)
        }
        terminal.closeSplitPaneRequested = { [weak self] in
            guard let self else { return }
            _ = self.splitContainer.closePane(self.id)
        }
        terminal.focusNextPaneRequested = { [weak self] in self?.splitContainer.focusNextPane() }
        terminal.focusPreviousPaneRequested = { [weak self] in self?.splitContainer.focusPreviousPane() }
        terminal.canSplitProvider = { [weak self] in self?.splitContainer.canSplit ?? true }
        terminal.hasSplitsProvider = { [weak self] in self?.splitContainer.hasSplits ?? false }
        terminal.canReconnectProvider = { [weak self] in
            guard let self else { return false }
            return !self.isDemo
        }
        terminal.newTabRequested = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        terminal.closeTabRequested = { [weak self] in
            guard let self else { return }
            self.closeSplitOrTab(targetSessionID: self.id)
        }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        terminal.selectTabIndexRequested = { [weak self] idx in self?.onTabShortcut?(.selectIndex(idx)) }
        terminal.multilinePasteRequested = { [weak self] text in self?.stageMultilinePaste(text) }
        terminal.reconnectRequested = { [weak self] in
            self?.reconnect()
        }
        terminal.bellTriggered = { [weak self] in self?.triggerBell() }
        terminal.outputActivityReceived = { [weak self] byteCount, altScreen in
            self?.handleOutputActivity(byteCount: byteCount, alternateScreen: altScreen)
        }
        terminal.commandLineSubmitted = { [weak self] echoedRow in
            self?.recordSubmittedCommandLine(echoedRow)
        }
        terminal.isInteractiveCLISessionProvider = { [weak self] in
            guard let self else { return false }
            return self.foregroundMode == .interactiveCLI
                || self.activityMachine.enteredInteractiveCLISession
                || !self.terminal.getTerminal().keyboardEnhancementFlags.isEmpty
                || self.oscTitleHint != .none
        }
        terminal.interruptSent = { [weak self] in
            self?.handleInterruptSent()
        }
        terminal.synchronizedOutputActiveChanged = { [weak self] active in
            self?.handleSynchronizedOutputChanged(active: active)
        }
        terminal.progressReportReceived = { [weak self] report in
            self?.handleProgressReport(report)
        }
        terminal.alternateScreenChanged = { [weak self] isAlt in
            self?.handleAlternateScreenChanged(isAlt)
        }
        terminal.getTerminal().registerOscHandler(code: 1) { [weak self] data in
            let rawTitle = String(decoding: data, as: UTF8.self)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleIconTitleOSC1(rawTitle) }
            } else {
                Task { @MainActor [weak self] in self?.handleIconTitleOSC1(rawTitle) }
            }
        }
        terminal.getTerminal().registerOscHandler(code: 133) { [weak self] data in
            let payload = String(decoding: data, as: UTF8.self)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleSemanticPromptOSC133(payload) }
            } else {
                Task { @MainActor [weak self] in self?.handleSemanticPromptOSC133(payload) }
            }
        }
        if !isDemo {
            terminal.linkStatusSummaryProvider = { [weak self] in
                guard let self, self.status == .connected || self.status == .connecting else { return nil }
                let rtt = self.latencyMilliseconds.map { " · \($0) ms" } ?? ""
                return ("当前链路：\(self.connectionModeLabel)\(rtt)", self.isRelayFallback)
            }
            terminal.connectionMenuAction = { [weak self] in
                guard let self else { return nil }
                if self.status == .connected || self.status == .connecting {
                    return (self.isPeerDirect ? "断开直连终端" : "断开 SSH", { [weak self] in self?.stopSinglePane() })
                } else {
                    return ("重新连接", { [weak self] in self?.start(focusOnConnect: true) })
                }
            }
        }
        terminal.changeScrollback(10_000)
        terminal.getTerminal().setCursorStyle(.blinkBar)
        terminal.setAccessibilityLabel("\(cleanLabel(server.displayName)) 交互终端")
        refreshDimensions()
        _ = self.splitContainer
    }

    deinit {
        let sessionID = id
        Task { @MainActor in
            TerminalActivityAssertion.shared.setActive(sessionID, active: false)
        }
    }

    // MARK: - Presentation & Tab Labels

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

    var tabActivityState: TabActivityState {
        var machine = activityMachine
        machine.foregroundMode = foregroundMode
        machine.oscTitleHint = oscTitleHint
        machine.oscProgressBusy = oscProgressBusy
        machine.isStreamingOutput = isStreamingOutput
        machine.inAlternateScreen = inAlternateScreen
        return machine.resolveActivityState(status: status, hasStarted: hasStarted)
    }

    var tabActivitySubtitle: String {
        TerminalTitleResolver.tabActivitySubtitle(
            status: status,
            hasStarted: hasStarted,
            activityState: tabActivityState,
            activeCommand: activeCommand,
            compactDirectoryLabel: compactDirectoryLabel
        )
    }

    private var compactDirectoryLabel: String {
        let oscDir = tabState.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : tabState.oscPromptDirectory
        let raw = !remoteDirectory.isEmpty ? remoteDirectory : oscDir
        guard !raw.isEmpty else { return "" }
        let effectiveUser = (isDemo && server.username.isEmpty) ? "deploy" : server.username
        return Self.shortenDirectory(raw, username: effectiveUser)
    }

    private func setOSCPromptDirectory(_ next: String) {
        if directoryTracker.oscPromptDirectory != next {
            directoryTracker.oscPromptDirectory = next
        }
        if tabState.oscPromptDirectory != next {
            tabState.oscPromptDirectory = next
        }
    }

    private func isCurrentDirectoryBasename(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return false }
        let lower = trimmed.lowercased()
        let paths = [fullRemoteDirectory, remoteDirectory, directoryTracker.oscPromptDirectory]
        for path in paths where !path.isEmpty && path != "~" && path != "/" {
            let base = (path as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty && base.lowercased() == lower {
                return true
            }
        }
        return false
    }

    var tabInlineContext: String? {
        switch status {
        case .idle, .connecting, .failed, .ended:
            return nil
        case .preview, .connected:
            if !activeCommand.isEmpty { return activeCommand }
            let dir = compactDirectoryLabel
            return (!dir.isEmpty && dir != "~") ? dir : nil
        }
    }

    func tabDisplayLabel(
        ordinal: Int = 1,
        sameServerCount: Int = 1,
        isWorkspaceServer: Bool = true,
        hasMultipleServersInBar: Bool = false
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isConfirmedInteractiveCLI = tabState.enteredInteractiveCLISession
            || activityMachine.enteredInteractiveCLISession
            || !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
            || oscTitleHint != .none
        return TerminalTitleResolver.tabDisplayLabel(
            status: status,
            hasStarted: hasStarted,
            instanceNumber: instanceNumber,
            tabServerTitle: tabServerTitle,
            activeCommand: activeCommand,
            foregroundMode: foregroundMode,
            inAlternateScreen: inAlternateScreen,
            isConfirmedInteractiveCLI: isConfirmedInteractiveCLI,
            compactDirectoryLabel: compactDirectoryLabel,
            ordinal: ordinal,
            sameServerCount: sameServerCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )
    }

    func setSimulatedLatencyForTesting(_ ms: Int?) { latencyMilliseconds = ms }
    func setSimulatedMeshLinkTypeForTesting(_ linkType: MeshLinkType) { meshLinkType = linkType }

    private var ownWorkingDirectoryForNewTab: String? {
        !fullRemoteDirectory.isEmpty
            ? fullRemoteDirectory
            : (!directoryTracker.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : nil)
    }

    var currentWorkingDirectoryForNewTab: String? {
        if let container = _splitContainer,
           let focused = container.focusedSession,
           focused !== self,
           let focusedDir = focused.ownWorkingDirectoryForNewTab,
           !focusedDir.isEmpty {
            return focusedDir
        }
        return ownWorkingDirectoryForNewTab
    }

    // MARK: - Split Panes & Companion Session Factory

    func makeCompanionSplitSession() -> SSHTerminalSession {
        let companion = SSHTerminalSession(
            instanceNumber: instanceNumber,
            server: server,
            isDemo: isDemo,
            presenter: presenter,
            jumpHost: storedJumpHost,
            useSavedCredentials: useSavedCredentialsProvider,
            netdURLProvider: netdURLProvider,
            meshControlSocketProvider: meshControlSocketProvider,
            ensureMeshDaemonReady: ensureMeshDaemonReadyProvider
        )
        if companion.fontSize != fontSize || companion.fontFamily != fontFamily {
            companion.fontSize = fontSize
            companion.fontFamily = fontFamily
            companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        }
        if companion.colorTheme != colorTheme {
            companion.colorTheme = colorTheme
            companion.refreshAppearance()
        }
        if companion.optionAsMeta != optionAsMeta {
            companion.optionAsMeta = optionAsMeta
            companion.terminal.optionAsMetaKey = optionAsMeta
        }
        if companion.confirmMultilinePaste != confirmMultilinePaste {
            companion.confirmMultilinePaste = confirmMultilinePaste
            companion.terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        }
        if companion.copyOnSelect != copyOnSelect {
            companion.copyOnSelect = copyOnSelect
            companion.terminal.copyOnSelectEnabled = copyOnSelect
        }
        if companion.allowOSC52Clipboard != allowOSC52Clipboard {
            companion.allowOSC52Clipboard = allowOSC52Clipboard
            companion.terminal.allowOSC52ClipboardEnabled = allowOSC52Clipboard
        }
        if companion.allowMouseReporting != allowMouseReporting {
            companion.allowMouseReporting = allowMouseReporting
            companion.terminal.allowMouseReporting = allowMouseReporting
        }
        if companion.allowRightClickMouseReporting != allowRightClickMouseReporting {
            companion.allowRightClickMouseReporting = allowRightClickMouseReporting
            companion.terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
        }
        if companion.metalRendererEnabled != metalRendererEnabled {
            companion.metalRendererEnabled = metalRendererEnabled
            companion.terminal.metalRendererEnabled = metalRendererEnabled
        }
        if companion.autoReconnectEnabled != autoReconnectEnabled {
            companion.autoReconnectEnabled = autoReconnectEnabled
        }
        if companion.antiIdleEnabled != antiIdleEnabled {
            companion.antiIdleEnabled = antiIdleEnabled
        }
        companion.refreshDimensions()
        return companion
    }

    func wireCompanionSplitSession(_ companion: SSHTerminalSession) {
        companion.isPresented = isPresented
        companion.terminal.didBecomeFirstResponder = { [weak self, weak companion] in
            guard let self, let companion else { return }
            self.splitContainer.focus(companion.id, makeFirstResponder: false)
        }
        companion.terminal.splitRightRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.split(axis: .horizontal, from: companion.id)
        }
        companion.terminal.splitDownRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.split(axis: .vertical, from: companion.id)
        }
        companion.terminal.closeSplitPaneRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            _ = self.splitContainer.closePane(companion.id)
        }
        companion.terminal.closeTabRequested = { [weak self, weak companion] in
            guard let self, let companion else { return }
            self.closeSplitOrTab(targetSessionID: companion.id)
        }
        companion.terminal.focusNextPaneRequested = { [weak self] in
            self?.splitContainer.focusNextPane()
        }
        companion.terminal.focusPreviousPaneRequested = { [weak self] in
            self?.splitContainer.focusPreviousPane()
        }
        companion.terminal.canSplitProvider = { [weak self] in
            self?.splitContainer.canSplit ?? false
        }
        companion.terminal.hasSplitsProvider = { [weak self] in
            self?.splitContainer.hasSplits ?? false
        }
        companion.terminal.newTabRequested = { [weak self] in
            self?.onTabShortcut?(.newSameServerTab)
        }
        companion.terminal.switchTabByDeltaRequested = { [weak self] delta in
            self?.onTabShortcut?(.stepTab(delta))
        }
        companion.terminal.selectTabIndexRequested = { [weak self] idx in
            self?.onTabShortcut?(.selectIndex(idx))
        }
        companion.terminal.newTabInCurrentDirectoryRequested = { [weak self, weak companion] in
            guard let self else { return }
            if let companion {
                self.splitContainer.focus(companion.id, makeFirstResponder: false)
            }
            self.onOpenTabInCurrentDirectory?()
        }
        companion.terminal.openSFTPRequested = { [weak self] in
            self?.onOpenSFTP?()
        }
        companion.terminal.upgradePeerDirectRequested = { [weak self] in
            self?.onUpgradePeerDirect?()
        }
        companion.terminal.fontAdjustment = { [weak self, weak companion] amount in
            guard let self else { companion?.changeFont(by: amount); return }
            self.changeFont(by: amount)
        }
        companion.terminal.resetFontRequested = { [weak self, weak companion] in
            guard let self else { companion?.resetFont(); return }
            self.resetFont()
        }
        companion.terminal.toggleOptionAsMetaRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleOptionAsMeta(); return }
            self.toggleOptionAsMeta()
        }
        companion.terminal.toggleCopyOnSelectRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleCopyOnSelect(); return }
            self.toggleCopyOnSelect()
        }
        companion.terminal.toggleAllowOSC52Requested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowOSC52Clipboard(); return }
            self.toggleAllowOSC52Clipboard()
        }
        companion.terminal.toggleAllowMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowMouseReporting(); return }
            self.toggleAllowMouseReporting()
        }
        companion.terminal.toggleRightClickMouseReportingRequested = { [weak self, weak companion] in
            guard let self else { companion?.toggleAllowRightClickMouseReporting(); return }
            self.toggleAllowRightClickMouseReporting()
        }
        companion.terminal.toggleMetalRendererRequested = { [weak self, weak companion] in
            guard let self else {
                companion?.toggleMetalRenderer()
                return
            }
            self.toggleMetalRenderer()
        }
        companion.didConnect = { [weak self] in
            self?.didConnect?()
        }
        companion.onHeuristicDirectoryChanged = { [weak self] dir in
            self?.onHeuristicDirectoryChanged?(dir)
        }
        companion.shouldLiveSyncDirectory = { [weak self, weak companion] in
            guard let self, let companion else { return false }
            return self.splitContainer.focusedSessionID == companion.id && (self.shouldLiveSyncDirectory?() ?? false)
        }
        companion.onRemoteDirectoryChanged = { [weak self, weak companion] path in
            guard let self, let companion else { return }
            let isActivePane = !self.splitContainer.hasSplits
                || self.splitContainer.focusedSessionID == companion.id
                || self.splitContainer.displaySession.id == companion.id
            if isActivePane {
                self.onRemoteDirectoryChanged?(path)
            }
        }
    }

    @discardableResult
    func splitRight() -> SSHTerminalSession? {
        splitContainer.split(axis: .horizontal)
    }

    @discardableResult
    func splitDown() -> SSHTerminalSession? {
        splitContainer.split(axis: .vertical)
    }

    func closeSplitOrTab(targetSessionID: UUID? = nil) {
        let paneID = targetSessionID ?? splitContainer.focusedSessionID
        if splitContainer.closePane(paneID) {
            return
        }
        onTabShortcut?(.closeCurrentTab)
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

    // MARK: - Connection & Viewport Lifecycle

    func prepareViewport(windowSize: CGSize, monitorWidth: CGFloat, sftpWidth: CGFloat = 0) {
        guard _splitContainer?.hasSplits != true else { return }
        let monitorDivider: CGFloat = monitorWidth > 0.5 ? 1 : 0
        let sftpDivider: CGFloat = sftpWidth > 0.5 ? 1 : 0
        let paneWidth = windowSize.width - monitorWidth - sftpWidth - monitorDivider - sftpDivider
        let targetWidth = max(200, floor(paneWidth - 24))
        let targetHeight = max(80, floor(windowSize.height - 72))
        let targetFrame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        if terminal.frame.size != targetFrame.size {
            terminal.frame = targetFrame
            refreshDimensions()
        }
        let display = splitContainer.displaySession
        if display !== self, display.terminal.superview == nil, display.terminal.frame.size != targetFrame.size {
            display.terminal.frame = targetFrame
            display.refreshDimensions()
        }
    }

    private func syncViewportBeforeProcessStart() {
        if !terminal.geometrySuspended {
            terminal.window?.contentView?.layoutSubtreeIfNeeded()
        }
        refreshDimensions()
    }

    func activate(in window: NSWindow, focus: Bool = false) {
        hasStarted = true
        if focus && isPresented && window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isPresented, window.isVisible else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            let activePanes = self.splitContainer.panes
            for pane in activePanes {
                pane.applyMetalRendererPreference()
                pane.refreshDimensions()
                if pane.isDemo {
                    pane.showPreview()
                } else {
                    if pane.status == .connected { pane.didConnect?() }
                    pane.start(focusOnConnect: false)
                }
            }
            let targetPane = self.splitContainer.activeSession(fallback: self)
            if focus && (targetPane.isDemo || targetPane.status == .connected || targetPane.terminal.window === window) {
                window.makeFirstResponder(targetPane.terminal)
            }
        }
    }

    func reconnect() {
        guard !isDemo else { return }
        if status == .connected || status == .connecting {
            stopInternal(userInitiated: false, clearAutoReconnectState: true)
        }
        start(focusOnConnect: true)
    }

    func start(focusOnConnect: Bool = false) {
        startInternal(focusOnConnect: focusOnConnect, allowsAuthenticationInteraction: true, fromAutoReconnect: false)
    }

    private func startInternal(
        focusOnConnect: Bool,
        allowsAuthenticationInteraction: Bool,
        fromAutoReconnect: Bool
    ) {
        guard !isDemo, status != .connecting, status != .connected else { return }
        let wasEndedOrFailed = (status == .ended || status == .failed)
        let preservedPromptDir = (queuedCommandAfterConnect != nil) ? directoryTracker.oscPromptDirectory : ""
        let preservedLastDir = lastConnectedDirectory
        let priorAutoReconnectAttempt = autoReconnectAttempt
        stopInternal(userInitiated: false, clearAutoReconnectState: !fromAutoReconnect)
        userInitiatedStop = false
        lastConnectedDirectory = preservedLastDir
        if fromAutoReconnect {
            isAutoReconnecting = true
            autoReconnectAttempt = priorAutoReconnectAttempt
        }
        hasStarted = true
        remoteDirectory = ""
        fullRemoteDirectory = ""
        setOSCPromptDirectory(preservedPromptDir)
        activeCommand = ""
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        status = .connecting
        message = ""
        terminal.acceptsShellInput = false
        if wasEndedOrFailed {
            let reconnectLabel = fromAutoReconnect ? "正在自动重连" : "正在重新连接"
            terminal.feed(text: "\r\n\u{1b}[90m─── \(reconnectLabel) \(cleanLabel(server.displayName)) ───\u{1b}[0m\r\n")
        }
        connectionDriver.startConnection(
            terminal: terminal,
            focusOnConnect: isPresented && focusOnConnect,
            allowsAuthenticationInteraction: allowsAuthenticationInteraction,
            syncViewportBeforeStart: { [weak self] in self?.syncViewportBeforeProcessStart() },
            onConnected: { [weak self] credentialWarning in
                guard let self else { return }
                self.cancelAutoReconnectState()
                self.status = .connected
                self.terminal.acceptsShellInput = true
                self.startLatencyMonitoring()
                self.startAntiIdleIfNeeded()
                self.didConnect?()
                self.flushQueuedCommandIfNeeded()
                self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
                if credentialWarning {
                    self.message = "已连接；凭据未能保存到钥匙串。"
                }
            },
            onFailed: { [weak self] cleanedMessage in
                guard let self else { return }
                self.stopAntiIdle()
                self.latencyMilliseconds = nil
                self.meshLinkType = .disconnected
                self.status = .failed
                self.message = cleanedMessage
                self.terminal.feed(text: "\r\n\u{1b}[38;5;180m\(cleanedMessage.replacingOccurrences(of: "\n", with: "\r\n"))\u{1b}[0m\r\n")
                if fromAutoReconnect {
                    if Self.shouldAbortAutoReconnect(for: cleanedMessage) {
                        self.cancelAutoReconnectState()
                    } else {
                        self.scheduleAutoReconnect(nextAttempt: self.autoReconnectAttempt + 1)
                    }
                }
            }
        )
    }

    /// Stops only this single pane's SSH/PTY process without tearing down sibling split panes.
    func stopSinglePane() {
        stopInternal(userInitiated: true, clearAutoReconnectState: true)
    }

    func stop() {
        _splitContainer?.stopAllCompanionsAndReset()
        stopInternal(userInitiated: true, clearAutoReconnectState: true)
    }

    private func stopInternal(userInitiated: Bool, clearAutoReconnectState: Bool) {
        if userInitiated {
            userInitiatedStop = true
        }
        if clearAutoReconnectState {
            cancelAutoReconnectState()
        }
        stopAntiIdle()
        cancelActivityTimers()
        bellToken = UUID(); bellTask?.cancel(); bellTask = nil
        copiedBannerToken = UUID(); copiedBannerTask?.cancel(); copiedBannerTask = nil
        if copiedBannerVisible { copiedBannerVisible = false }
        directoryTracker.resetForStop()
        if !tabState.oscPromptDirectory.isEmpty { tabState.oscPromptDirectory = "" }
        if bellActive { bellActive = false }
        remoteDirectory = ""
        fullRemoteDirectory = ""
        activeCommand = ""
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        meshLinkType = .disconnected
        if !isDemo { latencyMilliseconds = nil }
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        pendingMultilinePaste = nil
        terminal.cancelPendingResizeWork()
        connectionDriver.cancelAll(terminateTerminal: terminal)
        if !isDemo { status = hasStarted ? .ended : .idle }
        reconcileActivityTransition()
    }

    func cancelAutoReconnect() {
        userInitiatedStop = true
        cancelAutoReconnectState()
    }

    private func cancelAutoReconnectState() {
        autoReconnectToken = UUID()
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        if isAutoReconnecting { isAutoReconnecting = false }
        if autoReconnectAttempt != 0 { autoReconnectAttempt = 0 }
    }

    func triggerAutoReconnectIfNeeded() {
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.triggerAutoReconnectIfNeeded()
            }
        }
        guard !isDemo, autoReconnectEnabled, !userInitiatedStop, hasStarted, status == .failed else { return }
        guard !Self.shouldAbortAutoReconnect(for: message) else { return }
        scheduleAutoReconnect(nextAttempt: 1, immediate: true)
    }

    private static let autoReconnectDelaysSeconds = [2, 4, 8, 15, 30]

    private func scheduleAutoReconnect(nextAttempt: Int = 1, immediate: Bool = false) {
        guard !isDemo, autoReconnectEnabled, !userInitiatedStop else { return }
        guard nextAttempt <= Self.autoReconnectDelaysSeconds.count else {
            cancelAutoReconnectState()
            return
        }
        autoReconnectTask?.cancel()
        let token = UUID()
        autoReconnectToken = token
        isAutoReconnecting = true
        autoReconnectAttempt = nextAttempt
        let delaySec = immediate ? 0 : Self.autoReconnectDelaysSeconds[nextAttempt - 1]
        autoReconnectTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.autoReconnectToken == token {
                    self.autoReconnectTask = nil
                }
            }
            if delaySec > 0 {
                do { try await Task.sleep(for: .seconds(delaySec)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.autoReconnectToken == token else { return }
            guard self.autoReconnectEnabled, !self.userInitiatedStop, self.status == .failed || self.status == .ended else {
                self.cancelAutoReconnectState()
                return
            }
            if self.queuedCommandAfterConnect == nil,
               let dir = self.lastConnectedDirectory,
               !dir.isEmpty, dir != "~",
               let cdCmd = Self.buildInitialDirectoryCommand(dir) {
                self.queuedCommandAfterConnect = (cdCmd, true)
            }
            self.startInternal(focusOnConnect: false, allowsAuthenticationInteraction: false, fromAutoReconnect: true)
        }
    }

    private static func shouldAbortAutoReconnect(for errorMessage: String) -> Bool {
        let lower = errorMessage.lowercased()
        let fatalKeywords = [
            "permission denied", "authentication", "password", "passphrase",
            "host key", "known_hosts", "fingerprint", "publickey",
            "密码", "口令", "认证", "身份验证", "主机密钥", "指纹", "已取消", "配置无效", "拒绝访问"
        ]
        return fatalKeywords.contains { lower.contains($0) }
    }

    private func startAntiIdleIfNeeded() {
        stopAntiIdle()
        guard !isDemo, antiIdleEnabled, status == .connected else { return }
        let token = UUID()
        antiIdleToken = token
        antiIdleTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.antiIdleToken == token { self.antiIdleTask = nil }
            }
            while let self, !Task.isCancelled, self.antiIdleToken == token, self.antiIdleEnabled, self.status == .connected {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard !Task.isCancelled, self.antiIdleToken == token, self.antiIdleEnabled, self.status == .connected else { return }
                guard self.terminal.acceptsShellInput, !self.terminal.isAlternateScreen, !self.isStreamingOutput else { continue }
                let idleEnough = self.terminal.lastUserTypingAt.map { ContinuousClock.now - $0 >= .seconds(55) } ?? true
                if idleEnough {
                    self.terminal.send(source: self.terminal, data: [0x00][...])
                }
            }
        }
    }

    private func stopAntiIdle() {
        antiIdleToken = UUID()
        antiIdleTask?.cancel()
        antiIdleTask = nil
    }

    private func startLatencyMonitoring() {
        guard !isDemo, status == .connected else { return }
        connectionDriver.startLatencyMonitoring(
            isConnected: { [weak self] in self?.status == .connected },
            isPresented: { [weak self] in self?.isPresented == true },
            onMeasured: { [weak self] measured, measuredLinkType in
                guard let self else { return }
                if let measuredLinkType, self.meshLinkType != measuredLinkType {
                    self.meshLinkType = measuredLinkType
                }
                if let measured, self.latencyMilliseconds != measured {
                    self.latencyMilliseconds = measured
                }
            }
        )
    }

    func handleNetworkOrWakeChange() {
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.handleNetworkOrWakeChange()
            }
        }
        guard !isDemo, status == .connected else { return }
        connectionDriver.handleNetworkOrWakeChange(
            terminal: terminal,
            isConnected: { [weak self] in self?.status == .connected },
            onBroken: { [weak self] reason in
                guard let self else { return }
                self.stopAntiIdle()
                if let dir = self.currentWorkingDirectoryForNewTab, !dir.isEmpty {
                    self.lastConnectedDirectory = dir
                }
                self.latencyMilliseconds = nil
                self.meshLinkType = .disconnected
                self.status = .failed
                self.message = reason
                self.remoteDirectory = ""
                self.terminal.feed(text: "\r\n\u{1b}[90m连接已中断。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
                if self.autoReconnectEnabled && !self.userInitiatedStop {
                    self.scheduleAutoReconnect(nextAttempt: 1)
                }
            }
        )
    }

    // MARK: - Input, Paste & Commands

    func toggleOptionAsMeta() {
        optionAsMeta.toggle()
        terminal.optionAsMetaKey = optionAsMeta
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.optionAsMeta != optionAsMeta {
                companion.optionAsMeta = optionAsMeta
                companion.terminal.optionAsMetaKey = optionAsMeta
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredOptionAsMeta(optionAsMeta)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleConfirmMultilinePaste() {
        confirmMultilinePaste.toggle()
        terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        if !confirmMultilinePaste { pendingMultilinePaste = nil }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.confirmMultilinePaste != confirmMultilinePaste {
                companion.confirmMultilinePaste = confirmMultilinePaste
                companion.terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
                if !confirmMultilinePaste { companion.pendingMultilinePaste = nil }
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredConfirmMultilinePaste(confirmMultilinePaste)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleCopyOnSelect() {
        copyOnSelect.toggle()
        terminal.copyOnSelectEnabled = copyOnSelect
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.copyOnSelect != copyOnSelect {
                companion.copyOnSelect = copyOnSelect
                companion.terminal.copyOnSelectEnabled = copyOnSelect
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredCopyOnSelect(copyOnSelect)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAllowOSC52Clipboard() {
        allowOSC52Clipboard.toggle()
        terminal.allowOSC52ClipboardEnabled = allowOSC52Clipboard
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.allowOSC52Clipboard != allowOSC52Clipboard {
                companion.allowOSC52Clipboard = allowOSC52Clipboard
                companion.terminal.allowOSC52ClipboardEnabled = allowOSC52Clipboard
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredAllowOSC52Clipboard(allowOSC52Clipboard)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAllowMouseReporting() {
        allowMouseReporting.toggle()
        terminal.allowMouseReporting = allowMouseReporting
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.allowMouseReporting != allowMouseReporting {
                companion.allowMouseReporting = allowMouseReporting
                companion.terminal.allowMouseReporting = allowMouseReporting
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredAllowMouseReporting(allowMouseReporting)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAllowRightClickMouseReporting() {
        allowRightClickMouseReporting.toggle()
        terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.allowRightClickMouseReporting != allowRightClickMouseReporting {
                companion.allowRightClickMouseReporting = allowRightClickMouseReporting
                companion.terminal.allowRightClickMouseReporting = allowRightClickMouseReporting
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredRightClickMouseReporting(allowRightClickMouseReporting)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func resetTerminalState() {
        terminal.resetLocalTerminalState()
        terminal.window?.makeFirstResponder(terminal)
    }

    func toggleAutoReconnect() {
        autoReconnectEnabled.toggle()
        if !autoReconnectEnabled {
            cancelAutoReconnectState()
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.autoReconnectEnabled != autoReconnectEnabled {
                companion.autoReconnectEnabled = autoReconnectEnabled
                if !autoReconnectEnabled {
                    companion.cancelAutoReconnectState()
                }
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredAutoReconnect(autoReconnectEnabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleAntiIdle() {
        antiIdleEnabled.toggle()
        if antiIdleEnabled {
            startAntiIdleIfNeeded()
        } else {
            stopAntiIdle()
        }
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.antiIdleEnabled != antiIdleEnabled {
                companion.antiIdleEnabled = antiIdleEnabled
                if antiIdleEnabled {
                    companion.startAntiIdleIfNeeded()
                } else {
                    companion.stopAntiIdle()
                }
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredAntiIdleEnabled(antiIdleEnabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    private func flashCopiedBanner() {
        copiedBannerTask?.cancel()
        if !copiedBannerVisible { copiedBannerVisible = true }
        let token = UUID()
        copiedBannerToken = token
        copiedBannerTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.copiedBannerToken == token { self.copiedBannerTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
            guard let self, !Task.isCancelled, self.copiedBannerToken == token else { return }
            if self.copiedBannerVisible { self.copiedBannerVisible = false }
        }
    }

    func stageMultilinePaste(_ text: String) {
        guard !text.isEmpty else { return }
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let count = max(1, nonEmpty.count)
        let preview = nonEmpty.prefix(2).joined(separator: "  ↵  ")
        pendingMultilinePaste = PendingMultilinePaste(
            text: text,
            lineCount: count,
            preview: String(cleanLabel(preview).prefix(120))
        )
    }

    func confirmPendingMultilinePaste(disableFuturePrompts: Bool = false) {
        guard let staged = pendingMultilinePaste else { return }
        pendingMultilinePaste = nil
        if disableFuturePrompts && confirmMultilinePaste {
            confirmMultilinePaste = false
            terminal.confirmMultilinePasteEnabled = false
            if let companions = _splitContainer?.companions {
                for companion in companions where companion.confirmMultilinePaste {
                    companion.confirmMultilinePaste = false
                    companion.terminal.confirmMultilinePasteEnabled = false
                    companion.pendingMultilinePaste = nil
                }
            }
            if !isDemo {
                SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false)
                NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
            }
        }
        terminal.sendPasteTextDirectly(staged.text)
    }

    func cancelPendingMultilinePaste() {
        pendingMultilinePaste = nil
        terminal.window?.makeFirstResponder(terminal)
    }

    func sendShellCommand(_ rawCommand: String, execute: Bool = true) {
        let sanitized = String(rawCommand.unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\0" })
        guard !sanitized.isEmpty else { return }
        if isDemo {
            showPreview()
            recordSubmittedCommandLine("deploy@\(cleanLabel(server.displayName)):~$ \(sanitized)")
            terminal.feed(text: "\(sanitized)\r\n")
            return
        }
        if status == .connected && terminal.acceptsShellInput {
            let payload = execute ? "\(sanitized)\r" : sanitized
            if execute { recordSubmittedCommandLine("$ \(sanitized)") }
            terminal.send(source: terminal, data: Array(payload.utf8)[...])
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (sanitized, execute)
            if status != .connecting { start(focusOnConnect: true) }
        }
    }

    private func flushQueuedCommandIfNeeded() {
        guard let pending = queuedCommandAfterConnect else { return }
        queuedCommandAfterConnect = nil
        let cmd = pending.command
        let exec = pending.execute
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, self.status == .connected, self.terminal.acceptsShellInput else { return }
            let payload = exec ? "\(cmd)\r" : cmd
            if exec { self.recordSubmittedCommandLine("$ \(cmd)") }
            self.terminal.send(source: self.terminal, data: Array(payload.utf8)[...])
            self.terminal.window?.makeFirstResponder(self.terminal)
        }
    }

    // MARK: - Activity, OSC & Prompt Coordination

    private func syncActivityMachineToTabState() {
        if tabState.foregroundMode != activityMachine.foregroundMode {
            tabState.foregroundMode = activityMachine.foregroundMode
        }
        if tabState.oscTitleHint != activityMachine.oscTitleHint {
            tabState.oscTitleHint = activityMachine.oscTitleHint
        }
        if tabState.oscProgressBusy != activityMachine.oscProgressBusy {
            tabState.oscProgressBusy = activityMachine.oscProgressBusy
        }
        if tabState.isStreamingOutput != activityMachine.isStreamingOutput {
            tabState.isStreamingOutput = activityMachine.isStreamingOutput
        }
        if tabState.inAlternateScreen != activityMachine.inAlternateScreen {
            tabState.inAlternateScreen = activityMachine.inAlternateScreen
        }
        if tabState.enteredInteractiveCLISession != activityMachine.enteredInteractiveCLISession {
            tabState.enteredInteractiveCLISession = activityMachine.enteredInteractiveCLISession
        }
    }

    private func cancelActivityTimers() {
        busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
        progressTimeoutToken = UUID(); progressTimeoutTask?.cancel(); progressTimeoutTask = nil
        streamQuietToken = UUID(); streamQuietTask?.cancel(); streamQuietTask = nil
    }

    private func triggerBell() {
        if !isPresented && !hasUnreadOutput { hasUnreadOutput = true }
        bellTask?.cancel()
        if !bellActive { bellActive = true }
        let token = UUID()
        bellToken = token
        bellTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.bellToken == token { self.bellTask = nil }
            }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard let self, !Task.isCancelled, self.bellToken == token else { return }
            self.bellActive = false
        }
    }

    func markRead() {
        if hasUnreadOutput { hasUnreadOutput = false }
        if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
    }

    private func reconcileActivityTransition(explicitIdleAfterBusy: Bool = false) {
        syncActivityMachineToTabState()
        let completedUnread = activityMachine.reconcileTransition(
            status: status,
            hasStarted: hasStarted,
            isPresented: isPresented,
            explicitIdleAfterBusy: explicitIdleAfterBusy
        )
        if completedUnread && !hasCompletedUnreadTask {
            hasCompletedUnreadTask = true
        }
    }

    private func resetToShellPrompt() {
        cancelActivityTimers()
        activityMachine.resetToShellPrompt()
        syncActivityMachineToTabState()
        if !activeCommand.isEmpty { activeCommand = "" }
        reconcileActivityTransition()
    }

    private func handleSynchronizedOutputChanged(active: Bool) {
        if activityMachine.handleSynchronizedOutputChanged(active: active, isAlternateScreen: terminal.isAlternateScreen) {
            reconcileActivityTransition()
        }
    }

    private func handleProgressReport(_ report: Terminal.ProgressReport) {
        progressTimeoutToken = UUID()
        progressTimeoutTask?.cancel()
        progressTimeoutTask = nil
        switch report.state {
        case .set, .indeterminate:
            oscProgressBusy = true
            activityMachine.sawExplicitBusySignalDuringRun = true
            let token = UUID()
            progressTimeoutToken = token
            progressTimeoutTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.progressTimeoutToken == token { self.progressTimeoutTask = nil }
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, !Task.isCancelled, self.progressTimeoutToken == token else { return }
                if self.oscProgressBusy {
                    self.oscProgressBusy = false
                    self.reconcileActivityTransition()
                }
            }
            reconcileActivityTransition()
        case .remove, .pause, .error:
            let wasBusy = oscProgressBusy
            if oscProgressBusy { oscProgressBusy = false }
            reconcileActivityTransition(explicitIdleAfterBusy: wasBusy && report.state == .remove)
        }
    }

    private func handleAlternateScreenChanged(_ alternateScreen: Bool) {
        let hasKittyFlags = !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
        guard activityMachine.handleAlternateScreenChanged(alternateScreen, hasKittyFlags: hasKittyFlags) else { return }
        if !alternateScreen {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            if !activeCommand.isEmpty { activeCommand = "" }
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 180)
        }
        reconcileActivityTransition()
    }

    private func handleSemanticPromptOSC133(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = trimmed.first else { return }
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
        guard !nowAlt else { return }
        switch kind {
        case "A", "a", "B", "b", "D", "d":
            resetToShellPrompt()
            if (kind == "A" || kind == "a" || kind == "D" || kind == "d"),
               shouldLiveSyncDirectory?() == true {
                schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 60)
            }
        case "C", "c":
            if foregroundMode == .shellPrompt {
                foregroundMode = .batchCommand
                reconcileActivityTransition()
            }
        default:
            break
        }
    }

    private func handleOutputActivity(byteCount: Int, alternateScreen: Bool) {
        if inAlternateScreen != alternateScreen {
            handleAlternateScreenChanged(alternateScreen)
        }
        if !isPresented && hasStarted && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        let term = terminal.getTerminal()
        let burst = activityMachine.evaluateOutputBurst(
            byteCount: byteCount,
            alternateScreen: alternateScreen,
            hasKittyFlags: !term.keyboardEnhancementFlags.isEmpty,
            lastUserTypingAt: terminal.lastUserTypingAt
        )
        if burst.modeChangedBeforeEchoCheck || burst.streamingActivated {
            reconcileActivityTransition()
        } else {
            syncActivityMachineToTabState()
        }
        guard !burst.ignoredKeystrokeEcho, burst.shouldMonitorQuiet, streamQuietTask == nil else { return }

        let token = UUID()
        streamQuietToken = token
        streamQuietTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.streamQuietToken == token {
                    self.streamQuietTask = nil
                }
            }
            while let self, !Task.isCancelled, self.streamQuietToken == token {
                let quietDeadline = self.activityMachine.lastOutputActivityAt + self.activityMachine.quietWindowDuration
                let now = ContinuousClock.now
                if now >= quietDeadline { break }
                do { try await Task.sleep(for: quietDeadline - now) } catch { return }
            }
            guard let self, !Task.isCancelled, self.streamQuietToken == token else { return }
            if self.isStreamingOutput { self.isStreamingOutput = false }
            let nowAlt = self.terminal.isAlternateScreen
            if self.inAlternateScreen != nowAlt { self.inAlternateScreen = nowAlt }
            let currentTerm = self.terminal.getTerminal()
            let tuiModesOff = currentTerm.keyboardEnhancementFlags.isEmpty
                && !self.terminal.isCursorHidden
                && currentTerm.mouseMode == .off
                && self.oscTitleHint == .none
            if !nowAlt, tuiModesOff, self.looksLikeIdlePromptBeforeCursor() {
                let shouldResetToShell = (self.foregroundMode != .interactiveCLI)
                    || TerminalDirectoryTracker.looksLikeShellPromptReturnBeforeCursor(in: self.terminal)
                if shouldResetToShell {
                    self.foregroundMode = .shellPrompt
                    if !self.activeCommand.isEmpty { self.activeCommand = "" }
                    self.activityMachine.hasExplicitConversationTitle = false
                    self.activityMachine.enteredInteractiveCLISession = false
                    if self.shouldLiveSyncDirectory?() == true {
                        self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 40)
                    }
                }
            }
            self.reconcileActivityTransition()
        }
    }

    private func handleInterruptSent() {
        guard !terminal.isAlternateScreen else { return }
        if foregroundMode == .interactiveCLI {
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            activityMachine.handleInterruptInInteractiveCLI()
            reconcileActivityTransition()
        } else {
            resetToShellPrompt()
        }
    }

    func looksLikeIdlePromptBeforeCursor() -> Bool {
        TerminalDirectoryTracker.looksLikeIdlePromptBeforeCursor(in: terminal)
    }

    func recordSubmittedCommandLine(_ echoedRow: String) {
        let isInteractiveSession = (foregroundMode == .interactiveCLI && !terminal.isAlternateScreen)
            || (terminal.isAlternateScreen && (activityMachine.enteredInteractiveCLISession || oscTitleHint != .none))
        if isInteractiveSession {
            activityMachine.lastInteractiveSubmitAt = .now
            activityMachine.lastCommandSubmittedAt = .now
            activityMachine.lastExplicitIdleTitleAt = nil
            let parsed = Self.extractInteractiveCLIPromptTopic(fromEchoedRow: echoedRow)
            if parsed.isSessionReset {
                activityMachine.enteredInteractiveCLISession = true
                activityMachine.hasExplicitConversationTitle = false
                if !activeCommand.isEmpty { activeCommand = "" }
            } else if !activityMachine.hasExplicitConversationTitle, let topic = parsed.topic {
                let shouldAdoptTopic = activeCommand.isEmpty
                    || Self.isGenericInteractiveCLITitle(activeCommand)
                    || (activeCommand.count <= 4 && topic.count > activeCommand.count)
                if shouldAdoptTopic && activeCommand != topic {
                    activeCommand = topic
                }
            }
            reconcileActivityTransition()
            return
        }

        let cdTarget = Self.extractCDTarget(fromEchoedRow: echoedRow)
        if isDemo {
            if let cdTarget { onHeuristicDirectoryChanged?(cdTarget) }
        } else if status == .connected {
            schedulePostCommandDirectorySync(cdTarget: cdTarget, delayMilliseconds: 170)
        }

        guard let extracted = Self.extractCommandSummary(fromEchoedRow: echoedRow) else {
            if !terminal.isAlternateScreen {
                activityMachine.hasExplicitConversationTitle = false
                activityMachine.enteredInteractiveCLISession = false
                if !activeCommand.isEmpty { activeCommand = "" }
                if foregroundMode != .shellPrompt { foregroundMode = .shellPrompt }
                reconcileActivityTransition()
            }
            return
        }
        activityMachine.lastCommandSubmittedAt = .now
        activityMachine.hasExplicitConversationTitle = false
        if activeCommand != extracted { activeCommand = extracted }
        if !terminal.isAlternateScreen {
            let rawCmd = Self.extractCommandAfterPrompt(fromEchoedRow: echoedRow) ?? extracted
            if Self.isInteractiveCLICommand(rawCmd) {
                activityMachine.enteredInteractiveCLISession = true
                foregroundMode = .interactiveCLI
                activityMachine.lastInteractiveSubmitAt = .now
            } else {
                activityMachine.enteredInteractiveCLISession = false
                foregroundMode = .batchCommand
            }
            reconcileActivityTransition()
        }
    }

    private func handleIconTitleOSC1(_ rawTitle: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
            if nowAlt && foregroundMode != .alternateScreen { foregroundMode = .alternateScreen }
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(rawTitle)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let body = TerminalTitleResolver.stripUserAtHostPrefix(cleaned)
        guard !body.isEmpty else { return }
        if TerminalTitleResolver.idleShellNames.contains(body.lowercased()) { return }
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if body.hasPrefix("~") || body.hasPrefix("/") || body.hasPrefix("..") || body.hasPrefix("…") || isWindowsTitlePath {
            return
        }
        // Ignore Oh-My-Zsh / zsh idle OSC 1 bare directory basenames (e.g. `sshmon`) and launcher runtime/version noise (`node`, `2.1.76`).
        if isCurrentDirectoryBasename(body) || TerminalTitleResolver.isRuntimeOrVersionNoise(body) {
            return
        }
        let aiHint = Self.classifyAIOSCTitle(body)
        if aiHint != .none {
            setTerminalTitle(source: terminal, title: body)
            return
        }
        let stripped = Self.stripLeadingCLISpinnerPrefix(body)
        guard !stripped.isEmpty else { return }
        if isCurrentDirectoryBasename(stripped) || TerminalTitleResolver.isRuntimeOrVersionNoise(stripped) {
            return
        }
        activityMachine.lastCommandSubmittedAt = .now
        let isInteractiveCLIContext = foregroundMode == .interactiveCLI
            || activityMachine.enteredInteractiveCLISession
            || Self.isInteractiveCLICommand(stripped)
            || TerminalTitleResolver.isKnownAICLITitle(body)
        if isInteractiveCLIContext {
            if !nowAlt && foregroundMode != .interactiveCLI { foregroundMode = .interactiveCLI }
            applyInteractiveCLITitleCandidate(stripped)
        } else {
            let compact = String(stripped.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact { activeCommand = compact }
        }
        reconcileActivityTransition()
    }

    private func applyInteractiveCLITitleCandidate(_ stripped: String) {
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activityMachine.enteredInteractiveCLISession = true
        if isCurrentDirectoryBasename(trimmed) || TerminalTitleResolver.isRuntimeOrVersionNoise(trimmed) {
            return
        }
        let compact = String(trimmed.prefix(Self.maxActiveCommandLength))
        if !Self.isGenericInteractiveCLITitle(trimmed) {
            activityMachine.hasExplicitConversationTitle = true
            if activeCommand != compact { activeCommand = compact }
        } else if !activityMachine.hasExplicitConversationTitle && (activeCommand.isEmpty || Self.isGenericInteractiveCLITitle(activeCommand)) {
            if activeCommand != compact { activeCommand = compact }
        }
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
            if nowAlt && foregroundMode != .alternateScreen { foregroundMode = .alternateScreen }
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(title)).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            let term = terminal.getTerminal()
            if !nowAlt && term.keyboardEnhancementFlags.isEmpty && !terminal.isCursorHidden && term.mouseMode == .off {
                resetToShellPrompt()
            }
            return
        }

        var body = TerminalTitleResolver.stripUserAtHostPrefix(cleaned)
        guard !body.isEmpty else { return }

        if TerminalTitleResolver.idleShellNames.contains(body.lowercased()) {
            if !nowAlt && terminal.getTerminal().keyboardEnhancementFlags.isEmpty {
                resetToShellPrompt()
            }
            return
        }

        var aiHint = Self.classifyAIOSCTitle(body)
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if aiHint == .none && (body.hasPrefix("~") || body.hasPrefix("/") || isWindowsTitlePath) {
            if let split = TerminalTitleResolver.splitCompositePathAndCommand(body), !split.cmdPart.isEmpty {
                let cmdLower = split.cmdPart.lowercased()
                let cmdIsPath = split.cmdPart.hasPrefix("~") || split.cmdPart.hasPrefix("/") || split.cmdPart.hasPrefix("..") || split.cmdPart.hasPrefix("…")
                let short = String(split.pathPart.prefix(64))
                setOSCPromptDirectory(short)
                if !TerminalTitleResolver.idleShellNames.contains(cmdLower) && !cmdIsPath {
                    if !nowAlt { publishVerifiedDirectory(split.pathPart) }
                    body = split.cmdPart
                    aiHint = Self.classifyAIOSCTitle(body)
                } else {
                    if !nowAlt {
                        publishVerifiedDirectory(split.pathPart)
                        resetToShellIfNotPreserved()
                    }
                    return
                }
            } else {
                let pathPart = body.trimmingCharacters(in: .whitespaces)
                if !pathPart.contains(" -") {
                    let short = String(pathPart.prefix(64))
                    setOSCPromptDirectory(short)
                    if !nowAlt {
                        publishVerifiedDirectory(pathPart)
                        resetToShellIfNotPreserved()
                    }
                    return
                }
            }
        }

        switch aiHint {
        case .idle:
            let hadBusySignal = (oscTitleHint == .busy) || oscProgressBusy || activityMachine.sawExplicitBusySignalDuringRun
            busyTitleLeaseToken = UUID(); busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
            streamQuietToken = UUID(); streamQuietTask?.cancel(); streamQuietTask = nil
            isStreamingOutput = false
            if !nowAlt { foregroundMode = .interactiveCLI }
            oscTitleHint = .idle
            activityMachine.lastExplicitIdleTitleAt = .now
            applyInteractiveCLITitleCandidate(Self.stripLeadingCLISpinnerPrefix(body))
            reconcileActivityTransition(explicitIdleAfterBusy: hadBusySignal)
            return

        case .busy:
            if !nowAlt { foregroundMode = .interactiveCLI }
            oscTitleHint = .busy
            activityMachine.sawExplicitBusySignalDuringRun = true
            busyTitleLeaseTask?.cancel()
            let token = UUID()
            busyTitleLeaseToken = token
            busyTitleLeaseTask = Task { @MainActor [weak self] in
                defer {
                    if let self, self.busyTitleLeaseToken == token { self.busyTitleLeaseTask = nil }
                }
                do { try await Task.sleep(for: .milliseconds(Self.busyTitleLeaseDurationMilliseconds)) } catch { return }
                guard let self, !Task.isCancelled, self.busyTitleLeaseToken == token else { return }
                if self.oscTitleHint == .busy {
                    self.oscTitleHint = .none
                    self.reconcileActivityTransition()
                }
            }
            applyInteractiveCLITitleCandidate(Self.stripLeadingCLISpinnerPrefix(body))
            reconcileActivityTransition()
            return

        case .none:
            break
        }

        let rawBeforeStrip = body
        body = Self.stripLeadingCLISpinnerPrefix(body)
        guard !body.isEmpty else { return }

        let isInteractiveCLIContext = foregroundMode == .interactiveCLI
            || activityMachine.enteredInteractiveCLISession
            || Self.isInteractiveCLICommand(body)
            || TerminalTitleResolver.isKnownAICLITitle(rawBeforeStrip)

        if isInteractiveCLIContext {
            if !nowAlt && (foregroundMode == .shellPrompt || foregroundMode == .batchCommand) {
                foregroundMode = .interactiveCLI
            }
            applyInteractiveCLITitleCandidate(body)
        } else {
            if isCurrentDirectoryBasename(body) || TerminalTitleResolver.isRuntimeOrVersionNoise(body) {
                return
            }
            let compact = String(body.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact { activeCommand = compact }
        }
        reconcileActivityTransition()
    }

    private func resetToShellIfNotPreserved() {
        let term = terminal.getTerminal()
        let justSubmitted = activityMachine.lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false
        let preserveActive = justSubmitted
            || !term.keyboardEnhancementFlags.isEmpty
            || (foregroundMode == .interactiveCLI && (terminal.isCursorHidden || oscTitleHint != .none))
        if !preserveActive {
            resetToShellPrompt()
        }
    }

    // MARK: - Directory Tracking & SFTP Sync

    func queueInitialDirectory(_ directory: String) {
        let cleaned = String(
            SSHOutputSanitizer.clean(directory)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let cmd = Self.buildInitialDirectoryCommand(cleaned)
        if isDemo {
            let short = String(cleanLabel(cleaned).prefix(64))
            setOSCPromptDirectory(short)
            publishVerifiedDirectory(cleaned)
            if previewShown {
                let promptDir = compactDirectoryLabel.isEmpty ? short : compactDirectoryLabel
                terminal.feed(text: "\r\ndeploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m\(promptDir)\u{1b}[0m$ ")
            }
            return
        }
        guard let cmd else {
            setOSCPromptDirectory("~")
            return
        }
        setOSCPromptDirectory(String(cleanLabel(cleaned).prefix(64)))
        if status == .connected && terminal.acceptsShellInput {
            let payload = "\(cmd)\r"
            terminal.send(source: terminal, data: Array(payload.utf8)[...])
            schedulePostCommandDirectorySync(cdTarget: cleaned, delayMilliseconds: 170)
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (cmd, true)
        }
    }

    func recordSyncedDirectoryFromSFTP(_ confirmedPath: String) {
        let cleaned = confirmedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext { remoteDirectory = displayNext }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            directoryTracker.recordDirectorySequenceIncrement()
        }
    }

    private func publishVerifiedDirectory(_ rawPath: String) {
        let cleaned = String(
            SSHOutputSanitizer.clean(rawPath)
                .unicodeScalars
                .filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext { remoteDirectory = displayNext }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            if !fullNext.isEmpty { lastConnectedDirectory = fullNext }
            directoryTracker.recordDirectorySequenceIncrement()
            let canDriveDirectorySync: Bool
            if let container = _splitContainer, container.hasSplits {
                canDriveDirectorySync = container.focusedSessionID == id || container.displaySession.id == id
            } else if let container = _splitContainer {
                canDriveDirectorySync = container.displaySession.id == id
            } else {
                canDriveDirectorySync = true
            }
            if !fullNext.isEmpty && canDriveDirectorySync { onRemoteDirectoryChanged?(fullNext) }
        }
    }

    private func schedulePostCommandDirectorySync(cdTarget: String?, delayMilliseconds: Int) {
        let expectedGen = connectionDriver.generation
        directoryTracker.schedulePostCommandDirectorySync(
            cdTarget: cdTarget,
            delayMilliseconds: delayMilliseconds,
            session: self,
            isStillCurrentGeneration: { [weak self] in self?.connectionDriver.generation == expectedGen },
            activeConnectionProvider: { [weak self] in self?.connectionDriver.connection },
            onPublishVerified: { [weak self] path in self?.publishVerifiedDirectory(path) },
            onHeuristicFallback: { [weak self] target in self?.onHeuristicDirectoryChanged?(target) }
        )
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt { inAlternateScreen = nowAlt }
        if !nowAlt {
            let term = terminal.getTerminal()
            let justSubmittedInteractive = foregroundMode == .interactiveCLI
                && (activityMachine.lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false)
            let preserveInteractiveCLI = foregroundMode == .interactiveCLI
                && (justSubmittedInteractive
                    || !term.keyboardEnhancementFlags.isEmpty
                    || terminal.isCursorHidden
                    || oscTitleHint != .none)
            if !preserveInteractiveCLI {
                resetToShellPrompt()
            }
        }
        if let directory, !directory.isEmpty {
            publishVerifiedDirectory(TerminalDirectoryTracker.parseOSC7Path(directory))
        } else {
            remoteDirectory = ""
            fullRemoteDirectory = ""
        }
    }

    func resolveCurrentRemoteDirectory() async -> String? {
        if let container = _splitContainer {
            let active = container.displaySession
            if active !== self {
                return await active.resolveCurrentRemoteDirectory()
            }
        }
        if isDemo {
            if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
            if !directoryTracker.oscPromptDirectory.isEmpty { return directoryTracker.oscPromptDirectory }
            return "/srv/app"
        }
        if status == .connected, let activeConnection = connectionDriver.connection {
            if let probed = await activeConnection.probeInteractiveDirectory(), !probed.isEmpty {
                publishVerifiedDirectory(probed)
                return probed
            }
        }
        if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
        if let promptPath = TerminalDirectoryTracker.extractCurrentCursorPromptDirectory(from: terminal) {
            publishVerifiedDirectory(promptPath)
            return promptPath
        }
        return !directoryTracker.oscPromptDirectory.isEmpty ? directoryTracker.oscPromptDirectory : nil
    }

    func insertEscapedPath(_ path: String) {
        if let container = _splitContainer {
            let active = container.displaySession
            if active !== self {
                active.insertEscapedPath(path)
                return
            }
        }
        guard status == .connected && terminal.acceptsShellInput else { return }
        let escaped = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' "
        terminal.send(source: terminal, data: Array(escaped.utf8)[...])
        terminal.window?.makeFirstResponder(terminal)
    }

    // MARK: - Demo Preview, Appearance & Delegate

    func showPreview() {
        guard isDemo, !previewShown else { return }
        previewShown = true
        hasStarted = true; status = .preview
        if server.peerNodeID != nil && meshLinkType == .disconnected {
            meshLinkType = .direct
        }
        latencyMilliseconds = isPeerDirect ? 5 : (server.peerNodeID != nil ? 12 : 18)
        if directoryTracker.oscPromptDirectory.isEmpty {
            setOSCPromptDirectory("~")
        }
        let promptDir = compactDirectoryLabel.isEmpty ? "~" : compactDirectoryLabel
        terminal.feed(text: """
        \u{1b}[90mDEMO · 终端外观预览，未连接服务器\u{1b}[0m\r
        \r
        deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m~\u{1b}[0m$ uptime\r
         14:42:08 up 12 days, 3:21, load average: 0.84, 0.72, 0.65\r
        \r
        deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:~$ docker ps\r
        CONTAINER ID   IMAGE         STATUS       NAMES\r
        9e2b6a71c3f0   node:22       Up 3 days    api-server\r
        42c8d6ab09e1   postgres:16   Up 12 days   postgres\r
        7a13b924de08   redis:7       Up 3 days    redis\r
        \r
        deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m\(promptDir)\u{1b}[0m$ 
        """)
    }

    func setMetalRendererEnabled(_ enabled: Bool) {
        if metalRendererEnabled != enabled {
            metalRendererEnabled = enabled
        }
        terminal.metalRendererEnabled = enabled
        applyMetalRendererPreference()
        if let companions = _splitContainer?.companions {
            for companion in companions {
                if companion.metalRendererEnabled != enabled {
                    companion.metalRendererEnabled = enabled
                }
                companion.terminal.metalRendererEnabled = enabled
                companion.applyMetalRendererPreference()
            }
        }
        if !isDemo {
            Self.savePreferredMetalRendererEnabled(enabled)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
    }

    func toggleMetalRenderer() {
        setMetalRendererEnabled(!metalRendererEnabled)
    }

    func applyMetalRendererPreference() {
        terminal.metalRendererEnabled = metalRendererEnabled
        #if canImport(MetalKit)
        if metalRendererEnabled {
            guard terminal.window != nil else { return }
            if isDemo && ApplicationMain.demoMode && CommandLine.arguments.contains("--snapshot") {
                return
            }
            do {
                try terminal.setUseMetal(true)
            } catch {
                try? terminal.setUseMetal(false)
                if message.isEmpty {
                    message = "Metal 硬件渲染不可用，已自动回退 CoreGraphics。"
                }
            }
        } else if terminal.isUsingMetalRenderer {
            do {
                try terminal.setUseMetal(false)
            } catch {
                // Already using CoreGraphics fallback
            }
        }
        #endif
    }

    func changeFont(by amount: CGFloat) {
        let next = min(22, max(10, fontSize + amount))
        guard next != fontSize else { return }
        fontSize = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.fontSize != next {
                companion.fontSize = next
                companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: companion.fontFamily, size: next)
                companion.refreshDimensions()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredFontSize(fontSize)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshDimensions()
    }
    func resetFont() { changeFont(by: SSHTerminalAppearance.defaultFontSize - fontSize) }

    func selectTheme(_ next: TerminalColorTheme) {
        guard colorTheme != next else { return }
        colorTheme = next
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.colorTheme != next {
                companion.colorTheme = next
                companion.refreshAppearance()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredTheme(next)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshAppearance()
    }

    func selectFontFamily(_ next: String) {
        guard fontFamily != next else { return }
        fontFamily = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: next, size: fontSize)
        if let companions = _splitContainer?.companions {
            for companion in companions where companion.fontFamily != next {
                companion.fontFamily = next
                companion.terminal.font = SSHTerminalAppearance.resolvedFont(family: next, size: companion.fontSize)
                companion.refreshDimensions()
            }
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredFontFamily(next)
            NotificationCenter.default.post(name: Self.preferencesDidChangeNotification, object: self)
        }
        refreshDimensions()
    }

    private func syncSharedPreferences() {
        let savedSize = SSHTerminalAppearance.preferredFontSize()
        let savedTheme = SSHTerminalAppearance.preferredTheme()
        let savedFamily = SSHTerminalAppearance.preferredFontFamily()
        let savedMeta = SSHTerminalAppearance.preferredOptionAsMeta()
        let savedConfirmPaste = SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let savedCopyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect()
        let savedAllowOSC52 = SSHTerminalAppearance.preferredAllowOSC52Clipboard()
        let savedAllowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting()
        let savedRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting()
        let savedAutoReconnect = SSHTerminalAppearance.preferredAutoReconnect()
        let savedAntiIdle = SSHTerminalAppearance.preferredAntiIdleEnabled()
        let savedMetal = Self.preferredMetalRendererEnabled()
        var fontChanged = false
        if fontSize != savedSize { fontSize = savedSize; fontChanged = true }
        if fontFamily != savedFamily { fontFamily = savedFamily; fontChanged = true }
        if fontChanged {
            terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
            refreshDimensions()
        }
        if optionAsMeta != savedMeta {
            optionAsMeta = savedMeta
            terminal.optionAsMetaKey = savedMeta
        }
        if confirmMultilinePaste != savedConfirmPaste {
            confirmMultilinePaste = savedConfirmPaste
            terminal.confirmMultilinePasteEnabled = savedConfirmPaste
        }
        if copyOnSelect != savedCopyOnSelect {
            copyOnSelect = savedCopyOnSelect
            terminal.copyOnSelectEnabled = savedCopyOnSelect
        }
        if allowOSC52Clipboard != savedAllowOSC52 {
            allowOSC52Clipboard = savedAllowOSC52
            terminal.allowOSC52ClipboardEnabled = savedAllowOSC52
        }
        if allowMouseReporting != savedAllowMouseReporting {
            allowMouseReporting = savedAllowMouseReporting
            terminal.allowMouseReporting = savedAllowMouseReporting
        }
        if allowRightClickMouseReporting != savedRightClickMouseReporting {
            allowRightClickMouseReporting = savedRightClickMouseReporting
            terminal.allowRightClickMouseReporting = savedRightClickMouseReporting
        }
        if autoReconnectEnabled != savedAutoReconnect {
            autoReconnectEnabled = savedAutoReconnect
            if !savedAutoReconnect { cancelAutoReconnectState() }
        }
        if antiIdleEnabled != savedAntiIdle {
            antiIdleEnabled = savedAntiIdle
            if savedAntiIdle { startAntiIdleIfNeeded() } else { stopAntiIdle() }
        }
        if metalRendererEnabled != savedMetal {
            metalRendererEnabled = savedMetal
            terminal.metalRendererEnabled = savedMetal
            applyMetalRendererPreference()
        }
        if colorTheme != savedTheme {
            colorTheme = savedTheme
            refreshAppearance()
        }
    }

    func copyOutput() { terminal.copy(NSNull()) }
    func findInOutput() { terminal.findInOutput() }
    func returnToLatest() {
        terminal.returnToLatest()
        updateViewport(offset: 0, newOutput: false)
        terminal.window?.makeFirstResponder(terminal)
    }
    private func updateViewport(offset: Int, newOutput: Bool) {
        if historyOffset != offset { historyOffset = offset }
        let pending = offset > 0 && (hasNewOutput || newOutput)
        if hasNewOutput != pending { hasNewOutput = pending }
    }
    func clearScreen() {
        returnToLatest()
        if terminal.isAlternateScreen {
            if status == .connected && terminal.acceptsShellInput {
                terminal.send(source: terminal, data: [0x0C][...])
            }
            return
        }
        if status == .connected && terminal.acceptsShellInput {
            terminal.feed(text: "\u{1b}[3J")
            terminal.send(source: terminal, data: [0x0C][...])
        } else {
            terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        }
    }
    func refreshAppearance(isDark: Bool? = nil) {
        let dark = isDark ?? AppAppearanceStore.shared.resolvedIsDark(for: terminal)
        SSHTerminalAppearance.applyColors(to: terminal, theme: colorTheme, isDark: dark)
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.refreshAppearance(isDark: dark)
            }
        }
    }

    func refreshDimensions() {
        columns = terminal.getTerminal().cols
        rows = terminal.getTerminal().rows
        if let companions = _splitContainer?.companions {
            for companion in companions {
                companion.columns = companion.terminal.getTerminal().cols
                companion.rows = companion.terminal.getTerminal().rows
            }
        }
    }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) { columns = newCols; rows = newRows }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard status == .connected else { return }
        if let dir = currentWorkingDirectoryForNewTab, !dir.isEmpty {
            lastConnectedDirectory = dir
        }
        stopAntiIdle()
        connectionDriver.stopLatencyMonitoring()
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        cancelActivityTimers()
        activityMachine.resetForLifecycle()
        syncActivityMachineToTabState()
        remoteDirectory = ""
        fullRemoteDirectory = ""
        setOSCPromptDirectory("")
        activeCommand = ""
        status = exitCode == 0 ? .ended : .failed
        message = exitCode == 0 ? "" : "SSH 会话已中断，输出已保留。"
        terminal.acceptsShellInput = false
        terminal.cancelPendingResizeWork()
        connectionDriver.disconnectActiveConnection()
        terminal.feed(text: "\r\n\u{1b}[90m会话已结束。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
        reconcileActivityTransition()
        if !isDemo && !userInitiatedStop && exitCode != 0 && autoReconnectEnabled {
            scheduleAutoReconnect(nextAttempt: 1)
        }
    }
}
