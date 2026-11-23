import AppKit
import Combine
import SwiftUI
import SwiftTerm
import SSHMonCore

private typealias Color = SwiftUI.Color

/// Owns one interactive shell, independently from monitoring and other hosts.
@MainActor
final class SSHTerminalSession: ObservableObject, Identifiable, @preconcurrency LocalProcessTerminalViewDelegate {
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
    final class CanvasViewState: ObservableObject {
        @Published fileprivate(set) var hasStarted: Bool
        @Published fileprivate(set) var colorTheme: TerminalColorTheme

        init(hasStarted: Bool = false, colorTheme: TerminalColorTheme) {
            self.hasStarted = hasStarted
            self.colorTheme = colorTheme
        }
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
    private let jumpHost: SSHJumpChannel?
    private let useSavedCredentials: () -> Bool
    private let netdURLProvider: () -> URL?
    private let meshControlSocketProvider: () -> String?
    private let ensureMeshDaemonReady: () async -> Bool
    let isDemo: Bool
    let terminal: SSHShellView
    let canvasState: CanvasViewState
    @Published private(set) var status: Status {
        didSet {
            if status != oldValue {
                reconcileActivityTransition()
            }
        }
    }
    @Published private(set) var message = ""
    @Published private(set) var columns = 80
    @Published private(set) var rows = 24
    @Published private(set) var fontSize: CGFloat
    @Published private(set) var historyOffset = 0
    @Published private(set) var hasNewOutput = false
    @Published private(set) var canCopy = false
    @Published private(set) var hasStarted = false {
        didSet {
            if canvasState.hasStarted != hasStarted {
                canvasState.hasStarted = hasStarted
            }
        }
    }
    @Published var inputFocused = false
    @Published var isPinned = true
    @Published private(set) var optionAsMeta = false
    @Published private(set) var confirmMultilinePaste = true
    @Published private(set) var pendingMultilinePaste: PendingMultilinePaste?
    @Published private(set) var colorTheme: TerminalColorTheme {
        didSet {
            if canvasState.colorTheme != colorTheme {
                canvasState.colorTheme = colorTheme
            }
        }
    }
    @Published private(set) var fontFamily: String
    @Published private(set) var remoteDirectory = ""
    @Published private(set) var fullRemoteDirectory = ""
    @Published private(set) var bellActive = false
    @Published private(set) var activeCommand = ""
    @Published private(set) var isStreamingOutput = false
    @Published private(set) var inAlternateScreen = false
    @Published private(set) var hasUnreadOutput = false
    @Published private(set) var hasCompletedUnreadTask = false
    @Published private(set) var foregroundMode: ForegroundContextMode = .shellPrompt
    @Published private(set) var oscTitleHint: OSCTitleActivityHint = .none
    @Published private(set) var oscProgressBusy = false
    @Published private(set) var latencyMilliseconds: Int?
    @Published private(set) var meshLinkType: MeshLinkType = .disconnected
    private var hasExplicitConversationTitle = false
    private var enteredInteractiveCLISession = false
    private var oscPromptDirectory = ""
    private var latencyProbeTask: Task<Void, Never>?
    private var streamQuietTask: Task<Void, Never>?
    private var busyTitleLeaseTask: Task<Void, Never>?
    private var progressTimeoutTask: Task<Void, Never>?
    private var lastOutputActivityAt: ContinuousClock.Instant = .now
    private var burstWindowStartAt: ContinuousClock.Instant = .now
    private var burstAccumulatedBytes: Int = 0
    private var lastCommandSubmittedAt: ContinuousClock.Instant?
    private var lastInteractiveSubmitAt: ContinuousClock.Instant?
    private var lastExplicitIdleTitleAt: ContinuousClock.Instant?
    private var lastAlternateScreenExitAt: ContinuousClock.Instant?
    private var lastObservedActivityState: TabActivityState = .unstarted
    private var runningCommandStartedAt: ContinuousClock.Instant?
    private var sawExplicitBusySignalDuringRun = false
    private var directoryProbeTask: Task<Void, Never>?
    private var directoryChangeSeq: UInt64 = 0
    var isPresented = false {
        didSet {
            if isPresented {
                if hasUnreadOutput { hasUnreadOutput = false }
                if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
                if !isDemo && status == .connected && latencyMilliseconds == nil {
                    startLatencyMonitoring()
                }
            }
        }
    }
    var didConnect: (() -> Void)?
    var onRemoteDirectoryChanged: ((String) -> Void)?
    var onHeuristicDirectoryChanged: ((String) -> Void)?
    var shouldLiveSyncDirectory: (() -> Bool)?
    var onTabShortcut: ((TabShortcutAction) -> Void)?
    var onOpenTabInCurrentDirectory: (() -> Void)? {
        didSet {
            terminal.newTabInCurrentDirectoryRequested = onOpenTabInCurrentDirectory
        }
    }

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
                target.markRead()
                selectTab(target.id)
            case .selectIndex(let oneBased):
                let list = tabsProvider()
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.markRead()
                selectTab(target.id)
            }
        }
    }
    private var queuedCommandAfterConnect: (command: String, execute: Bool)?
    private static let preferencesDidChangeNotification = Notification.Name("SSHTerminalPreferencesDidChange")
    private var preferencesCancellable: AnyCancellable?
    private let presenter: AuthenticationPresenter
    private let authenticationScope = UUID()
    private var connection: SSHInteractiveConnection?
    private var task: Task<Void, Never>?
    private var bellTask: Task<Void, Never>?
    private var generation = UUID()
    private var previewShown = false

    var isPeerDirect: Bool { server.isPeerSelfHost && server.peerNodeID != nil }
    var connectionModeLabel: String {
        if server.peerNodeID != nil {
            return meshLinkType == .relay ? "加密中继" : "加密直连"
        }
        if server.jumpChannelID != nil || jumpHost != nil {
            return "跳板 SSH"
        }
        return "SSH 直连"
    }
    var isRelayFallback: Bool {
        server.peerNodeID != nil && meshLinkType == .relay
    }
    var activeInteractiveConnection: SSHInteractiveConnection? {
        status == .connected ? connection : nil
    }

    init(id: UUID = UUID(),
         instanceNumber: Int = 1,
         server: ServerDefinition,
         isDemo: Bool,
         presenter: AuthenticationPresenter,
         jumpHost: SSHJumpChannel? = nil,
         useSavedCredentials: @escaping () -> Bool = { true },
         netdURLProvider: @escaping () -> URL? = { SSHAppSupport.netdURL() },
         meshControlSocketProvider: @escaping () -> String? = { nil },
         ensureMeshDaemonReady: @escaping () async -> Bool = { true }) {
        self.id = id
        self.instanceNumber = max(1, instanceNumber)
        self.server = server
        self.isDemo = isDemo
        self.presenter = presenter
        self.jumpHost = jumpHost
        self.useSavedCredentials = useSavedCredentials
        self.netdURLProvider = netdURLProvider
        self.meshControlSocketProvider = meshControlSocketProvider
        self.ensureMeshDaemonReady = ensureMeshDaemonReady
        let initialFontSize = isDemo ? SSHTerminalAppearance.defaultFontSize : SSHTerminalAppearance.preferredFontSize()
        let initialOptionAsMeta = isDemo ? false : SSHTerminalAppearance.preferredOptionAsMeta()
        let initialConfirmPaste = isDemo ? true : SSHTerminalAppearance.preferredConfirmMultilinePaste()
        let initialTheme = isDemo ? .adaptive : SSHTerminalAppearance.preferredTheme()
        let initialFontFamily = isDemo ? SSHTerminalAppearance.autoFontID : SSHTerminalAppearance.preferredFontFamily()
        fontSize = initialFontSize
        optionAsMeta = initialOptionAsMeta
        confirmMultilinePaste = initialConfirmPaste
        colorTheme = initialTheme
        canvasState = CanvasViewState(hasStarted: false, colorTheme: initialTheme)
        fontFamily = initialFontFamily
        status = .idle
        if isDemo, server.peerNodeID != nil {
            meshLinkType = .direct
            latencyMilliseconds = server.isPeerSelfHost ? 5 : 12
        }
        terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 350))
        terminal.processDelegate = self
        terminal.acceptsShellInput = false
        terminal.optionAsMetaKey = initialOptionAsMeta
        terminal.confirmMultilinePasteEnabled = initialConfirmPaste
        SSHTerminalAppearance.apply(
            to: terminal,
            fontSize: initialFontSize,
            fontFamily: initialFontFamily,
            theme: initialTheme,
            isDark: AppAppearanceStore.shared.resolvedIsDark(for: terminal)
        )
        terminal.appearanceChanged = { [weak self] in
            self?.refreshAppearance()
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
        terminal.newTabRequested = { [weak self] in self?.onTabShortcut?(.newSameServerTab) }
        terminal.closeTabRequested = { [weak self] in self?.onTabShortcut?(.closeCurrentTab) }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onTabShortcut?(.stepTab(delta)) }
        terminal.selectTabIndexRequested = { [weak self] idx in self?.onTabShortcut?(.selectIndex(idx)) }
        terminal.multilinePasteRequested = { [weak self] text in self?.stageMultilinePaste(text) }
        terminal.reconnectRequested = { [weak self] in
            guard let self, !self.isDemo else { return }
            self.start(focusOnConnect: true)
        }
        terminal.bellTriggered = { [weak self] in self?.triggerBell() }
        terminal.outputActivityReceived = { [weak self] byteCount, altScreen in
            self?.handleOutputActivity(byteCount: byteCount, alternateScreen: altScreen)
        }
        terminal.commandLineSubmitted = { [weak self] echoedRow in
            self?.recordSubmittedCommandLine(echoedRow)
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
                MainActor.assumeIsolated {
                    self?.handleIconTitleOSC1(rawTitle)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleIconTitleOSC1(rawTitle)
                }
            }
        }
        terminal.getTerminal().registerOscHandler(code: 133) { [weak self] data in
            let payload = String(decoding: data, as: UTF8.self)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleSemanticPromptOSC133(payload)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleSemanticPromptOSC133(payload)
                }
            }
        }
        if !isDemo {
            terminal.connectionMenuAction = { [weak self] in
                guard let self else { return nil }
                if self.status == .connected || self.status == .connecting {
                    return (self.isPeerDirect ? "断开直连终端" : "断开 SSH", { [weak self] in self?.stop() })
                } else {
                    return ("重新连接", { [weak self] in self?.start(focusOnConnect: true) })
                }
            }
        }
        terminal.changeScrollback(10_000)
        terminal.getTerminal().setCursorStyle(.blinkBar)
        terminal.setAccessibilityLabel("\(cleanLabel(server.displayName)) 交互终端")
        refreshDimensions()
    }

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
    var tabServerTitle: String {
        cleanLabel(server.displayName)
    }
    var tabActivityState: TabActivityState {
        switch status {
        case .idle:
            return .unstarted
        case .connecting:
            return .connecting
        case .failed:
            return .abnormal
        case .ended:
            return hasStarted ? .abnormal : .unstarted
        case .preview, .connected:
            if inAlternateScreen || foregroundMode == .alternateScreen {
                return .interactiveTUI
            }
            switch foregroundMode {
            case .alternateScreen:
                return .interactiveTUI
            case .interactiveCLI:
                if oscTitleHint == .busy || oscProgressBusy || isStreamingOutput {
                    return .runningCommand
                }
                return .interactiveIdle
            case .batchCommand:
                return .runningCommand
            case .shellPrompt:
                if oscProgressBusy || isStreamingOutput {
                    return .runningCommand
                }
                return .idlePrompt
            }
        }
    }
    var tabActivitySubtitle: String {
        switch status {
        case .idle:
            return "尚未连接"
        case .connecting:
            return "正在连接…"
        case .failed:
            return "连接失败"
        case .ended:
            return hasStarted ? "连接已中断" : "会话已结束"
        case .preview:
            switch tabActivityState {
            case .interactiveTUI:
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .interactiveIdle:
                return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand:
                return activeCommand.isEmpty ? "正在输出…" : activeCommand
            default:
                let dir = compactDirectoryLabel
                return dir.isEmpty ? "终端预览" : "\(dir) · 预览"
            }
        case .connected:
            switch tabActivityState {
            case .interactiveTUI:
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            case .interactiveIdle:
                return activeCommand.isEmpty ? "等待输入" : "\(activeCommand) · 待输入"
            case .runningCommand:
                if !activeCommand.isEmpty {
                    return activeCommand
                }
                return "正在输出…"
            default:
                let dir = compactDirectoryLabel
                return dir.isEmpty ? "空闲待命" : "\(dir) · 空闲"
            }
        }
    }

    private var compactDirectoryLabel: String {
        let raw = !remoteDirectory.isEmpty ? remoteDirectory : oscPromptDirectory
        guard !raw.isEmpty else { return "" }
        let effectiveUser = (isDemo && server.username.isEmpty) ? "deploy" : server.username
        return Self.shortenDirectory(raw, username: effectiveUser)
    }

    /// Clean iTerm2-style inline context shown after the server title on a single-line tab
    /// (omits noisy filler states like "尚未连接" / "空闲待命" / "· 空闲").
    var tabInlineContext: String? {
        switch status {
        case .idle, .connecting, .failed, .ended:
            return nil
        case .preview, .connected:
            if !activeCommand.isEmpty {
                return activeCommand
            }
            let dir = compactDirectoryLabel
            if !dir.isEmpty && dir != "~" {
                return dir
            }
            return nil
        }
    }

    static let maxActiveCommandLength = 42

    func tabDisplayLabel(
        ordinal: Int = 1,
        sameServerCount: Int = 1,
        isWorkspaceServer: Bool = true,
        hasMultipleServersInBar: Bool = false
    ) -> (badge: String?, primary: String, serverPrefix: String?, isMonospaced: Bool) {
        let isSameServer = isWorkspaceServer || !hasMultipleServersInBar
        let serverPrefix: String? = {
            guard !isSameServer else { return nil }
            let title = tabServerTitle
            return title.isEmpty ? nil : String(title.prefix(10))
        }()
        let badge: String? = sameServerCount > 1
            ? "#\(instanceNumber > 1 ? instanceNumber : max(1, ordinal))"
            : nil

        switch status {
        case .connecting:
            return (badge, "正在连接…", serverPrefix, false)
        case .failed:
            return (badge, "连接失败", serverPrefix, false)
        case .ended:
            return (badge, hasStarted ? "已断开" : "已结束", serverPrefix, false)
        case .idle, .preview, .connected:
            if !activeCommand.isEmpty {
                if foregroundMode == .interactiveCLI && !Self.isGenericInteractiveCLITitle(activeCommand) {
                    return (badge, activeCommand, serverPrefix, false)
                }
                let isNaturalLanguageInteractiveTitle = foregroundMode == .interactiveCLI
                    && (activeCommand.contains(" ") || activeCommand.unicodeScalars.contains { $0.value > 0x7F })
                return (badge, activeCommand, serverPrefix, !isNaturalLanguageInteractiveTitle)
            }
            let dir = compactDirectoryLabel
            if status == .connected || status == .preview {
                if inAlternateScreen || foregroundMode == .alternateScreen {
                    let lastComp = (dir as NSString).lastPathComponent
                    let tuiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "全屏交互" : "交互 · \(lastComp)"
                    return (badge, tuiLabel, serverPrefix, false)
                }
                let isConfirmedInteractiveCLI = enteredInteractiveCLISession
                    || !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
                    || oscTitleHint != .none
                if isConfirmedInteractiveCLI {
                    let lastComp = (dir as NSString).lastPathComponent
                    let aiLabel = (dir.isEmpty || dir == "~" || lastComp.isEmpty) ? "AI 终端" : "AI · \(lastComp)"
                    return (badge, aiLabel, serverPrefix, false)
                }
            }
            if !dir.isEmpty && dir != "~" {
                return (badge, dir, serverPrefix, false)
            }
            if status == .connected || status == .preview {
                if dir == "~" {
                    let homeLabel = (sameServerCount > 1 || serverPrefix != nil) ? "~" : "终端 · ~"
                    return (badge, homeLabel, serverPrefix, false)
                }
                return (badge, "终端", serverPrefix, false)
            }
            return (badge, "终端", serverPrefix, false)
        }
    }

    func setSimulatedLatencyForTesting(_ ms: Int?) {
        latencyMilliseconds = ms
    }

    func setSimulatedMeshLinkTypeForTesting(_ linkType: MeshLinkType) {
        meshLinkType = linkType
    }

    var currentWorkingDirectoryForNewTab: String? {
        !fullRemoteDirectory.isEmpty ? fullRemoteDirectory : (!oscPromptDirectory.isEmpty ? oscPromptDirectory : nil)
    }

    static func buildInitialDirectoryCommand(_ directory: String) -> String? {
        let cleaned = String(
            directory.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "~" else { return nil }
        if cleaned.hasPrefix("~/") {
            let sub = String(cleaned.dropFirst(2))
            guard !sub.isEmpty else { return nil }
            let escapedSub = sub.replacingOccurrences(of: "'", with: "'\\''")
            return "cd -- \"$HOME\"/'\(escapedSub)'"
        }
        if cleaned.hasPrefix("/") {
            return "cd -- \(SSHShellView.shellEscapePath(cleaned))"
        }
        return "cd -- \(SSHShellView.shellEscapePath(cleaned))"
    }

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
            oscPromptDirectory = short
            publishVerifiedDirectory(cleaned)
            if previewShown {
                let promptDir = compactDirectoryLabel.isEmpty ? short : compactDirectoryLabel
                terminal.feed(text: "\r\ndeploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m\(promptDir)\u{1b}[0m$ ")
            }
            return
        }
        guard let cmd else {
            oscPromptDirectory = "~"
            return
        }
        oscPromptDirectory = String(cleanLabel(cleaned).prefix(64))
        if status == .connected && terminal.acceptsShellInput {
            let payload = "\(cmd)\r"
            terminal.send(source: terminal, data: Array(payload.utf8)[...])
            schedulePostCommandDirectorySync(cdTarget: cleaned, delayMilliseconds: 170)
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (cmd, true)
        }
    }

    static func shortenDirectory(_ raw: String, username: String = "") -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return "" }
        if !username.isEmpty {
            for homePrefix in ["/home/\(username)", "/Users/\(username)"] {
                if path == homePrefix {
                    path = "~"
                    break
                } else if path.hasPrefix(homePrefix + "/") {
                    path = "~" + path.dropFirst(homePrefix.count)
                    break
                }
            }
        }
        if path == "/root" {
            path = "~"
        } else if path.hasPrefix("/root/") {
            path = "~/" + path.dropFirst(6)
        }
        if path.count <= 18 { return path }
        let isHome = path.hasPrefix("~/")
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if components.count >= 2 {
            let tail = components.suffix(2).joined(separator: "/")
            let formatted = isHome ? "~/…/\(tail)" : "…/\(tail)"
            if formatted.count <= 22 { return formatted }
        }
        if let last = components.last {
            return String((isHome ? "~/…/\(last)" : "…/\(last)").prefix(22))
        }
        return String(path.prefix(18))
    }

    /// Pre-sizes the underlying emulator to the destination expanded pane geometry BEFORE
    /// `ServerDetailPresentation` freezes layout or `startProcess` forks the PTY.
    /// Prevents starting zsh/p10k at a dummy 680x350 size and then resizing mid-startup
    /// (which leaves an orphan PROMPT_SP `%` at row 0 and reprints duplicate prompts).
    func prepareViewport(windowSize: CGSize, monitorWidth: CGFloat, sftpWidth: CGFloat = 0) {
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
    }

    private func syncViewportBeforeProcessStart() {
        if !terminal.geometrySuspended {
            terminal.window?.contentView?.layoutSubtreeIfNeeded()
        }
        refreshDimensions()
    }

    func activate(in window: NSWindow, focus: Bool = false) {
        hasStarted = true
        // An explicit terminal click is a keyboard interaction. Activate before
        // scheduling work; hover previews remain nonactivating.
        if focus && isPresented && window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isPresented, window.isVisible else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            self.refreshDimensions()
            if self.isDemo { self.showPreview() }
            else {
                if self.status == .connected { self.didConnect?() }
                self.start(focusOnConnect: focus)
            }
            if focus && (self.isDemo || self.status == .connected) { window.makeFirstResponder(self.terminal) }
        }
    }

    func start(focusOnConnect: Bool = false) {
        guard !isDemo, status != .connecting, status != .connected else { return }
        let wasEndedOrFailed = (status == .ended || status == .failed)
        let preservedInitialPromptDir = (queuedCommandAfterConnect != nil) ? oscPromptDirectory : ""
        stop()
        hasStarted = true
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = preservedInitialPromptDir
        activeCommand = ""
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        isStreamingOutput = false
        inAlternateScreen = false
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        foregroundMode = .shellPrompt
        oscTitleHint = .none
        oscProgressBusy = false
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        lastCommandSubmittedAt = nil
        lastInteractiveSubmitAt = nil
        lastExplicitIdleTitleAt = nil
        lastAlternateScreenExitAt = nil
        runningCommandStartedAt = nil
        sawExplicitBusySignalDuringRun = false
        let current = UUID(); generation = current
        status = .connecting; message = ""
        terminal.acceptsShellInput = false
        if wasEndedOrFailed {
            terminal.feed(text: "\r\n\u{1b}[90m─── 正在重新连接 \(cleanLabel(server.displayName)) ───\u{1b}[0m\r\n")
        }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                if self.isPeerDirect, let peerNodeID = self.server.peerNodeID {
                    guard MeshNodeIDValidator.isValid(peerNodeID) else {
                        throw SSHError.invalidConfiguration("组网节点标识格式无效。")
                    }
                    let ready = await self.ensureMeshDaemonReady()
                    guard ready,
                          let netdURL = self.netdURLProvider(),
                          FileManager.default.isExecutableFile(atPath: netdURL.path),
                          let controlSocket = self.meshControlSocketProvider(),
                          !controlSocket.isEmpty else {
                        throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                    }
                    guard !Task.isCancelled, self.generation == current else { return }
                    let environment = SSHInteractiveConnection.sanitizedInteractiveEnvironment()
                    self.syncViewportBeforeProcessStart()
                    self.terminal.startProcess(
                        executable: netdURL.path,
                        args: ["attach-pty", "--control-socket", controlSocket, "--peer", peerNodeID],
                        environment: environment
                    )
                    guard self.terminal.process.running else { throw SSHError.connectionFailed }
                    self.status = .connected
                    self.terminal.acceptsShellInput = true
                    self.startLatencyMonitoring()
                    self.didConnect?()
                    self.flushQueuedCommandIfNeeded()
                    self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
                    if self.isPresented && focusOnConnect { self.terminal.window?.makeFirstResponder(self.terminal) }
                    return
                }

                guard let helper = SSHAppSupport.helperURL() else { throw SSHError.helperUnavailable }
                var resolvedNetdURL: URL?
                var resolvedControlSocket: String?
                if self.server.peerNodeID != nil {
                    let ready = await self.ensureMeshDaemonReady()
                    resolvedNetdURL = self.netdURLProvider()
                    resolvedControlSocket = self.meshControlSocketProvider()
                    guard ready,
                          let netd = resolvedNetdURL, FileManager.default.isExecutableFile(atPath: netd.path),
                          let sock = resolvedControlSocket, !sock.isEmpty else {
                        throw SSHError.localPreparationFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
                    }
                }
                let presenter = self.presenter, scope = authenticationScope
                let allowSaved = useSavedCredentials()
                var configuration = server.sshConfiguration(
                    useSavedCredentials: allowSaved,
                    jumpHost: jumpHost,
                    netdURL: resolvedNetdURL,
                    meshControlSocket: resolvedControlSocket
                )
                configuration.jumpUsesSavedCredentials = allowSaved
                let transport = try SSHInteractiveConnection(configuration: configuration, helperURL: helper) { request in
                    await presenter.respond(to: request, hostID: scope)
                }
                connection = transport
                let launch = try await transport.connect()
                guard !Task.isCancelled, generation == current else { transport.cancel(); return }
                syncViewportBeforeProcessStart()
                terminal.startProcess(executable: "/usr/bin/ssh", args: launch.arguments, environment: launch.environment)
                guard terminal.process.running else { throw SSHError.connectionFailed }
                status = .connected
                terminal.acceptsShellInput = true
                startLatencyMonitoring()
                didConnect?()
                flushQueuedCommandIfNeeded()
                schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
                if launch.credentialWarning { message = "已连接；凭据未能保存到钥匙串。" }
                if isPresented && focusOnConnect { terminal.window?.makeFirstResponder(terminal) }
            } catch {
                guard !Task.isCancelled, generation == current else { return }
                latencyProbeTask?.cancel(); latencyProbeTask = nil
                latencyMilliseconds = nil
                meshLinkType = .disconnected
                connection?.cancel(); connection = nil
                terminal.acceptsShellInput = false
                status = .failed
                message = SSHOutputSanitizer.clean(error.localizedDescription)
                terminal.feed(text: "\r\n\u{1b}[38;5;180m\(message.replacingOccurrences(of: "\n", with: "\r\n"))\u{1b}[0m\r\n")
            }
        }
    }

    func stop() {
        generation = UUID(); task?.cancel(); task = nil
        latencyProbeTask?.cancel(); latencyProbeTask = nil
        bellTask?.cancel(); bellTask = nil
        streamQuietTask?.cancel(); streamQuietTask = nil
        busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
        progressTimeoutTask?.cancel(); progressTimeoutTask = nil
        directoryProbeTask?.cancel(); directoryProbeTask = nil
        if bellActive { bellActive = false }
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = ""
        activeCommand = ""
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        isStreamingOutput = false
        inAlternateScreen = false
        hasUnreadOutput = false
        hasCompletedUnreadTask = false
        foregroundMode = .shellPrompt
        oscTitleHint = .none
        oscProgressBusy = false
        meshLinkType = .disconnected
        if !isDemo { latencyMilliseconds = nil }
        lastCommandSubmittedAt = nil
        lastInteractiveSubmitAt = nil
        lastExplicitIdleTitleAt = nil
        lastAlternateScreenExitAt = nil
        runningCommandStartedAt = nil
        sawExplicitBusySignalDuringRun = false
        pendingMultilinePaste = nil
        presenter.cancel(hostID: authenticationScope)
        terminal.acceptsShellInput = false
        if terminal.process.running { terminal.terminate() }
        connection?.cancel(); connection = nil
        if !isDemo { status = hasStarted ? .ended : .idle }
        reconcileActivityTransition()
    }

    private func startLatencyMonitoring() {
        latencyProbeTask?.cancel()
        guard !isDemo, status == .connected else { return }
        let expectedGen = generation
        latencyProbeTask = Task { @MainActor [weak self] in
            var firstSample = true
            while let self, !Task.isCancelled, self.generation == expectedGen, self.status == .connected {
                let waitDuration: Duration = firstSample ? .milliseconds(350) : .seconds(4)
                firstSample = false
                do {
                    try await Task.sleep(for: waitDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == expectedGen, self.status == .connected else { return }
                guard self.isPresented else { continue }

                var measured: Int?
                var measuredLinkType: MeshLinkType?
                if let peerNodeID = self.server.peerNodeID,
                   let sock = self.meshControlSocketProvider(),
                   !sock.isEmpty {
                    if let runtime = try? await MeshIPCClient(socketPath: sock).pingPeer(nodeID: peerNodeID, timeout: 3) {
                        measuredLinkType = runtime.linkType
                        if runtime.rttMillis > 0 {
                            measured = Int(runtime.rttMillis)
                        }
                    }
                }
                if measured == nil, let activeConn = self.connection {
                    measured = await activeConn.measureRoundTripLatencyMilliseconds()
                }
                guard !Task.isCancelled, self.generation == expectedGen, self.status == .connected else { return }
                if let measuredLinkType, self.meshLinkType != measuredLinkType {
                    self.meshLinkType = measuredLinkType
                }
                if let measured, self.latencyMilliseconds != measured {
                    self.latencyMilliseconds = measured
                }
            }
        }
    }

    func toggleOptionAsMeta() {
        optionAsMeta.toggle()
        terminal.optionAsMetaKey = optionAsMeta
        if !isDemo {
            SSHTerminalAppearance.savePreferredOptionAsMeta(optionAsMeta)
        }
    }

    func toggleConfirmMultilinePaste() {
        confirmMultilinePaste.toggle()
        terminal.confirmMultilinePasteEnabled = confirmMultilinePaste
        if !confirmMultilinePaste {
            pendingMultilinePaste = nil
        }
        if !isDemo {
            SSHTerminalAppearance.savePreferredConfirmMultilinePaste(confirmMultilinePaste)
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
            if !isDemo {
                SSHTerminalAppearance.savePreferredConfirmMultilinePaste(false)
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
            if execute {
                recordSubmittedCommandLine("$ \(sanitized)")
            }
            terminal.send(source: terminal, data: Array(payload.utf8)[...])
            terminal.window?.makeFirstResponder(terminal)
        } else {
            queuedCommandAfterConnect = (sanitized, execute)
            if status != .connecting {
                start(focusOnConnect: true)
            }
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
            if exec {
                self.recordSubmittedCommandLine("$ \(cmd)")
            }
            self.terminal.send(source: self.terminal, data: Array(payload.utf8)[...])
            self.terminal.window?.makeFirstResponder(self.terminal)
        }
    }

    func handleNetworkOrWakeChange() {
        guard !isDemo, status == .connected else { return }
        if isPeerDirect {
            guard !terminal.process.running else { return }
            latencyProbeTask?.cancel(); latencyProbeTask = nil
            latencyMilliseconds = nil
            meshLinkType = .disconnected
            status = .failed
            message = "网络变化或休眠导致直连终端中断，按回车重连。"
            remoteDirectory = ""
            terminal.acceptsShellInput = false
            terminal.feed(text: "\r\n\u{1b}[90m连接已中断。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
            return
        }
        guard let currentConnection = connection else { return }
        let expectedGeneration = generation
        Task { @MainActor [weak self] in
            let muxAlive = await currentConnection.checkAlive()
            guard let self, self.generation == expectedGeneration, self.status == .connected else { return }
            let alive = muxAlive && self.terminal.process.running
            guard !alive else { return }
            self.latencyProbeTask?.cancel(); self.latencyProbeTask = nil
            self.latencyMilliseconds = nil
            self.meshLinkType = .disconnected
            self.status = .failed
            self.message = "网络变化或休眠导致会话中断，按回车重连。"
            self.remoteDirectory = ""
            self.terminal.acceptsShellInput = false
            if self.terminal.process.running { self.terminal.terminate() }
            self.connection?.cancel(); self.connection = nil
            self.terminal.feed(text: "\r\n\u{1b}[90m连接已中断。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
        }
    }

    private func triggerBell() {
        if !isPresented && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        bellTask?.cancel()
        if !bellActive { bellActive = true }
        bellTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            self?.bellActive = false
        }
    }

    func markRead() {
        if hasUnreadOutput { hasUnreadOutput = false }
        if hasCompletedUnreadTask { hasCompletedUnreadTask = false }
    }

    private func reconcileActivityTransition(explicitIdleAfterBusy: Bool = false) {
        let current = tabActivityState
        if current == .runningCommand {
            if lastObservedActivityState != .runningCommand {
                runningCommandStartedAt = .now
            }
            if oscTitleHint == .busy || oscProgressBusy {
                sawExplicitBusySignalDuringRun = true
            }
        } else {
            if lastObservedActivityState == .runningCommand,
               (current == .interactiveIdle || current == .idlePrompt) {
                let ranLongEnough: Bool = {
                    guard let startedAt = runningCommandStartedAt else { return false }
                    return ContinuousClock.now - startedAt >= .milliseconds(800)
                }()
                let completedAfterExplicitBusy = explicitIdleAfterBusy || (sawExplicitBusySignalDuringRun && oscTitleHint == .idle)
                if !isPresented && (ranLongEnough || completedAfterExplicitBusy) && !hasCompletedUnreadTask {
                    hasCompletedUnreadTask = true
                }
            }
            runningCommandStartedAt = nil
            sawExplicitBusySignalDuringRun = false
        }
        lastObservedActivityState = current
    }

    private func resetToShellPrompt() {
        busyTitleLeaseTask?.cancel()
        busyTitleLeaseTask = nil
        progressTimeoutTask?.cancel()
        progressTimeoutTask = nil
        streamQuietTask?.cancel()
        streamQuietTask = nil
        lastCommandSubmittedAt = nil
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        if oscTitleHint != .none { oscTitleHint = .none }
        if oscProgressBusy { oscProgressBusy = false }
        if foregroundMode != .shellPrompt { foregroundMode = .shellPrompt }
        if !activeCommand.isEmpty { activeCommand = "" }
        if isStreamingOutput { isStreamingOutput = false }
        reconcileActivityTransition()
    }

    private func handleSynchronizedOutputChanged(active: Bool) {
        guard active, !terminal.isAlternateScreen else { return }
        if foregroundMode == .batchCommand || foregroundMode == .shellPrompt {
            foregroundMode = .interactiveCLI
            reconcileActivityTransition()
        }
    }

    private func handleProgressReport(_ report: Terminal.ProgressReport) {
        progressTimeoutTask?.cancel()
        progressTimeoutTask = nil
        switch report.state {
        case .set, .indeterminate:
            if !oscProgressBusy { oscProgressBusy = true }
            sawExplicitBusySignalDuringRun = true
            progressTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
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
        guard inAlternateScreen != alternateScreen else { return }
        inAlternateScreen = alternateScreen
        if alternateScreen {
            foregroundMode = .alternateScreen
            if isStreamingOutput { isStreamingOutput = false }
            reconcileActivityTransition()
        } else {
            lastAlternateScreenExitAt = .now
            lastCommandSubmittedAt = nil
            busyTitleLeaseTask?.cancel()
            busyTitleLeaseTask = nil
            if oscTitleHint != .none { oscTitleHint = .none }
            if !activeCommand.isEmpty { activeCommand = "" }
            hasExplicitConversationTitle = false
            let hasKittyFlags = !terminal.getTerminal().keyboardEnhancementFlags.isEmpty
            enteredInteractiveCLISession = hasKittyFlags
            if isStreamingOutput { isStreamingOutput = false }
            foregroundMode = hasKittyFlags ? .interactiveCLI : .shellPrompt
            schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 180)
            reconcileActivityTransition()
        }
    }

    private func handleSemanticPromptOSC133(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = trimmed.first else { return }
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
        }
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
        let nowInstant = ContinuousClock.now
        let term = terminal.getTerminal()
        if !alternateScreen && !term.keyboardEnhancementFlags.isEmpty {
            enteredInteractiveCLISession = true
            if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
                reconcileActivityTransition()
            }
        }

        // Ignore small interactive keystroke echoes (< 2048 bytes within 180ms of typing)
        // so typing `/usage` or chat messages into an idle AI CLI never spins the tab wheel.
        if let typedAt = terminal.lastUserTypingAt,
           nowInstant - typedAt <= .milliseconds(180),
           byteCount < 2_048 {
            return
        }

        if nowInstant - burstWindowStartAt > .milliseconds(220) {
            burstWindowStartAt = nowInstant
            burstAccumulatedBytes = byteCount
        } else {
            burstAccumulatedBytes += byteCount
        }
        lastOutputActivityAt = nowInstant

        let shouldMarkStreaming: Bool
        if alternateScreen {
            shouldMarkStreaming = false
        } else {
            switch foregroundMode {
            case .alternateScreen:
                shouldMarkStreaming = false
            case .batchCommand:
                shouldMarkStreaming = true
            case .interactiveCLI:
                let justSetExplicitIdle = lastExplicitIdleTitleAt.map { nowInstant - $0 < .milliseconds(25) } ?? false
                if justSetExplicitIdle {
                    shouldMarkStreaming = false
                } else {
                    let submittedRecently = lastInteractiveSubmitAt.map { nowInstant - $0 <= .seconds(2) } ?? false
                    shouldMarkStreaming = burstAccumulatedBytes >= 512 || (submittedRecently && burstAccumulatedBytes >= 64)
                }
            case .shellPrompt:
                let justExitedAlt = lastAlternateScreenExitAt.map { nowInstant - $0 < .milliseconds(80) } ?? false
                shouldMarkStreaming = !justExitedAlt && burstAccumulatedBytes >= 512
            }
        }

        if shouldMarkStreaming && !isStreamingOutput {
            isStreamingOutput = true
            reconcileActivityTransition()
        }
        guard isStreamingOutput || foregroundMode == .batchCommand || foregroundMode == .interactiveCLI else { return }
        guard streamQuietTask == nil else { return }
        streamQuietTask = Task { @MainActor [weak self] in
            defer { self?.streamQuietTask = nil }
            while let self, !Task.isCancelled {
                let quietWindowMs = (self.foregroundMode == .interactiveCLI) ? 450 : 1_200
                let quietDeadline = self.lastOutputActivityAt + .milliseconds(quietWindowMs)
                let now = ContinuousClock.now
                if now >= quietDeadline {
                    break
                }
                do {
                    try await Task.sleep(for: quietDeadline - now)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            if self.isStreamingOutput {
                self.isStreamingOutput = false
            }
            let nowAlt = self.terminal.isAlternateScreen
            if self.inAlternateScreen != nowAlt {
                self.inAlternateScreen = nowAlt
            }
            let currentTerm = self.terminal.getTerminal()
            let tuiModesOff = currentTerm.keyboardEnhancementFlags.isEmpty
                && !self.terminal.isCursorHidden
                && currentTerm.mouseMode == .off
                && self.oscTitleHint == .none
            if !nowAlt, tuiModesOff, self.looksLikeIdlePromptBeforeCursor() {
                let shouldResetToShell = (self.foregroundMode != .interactiveCLI) || self.looksLikeShellPromptReturnBeforeCursor()
                if shouldResetToShell {
                    if self.foregroundMode != .shellPrompt {
                        self.foregroundMode = .shellPrompt
                    }
                    if !self.activeCommand.isEmpty {
                        self.activeCommand = ""
                    }
                    self.hasExplicitConversationTitle = false
                    self.enteredInteractiveCLISession = false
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
            busyTitleLeaseTask?.cancel()
            busyTitleLeaseTask = nil
            if oscTitleHint == .busy { oscTitleHint = .idle }
            if oscProgressBusy { oscProgressBusy = false }
            if isStreamingOutput { isStreamingOutput = false }
            reconcileActivityTransition()
        } else {
            resetToShellPrompt()
        }
    }

    func looksLikeIdlePromptBeforeCursor() -> Bool {
        let term = terminal.getTerminal()
        let col = max(0, term.buffer.x)
        guard col > 0 else { return false }
        let fullRow = term.getLine(row: term.buffer.y)?.translateToString(trimRight: false, skipNullCellsFollowingWide: true) ?? ""
        let prefix = String(fullRow.prefix(min(fullRow.count, col + 1))).trimmingCharacters(in: .whitespaces)
        guard let last = prefix.last,
              (last == "$" || last == "#" || last == "%" || last == "❯" || last == "➜" || last == ">" || last == "λ" || last == "›") else {
            return false
        }
        // Real idle shell prompts have blank screen rows below the cursor row, whereas AI CLIs
        // (Claude Code / Gemini CLI / Codex / Ink) render bottom box borders & status bars below `> `.
        if term.buffer.y + 1 < term.rows {
            for row in (term.buffer.y + 1)..<term.rows {
                if let below = term.getLine(row: row)?
                    .translateToString(trimRight: true, skipNullCellsFollowingWide: true),
                   !below.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return false
                }
            }
        }
        return true
    }

    private func looksLikeShellPromptReturnBeforeCursor() -> Bool {
        let term = terminal.getTerminal()
        let col = max(0, term.buffer.x)
        guard col > 0 else { return false }
        let fullRow = term.getLine(row: term.buffer.y)?.translateToString(trimRight: false, skipNullCellsFollowingWide: true) ?? ""
        let prefix = String(fullRow.prefix(min(fullRow.count, col + 1))).trimmingCharacters(in: .whitespaces)
        guard let last = prefix.last else { return false }
        if last == "$" || last == "%" || last == "❯" || last == "➜" || last == "λ" {
            return true
        }
        if last == "#" && !prefix.hasSuffix("=#") && !prefix.hasSuffix("-#") {
            return true
        }
        return Self.extractDirectoryFromPromptPrefix(prefix) != nil
    }

    func recordSubmittedCommandLine(_ echoedRow: String) {
        if foregroundMode == .interactiveCLI && !terminal.isAlternateScreen {
            lastInteractiveSubmitAt = .now
            lastCommandSubmittedAt = .now
            lastExplicitIdleTitleAt = nil
                let parsed = Self.extractInteractiveCLIPromptTopic(fromEchoedRow: echoedRow)
            if parsed.isSessionReset {
                enteredInteractiveCLISession = true
                hasExplicitConversationTitle = false
                if !activeCommand.isEmpty {
                    activeCommand = ""
                }
            } else if !hasExplicitConversationTitle, let topic = parsed.topic {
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
            if let cdTarget {
                onHeuristicDirectoryChanged?(cdTarget)
            }
        } else if status == .connected {
            schedulePostCommandDirectorySync(cdTarget: cdTarget, delayMilliseconds: 170)
        }

        guard let extracted = Self.extractCommandSummary(fromEchoedRow: echoedRow) else {
            if !terminal.isAlternateScreen {
                hasExplicitConversationTitle = false
                enteredInteractiveCLISession = false
                if !activeCommand.isEmpty { activeCommand = "" }
                if foregroundMode != .shellPrompt { foregroundMode = .shellPrompt }
                reconcileActivityTransition()
            }
            return
        }
        lastCommandSubmittedAt = .now
        hasExplicitConversationTitle = false
        if activeCommand != extracted {
            activeCommand = extracted
        }
        if !terminal.isAlternateScreen {
            let rawCmd = Self.extractCommandAfterPrompt(fromEchoedRow: echoedRow) ?? extracted
            if Self.isInteractiveCLICommand(rawCmd) {
                enteredInteractiveCLISession = true
                foregroundMode = .interactiveCLI
                lastInteractiveSubmitAt = .now
            } else {
                enteredInteractiveCLISession = false
                foregroundMode = .batchCommand
            }
            reconcileActivityTransition()
        }
    }

    static func isGenericInteractiveCLITitle(_ raw: String) -> Bool {
        let normalized = stripLeadingCLISpinnerPrefix(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        let lower = normalized.lowercased()
        let genericTitles: Set<String> = [
            "claude", "claude code", "anthropic claude",
            "codex", "openai codex", "codex cli",
            "gemini", "gemini cli", "google gemini",
            "aider", "opencode", "qwen", "qwen code",
            "cursor", "cursor-agent", "goose", "amp", "cline", "droid",
            "ai", "ai 终端", "ai 新会话",
            "ready", "thinking", "thinking...", "thinking…", "action required"
        ]
        if genericTitles.contains(lower) {
            return true
        }
        if lower.hasPrefix("ready (") || lower.hasPrefix("thinking (") || lower.hasPrefix("action required (") {
            return true
        }
        return isInteractiveCLICommand(normalized)
    }

    static func extractInteractiveCLIPromptTopic(fromEchoedRow rawRow: String) -> (topic: String?, isSessionReset: Bool) {
        let boxAndSpaceChars = CharacterSet(charactersIn: "│┃▏╭╮╰╯─━").union(.whitespacesAndNewlines)
        let boxStripped = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: boxAndSpaceChars)
        guard !boxStripped.isEmpty else { return (nil, false) }

        let lowerFull = boxStripped.lowercased()
        let sensitiveMarkers = [
            "password", "passphrase", "api key", "api_key", "apikey",
            "sk-", "token", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitiveMarkers.contains(where: { lowerFull.contains($0) }) {
            return (nil, false)
        }

        let unconditionalPromptGlyphs: Set<Character> = ["❯", "›", "➜", ">", "λ"]
        let spacePromptGlyphs: Set<Character> = ["?", "*"]
        var candidate: String
        if let first = boxStripped.first, unconditionalPromptGlyphs.contains(first) {
            candidate = String(boxStripped.drop(while: { unconditionalPromptGlyphs.contains($0) || $0.isWhitespace }))
        } else if let first = boxStripped.first, spacePromptGlyphs.contains(first),
                  boxStripped.count == 1 || boxStripped.dropFirst().first?.isWhitespace == true {
            candidate = String(boxStripped.dropFirst().drop(while: \.isWhitespace))
        } else if let afterPrompt = extractCommandAfterPrompt(fromEchoedRow: boxStripped) {
            candidate = afterPrompt
        } else {
            candidate = boxStripped
        }
        candidate = candidate.trimmingCharacters(in: boxAndSpaceChars)
        guard !candidate.isEmpty else { return (nil, false) }

        let trailingBarePromptDelimiters: Set<Character> = ["❯", "›", "➜", ">", "λ", "$", "#", "%"]
        if let last = candidate.last, trailingBarePromptDelimiters.contains(last), !candidate.contains(" ") {
            return (nil, false)
        }

        if candidate.hasPrefix("/") {
            let cmdWord = String(candidate.split(whereSeparator: \.isWhitespace).first ?? Substring(candidate)).lowercased()
            if cmdWord == "/clear" || cmdWord == "/new" || cmdWord == "/reset" {
                return (nil, true)
            }
            return (nil, false)
        }

        if candidate.hasPrefix("!") {
            return (nil, false)
        }

        let normalized = candidate.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !normalized.isEmpty else { return (nil, false) }

        let lower = normalized.lowercased()
        let rejectedWords: Set<String> = [
            "exit", "quit", ":q", ":qa", ":wq", "logout",
            "y", "yes", "n", "no"
        ]
        if rejectedWords.contains(lower) {
            return (nil, false)
        }
        if normalized.allSatisfy(\.isNumber) {
            return (nil, false)
        }
        if normalized.count == 1, normalized.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
            return (nil, false)
        }

        return (String(normalized.prefix(maxActiveCommandLength)), false)
    }

    static func isInteractiveCLICommand(_ rawCommandLine: String) -> Bool {
        let segments = rawCommandLine
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let tailSegment = segments.last else { return false }
        let words = parseShellWords(tailSegment)
        guard !words.isEmpty else { return false }

        var idx = 0
        func isEnvAssignment(_ token: String) -> Bool {
            guard !token.hasPrefix("-"), let eq = token.firstIndex(of: "="), eq > token.startIndex else {
                return false
            }
            return token[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }

        while idx < words.count {
            let tok = words[idx]
            if isEnvAssignment(tok) {
                idx += 1
                continue
            }
            let base = (tok as NSString).lastPathComponent.lowercased()
            if base == "env" {
                idx += 1
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-u" || arg == "-C" || arg == "-S" { idx += 2; continue }
                    if arg.hasPrefix("-") || isEnvAssignment(arg) { idx += 1; continue }
                    break
                }
                continue
            }
            if base == "sudo" {
                idx += 1
                let flagsTakingValue: Set<String> = ["-u", "-g", "-C", "-D", "-h", "-p", "-R", "-T", "-U"]
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if flagsTakingValue.contains(arg) { idx += 2; continue }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    break
                }
                continue
            }
            if base == "command" || base == "exec" || base == "time" {
                idx += 1
                while idx < words.count && words[idx].hasPrefix("-") {
                    if words[idx] == "--" { idx += 1; break }
                    idx += 1
                }
                continue
            }
            if base == "npx" || base == "bunx" || base == "uvx" || base == "pnpx" {
                idx += 1
                while idx < words.count {
                    let arg = words[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-p" || arg == "--package" || arg == "--from" { idx += 2; continue }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    break
                }
                continue
            }
            break
        }

        guard idx < words.count else { return false }
        let rawExec = (words[idx] as NSString).lastPathComponent.lowercased()
        let execName = String(rawExec.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: true).first ?? Substring(rawExec))
        let args = Array(words[(idx + 1)...])
        let lowerArgs = args.map { $0.lowercased() }

        if lowerArgs.contains("-v") || lowerArgs.contains("--version") || lowerArgs.contains("-h") || lowerArgs.contains("--help") {
            return false
        }

        switch execName {
        case "claude", "claude-code":
            return !lowerArgs.contains("-p")
                && !lowerArgs.contains("--print")
                && !lowerArgs.contains(where: { $0.hasPrefix("--print=") })
        case "gemini", "gemini-cli":
            return !lowerArgs.contains("-p")
                && !lowerArgs.contains("--prompt")
                && !lowerArgs.contains(where: { $0.hasPrefix("--prompt=") })
        case "codex":
            return !lowerArgs.contains("exec")
                && !lowerArgs.contains("-q")
                && !lowerArgs.contains("--quiet")
        case "opencode", "opencode-ai":
            return lowerArgs.first != "run"
        case "aider", "aider-chat":
            return true
        case "python", "python3", "ipython":
            if lowerArgs.isEmpty { return true }
            if lowerArgs.contains("-i") { return true }
            return false
        case "node":
            if lowerArgs.isEmpty { return true }
            if lowerArgs.contains("-i") || lowerArgs.contains("--interactive") { return true }
            return false
        case "deno":
            return lowerArgs.isEmpty || lowerArgs.first == "repl"
        case "psql":
            return !lowerArgs.contains("-c")
                && !lowerArgs.contains("--command")
                && !lowerArgs.contains("-f")
                && !lowerArgs.contains("--file")
        case "mysql":
            return !lowerArgs.contains("-e") && !lowerArgs.contains("--execute")
        case "sqlite3":
            if lowerArgs.contains("-batch") || lowerArgs.contains("-cmd") { return false }
            let positional = args.filter { !$0.hasPrefix("-") }
            return positional.count <= 1
        case "redis-cli":
            let flagsWithVal: Set<String> = ["-h", "-p", "-n", "-a", "-u", "--user", "--pass", "-s"]
            var i = 0
            var positionalCount = 0
            while i < args.count {
                if flagsWithVal.contains(lowerArgs[i]) { i += 2; continue }
                if args[i].hasPrefix("-") { i += 1; continue }
                positionalCount += 1
                i += 1
            }
            return positionalCount == 0
        case "mongosh":
            return !lowerArgs.contains("--eval")
                && !lowerArgs.contains("--file")
                && !lowerArgs.contains(where: { $0.hasSuffix(".js") })
        case "lldb", "gdb":
            return !lowerArgs.contains("--batch") && !lowerArgs.contains("-batch")
        case "ssh", "mosh":
            let sshFlagsWithVal: Set<String> = [
                "-b", "-c", "-d", "-e", "-f", "-i", "-j", "-l", "-m", "-o", "-p", "-q", "-r", "-s", "-w"
            ]
            var i = 0
            var positionalCount = 0
            while i < args.count {
                if sshFlagsWithVal.contains(lowerArgs[i]) { i += 2; continue }
                if args[i].hasPrefix("-") { i += 1; continue }
                positionalCount += 1
                i += 1
            }
            return positionalCount <= 1
        default:
            return false
        }
    }

    func recordSyncedDirectoryFromSFTP(_ confirmedPath: String) {
        let cleaned = confirmedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let fullNext = String(cleaned.prefix(4_096))
        let displayNext = String(cleanLabel(cleaned).prefix(64))
        if remoteDirectory != displayNext {
            remoteDirectory = displayNext
        }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            directoryChangeSeq &+= 1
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
        if remoteDirectory != displayNext {
            remoteDirectory = displayNext
        }
        if fullRemoteDirectory != fullNext {
            fullRemoteDirectory = fullNext
            directoryChangeSeq &+= 1
            if !fullNext.isEmpty {
                onRemoteDirectoryChanged?(fullNext)
            }
        }
    }

    private func schedulePostCommandDirectorySync(cdTarget: String?, delayMilliseconds: Int) {
        guard !isDemo, status == .connected else { return }
        guard cdTarget != nil || shouldLiveSyncDirectory?() == true else { return }
        directoryProbeTask?.cancel()
        let baselineSeq = directoryChangeSeq
        let expectedGen = generation
        directoryProbeTask = Task { @MainActor [weak self] in
            if delayMilliseconds > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.generation == expectedGen, self.status == .connected else { return }

            // 1. If OSC 7 / OSC 2 already updated directory after Enter was pressed, skip spawning a remote mux probe
            if self.directoryChangeSeq != baselineSeq {
                return
            }

            // 2. SSH connections: probe real foreground shell CWD via multiplexed ControlMaster
            if let activeConnection = self.connection {
                guard cdTarget != nil || self.shouldLiveSyncDirectory?() == true else { return }
                if let probed = await activeConnection.probeInteractiveDirectory(),
                   !Task.isCancelled,
                   self.generation == expectedGen,
                   !probed.isEmpty {
                    self.publishVerifiedDirectory(probed)
                    return
                }
            }

            if self.directoryChangeSeq != baselineSeq {
                return
            }

            // 3. Inspect live cursor prompt line (PowerShell `PS C:\...>`, CMD `C:\...>`, `user@host:/dir$`)
            if !self.terminal.isAlternateScreen,
               let promptPath = self.extractCurrentCursorPromptDirectory() {
                self.publishVerifiedDirectory(promptPath)
                return
            }

            // 4. Fallback for minimal prompts without OSC 7/0 (e.g. PEER_PTY zsh `% ` or `➜  dir`):
            // forward parsed `cd <target>` so SFTP resolves & verifies it via SFTP stat
            if let cdTarget {
                self.onHeuristicDirectoryChanged?(cdTarget)
            }
        }
    }

    private func extractCurrentCursorPromptDirectory() -> String? {
        let term = terminal.getTerminal()
        let col = max(0, term.buffer.x)
        guard col > 0 else { return nil }
        let fullRow = term.getLine(row: term.buffer.y)?.translateToString(trimRight: false, skipNullCellsFollowingWide: true) ?? ""
        let prefix = String(fullRow.prefix(min(fullRow.count, col + 1)))
        return Self.extractDirectoryFromPromptPrefix(prefix)
    }

    static func extractDirectoryFromPromptPrefix(_ rawPrefix: String) -> String? {
        let trimmed = SSHOutputSanitizer.clean(rawPrefix).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Windows PowerShell: `PS C:\Users\Admin\Downloads>`
        if let psMatch = trimmed.range(of: #"^PS\s+([A-Za-z]:[\\/][^\r\n>]*?)>$"#, options: .regularExpression) {
            let inner = trimmed[psMatch].dropFirst(2).dropLast().trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        // Windows CMD: `C:\Users\Admin>`
        if let cmdMatch = trimmed.range(of: #"^([A-Za-z]:[\\/][^\r\n>]*?)>$"#, options: .regularExpression) {
            let inner = String(trimmed[cmdMatch].dropLast()).trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        // Classic `[user@host /var/log]#` or `[root@db ~/app]$`
        if let bracketRegex = try? NSRegularExpression(pattern: #"^\[[^\]@]+@[^\]:\s]+\s+([~/][^\]]*)\][\$#%]$"#),
           let m = bracketRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let r = Range(m.range(at: 1), in: trimmed) {
            return String(trimmed[r]).trimmingCharacters(in: .whitespaces)
        }
        // Standard `user@host:/var/log$` or `user@host:~/app %` or `user@host ~/Downloads %`
        if let posixRegex = try? NSRegularExpression(pattern: #"^[^@\s]+@[^:\s]+(?::|\s+)([~/][^\$#%❯➜>]*?)\s*[\$#%❯➜>]$"#),
           let m = posixRegex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let r = Range(m.range(at: 1), in: trimmed) {
            let path = String(trimmed[r]).trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path
        }
        return nil
    }

    static func extractCommandAfterPrompt(fromEchoedRow rawRow: String) -> String? {
        let sanitized = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return nil }

        let lower = sanitized.lowercased()
        let sensitivePromptMarkers = [
            "password", "passphrase", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitivePromptMarkers.contains(where: { lower.contains($0) }) {
            return nil
        }

        let glyphDelimiters = ["❯", "➜", "λ", "›"]
        if let lastGlyphRange = glyphDelimiters.compactMap({ sanitized.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }) {
            let candidate = String(sanitized[lastGlyphRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return candidate.isEmpty ? nil : candidate
        }
        if let promptMatch = sanitized.range(of: #"^[^\n]*?[\$#%>]\s+"#, options: .regularExpression) {
            let candidate = String(sanitized[promptMatch.upperBound...]).trimmingCharacters(in: .whitespaces)
            return candidate.isEmpty ? nil : candidate
        }
        return nil
    }

    static func extractCDTarget(fromEchoedRow rawRow: String) -> String? {
        guard let commandLine = extractCommandAfterPrompt(fromEchoedRow: rawRow) else { return nil }
        // Split simple `;` or `&&` chains and take the last `cd` command in the submitted line
        let segments = commandLine
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var lastTarget: String?
        for segment in segments {
            guard segment == "cd" || segment.hasPrefix("cd ") || segment.hasPrefix("cd\t") else { continue }
            let rest = String(segment.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                lastTarget = "~"
                continue
            }
            let args = parseShellWords(rest)
            var idx = 0
            while idx < args.count {
                let tok = args[idx]
                if tok == "--" { idx += 1; break }
                if tok == "-P" || tok == "-L" || tok == "-e" || tok == "-@" {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < args.count else {
                lastTarget = "~"
                continue
            }
            var target = args[idx]
            if target == "$HOME" || target == "${HOME}" {
                target = "~"
            } else if target.hasPrefix("$HOME/") {
                target = "~/" + target.dropFirst(6)
            } else if target.hasPrefix("${HOME}/") {
                target = "~/" + target.dropFirst(8)
            }
            // Skip unexpanded shell variables or command substitutions
            if target.contains("$") || target.contains("`") {
                continue
            }
            lastTarget = target
        }
        return lastTarget
    }

    private static func parseShellWords(_ input: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    static func extractCommandSummary(fromEchoedRow rawRow: String) -> String? {
        let sanitized = cleanLabel(SSHOutputSanitizer.clean(rawRow))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return nil }

        let lower = sanitized.lowercased()
        let sensitivePromptMarkers = [
            "password", "passphrase", "verification code", "one-time", "otp",
            "secret", "pin:", "密码", "口令", "验证码"
        ]
        if sensitivePromptMarkers.contains(where: { lower.contains($0) }) {
            return nil
        }

        var candidate = sanitized
        // 1. Modern prompt glyphs (Oh My Zsh / Starship / p10k / Fish)
        let glyphDelimiters = ["❯", "➜", "λ", "›"]
        if let lastGlyphRange = glyphDelimiters.compactMap({ candidate.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound }) {
            candidate = String(candidate[lastGlyphRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        } else {
            // 2. Classic POSIX prompts (`user@host:~/dir$ cmd`, `[root@db ~]# cmd`, `sh-5.2$ cmd`, `host% cmd`)
            if let promptMatch = candidate.range(of: #"^[^\n]*?[\$#%>]\s+"#, options: .regularExpression) {
                candidate = String(candidate[promptMatch.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else if candidate.hasSuffix("$") || candidate.hasSuffix("#") || candidate.hasSuffix("%") || candidate.hasSuffix(">") {
                return nil
            }
        }

        guard !candidate.isEmpty else { return nil }
        let tokens = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first else { return nil }
        let executable = (first as NSString).lastPathComponent.lowercased()
        // Instant prompt-returning builtins should keep the tab in clean directory/idle state
        let instantBuiltins: Set<String> = ["cd", "pwd", "clear", "cls", "reset", "exit", "logout", "true", "false"]
        if instantBuiltins.contains(executable) {
            return nil
        }

        // Collapse excessive internal whitespace and shorten very long path arguments
        let normalizedTokens = tokens.prefix(4).map { token -> String in
            if token.hasPrefix("/") && token.count > 16 {
                return (token as NSString).lastPathComponent
            }
            return token
        }
        let summary = normalizedTokens.joined(separator: " ")
        return String(summary.prefix(Self.maxActiveCommandLength))
    }

    func showPreview() {
        guard isDemo, !previewShown else { return }
        previewShown = true
        hasStarted = true; status = .preview
        if server.peerNodeID != nil && meshLinkType == .disconnected {
            meshLinkType = .direct
        }
        latencyMilliseconds = isPeerDirect ? 5 : (server.peerNodeID != nil ? 12 : 18)
        if oscPromptDirectory.isEmpty {
            oscPromptDirectory = "~"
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

    func changeFont(by amount: CGFloat) {
        let next = min(22, max(10, fontSize + amount))
        guard next != fontSize else { return }
        fontSize = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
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
    }

    func refreshDimensions() { columns = terminal.getTerminal().cols; rows = terminal.getTerminal().rows }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) { columns = newCols; rows = newRows }
    private func handleIconTitleOSC1(_ rawTitle: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
            if nowAlt && foregroundMode != .alternateScreen {
                foregroundMode = .alternateScreen
            }
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(rawTitle))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var body = cleaned
        if let range = body.range(of: #"^[^@\s]+@[^:\s]+[:\s]+"#, options: .regularExpression) {
            body = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard !body.isEmpty else { return }
        let lower = body.lowercased()
        let idleShellNames: Set<String> = ["bash", "-bash", "zsh", "-zsh", "sh", "-sh", "fish", "-fish", "login"]
        if idleShellNames.contains(lower) {
            return
        }
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if body.hasPrefix("~") || body.hasPrefix("/") || body.hasPrefix("..") || body.hasPrefix("…") || isWindowsTitlePath {
            return
        }
        let aiHint = Self.classifyAIOSCTitle(body)
        if !nowAlt && aiHint != .none {
            setTerminalTitle(source: terminal, title: body)
            return
        }
        let stripped = Self.stripLeadingCLISpinnerPrefix(body)
        guard !stripped.isEmpty else { return }
        lastCommandSubmittedAt = .now
        if !inAlternateScreen && (foregroundMode == .interactiveCLI || Self.isInteractiveCLICommand(stripped)) {
            if foregroundMode != .interactiveCLI {
                foregroundMode = .interactiveCLI
            }
            applyInteractiveCLITitleCandidate(stripped)
        } else {
            let compact = String(stripped.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact {
                activeCommand = compact
            }
        }
        reconcileActivityTransition()
    }

    private func applyInteractiveCLITitleCandidate(_ stripped: String) {
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        enteredInteractiveCLISession = true
        let compact = String(trimmed.prefix(Self.maxActiveCommandLength))
        if !Self.isGenericInteractiveCLITitle(trimmed) {
            hasExplicitConversationTitle = true
            if activeCommand != compact {
                activeCommand = compact
            }
        } else if !hasExplicitConversationTitle && (activeCommand.isEmpty || Self.isGenericInteractiveCLITitle(activeCommand)) {
            if activeCommand != compact {
                activeCommand = compact
            }
        }
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
            if nowAlt && foregroundMode != .alternateScreen {
                foregroundMode = .alternateScreen
            }
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(title))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            let term = terminal.getTerminal()
            if !nowAlt && term.keyboardEnhancementFlags.isEmpty && !terminal.isCursorHidden && term.mouseMode == .off {
                resetToShellPrompt()
            }
            return
        }

        // Strip leading `user@host:` or `user@host ` prefixes commonly set by bash/zsh precmd
        var body = cleaned
        if let range = body.range(of: #"^[^@\s]+@[^:\s]+[:\s]+"#, options: .regularExpression) {
            body = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard !body.isEmpty else { return }

        let lower = body.lowercased()
        let idleShellNames: Set<String> = ["bash", "-bash", "zsh", "-zsh", "sh", "-sh", "fish", "-fish", "login"]
        if idleShellNames.contains(lower) {
            if !nowAlt && terminal.getTerminal().keyboardEnhancementFlags.isEmpty {
                resetToShellPrompt()
            }
            return
        }

        // Classify AI CLI OSC 0/2 idle vs busy title hints BEFORE stripping leading glyphs
        var aiHint = Self.classifyAIOSCTitle(body)

        // Directory-only title or composite `path — cmd` / `path - cmd` / `path: cmd` title
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if aiHint == .none && (body.hasPrefix("~") || body.hasPrefix("/") || isWindowsTitlePath) {
            var extractedPathPart: String?
            var extractedCmdPart: String?
            for sep in [" — ", " - ", ": "] {
                if let sepRange = body.range(of: sep) {
                    let candidatePath = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let candidateCmd = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !candidatePath.isEmpty && !candidatePath.contains(" -") {
                        extractedPathPart = candidatePath
                        extractedCmdPart = candidateCmd
                        break
                    }
                }
            }

            if let pathPart = extractedPathPart, let cmdPart = extractedCmdPart, !cmdPart.isEmpty {
                let cmdLower = cmdPart.lowercased()
                let cmdIsPath = cmdPart.hasPrefix("~") || cmdPart.hasPrefix("/") || cmdPart.hasPrefix("..") || cmdPart.hasPrefix("…")
                if !idleShellNames.contains(cmdLower) && !cmdIsPath {
                    let short = String(pathPart.prefix(64))
                    if oscPromptDirectory != short { oscPromptDirectory = short }
                    if !nowAlt {
                        publishVerifiedDirectory(pathPart)
                    }
                    body = cmdPart
                    aiHint = Self.classifyAIOSCTitle(body)
                } else {
                    let short = String(pathPart.prefix(64))
                    if oscPromptDirectory != short { oscPromptDirectory = short }
                    if !nowAlt {
                        publishVerifiedDirectory(pathPart)
                        let term = terminal.getTerminal()
                        let justSubmitted = lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false
                        let preserveActive = justSubmitted
                            || !term.keyboardEnhancementFlags.isEmpty
                            || (foregroundMode == .interactiveCLI && (terminal.isCursorHidden || oscTitleHint != .none))
                        if !preserveActive {
                            resetToShellPrompt()
                        }
                    }
                    return
                }
            } else {
                let pathPart = body.trimmingCharacters(in: .whitespaces)
                let looksLikeCommandFlag = pathPart.contains(" -")
                if !looksLikeCommandFlag {
                    let short = String(pathPart.prefix(64))
                    if oscPromptDirectory != short { oscPromptDirectory = short }
                    if !nowAlt {
                        publishVerifiedDirectory(pathPart)
                        let term = terminal.getTerminal()
                        let justSubmitted = lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false
                        let preserveActive = justSubmitted
                            || !term.keyboardEnhancementFlags.isEmpty
                            || (foregroundMode == .interactiveCLI && (terminal.isCursorHidden || oscTitleHint != .none))
                        if !preserveActive {
                            resetToShellPrompt()
                        }
                    }
                    return
                }
            }
        }

        if !nowAlt {
            switch aiHint {
            case .idle:
                let hadBusySignal = (oscTitleHint == .busy) || oscProgressBusy || sawExplicitBusySignalDuringRun
                busyTitleLeaseTask?.cancel()
                busyTitleLeaseTask = nil
                streamQuietTask?.cancel()
                streamQuietTask = nil
                if isStreamingOutput { isStreamingOutput = false }
                if foregroundMode != .interactiveCLI { foregroundMode = .interactiveCLI }
                if oscTitleHint != .idle { oscTitleHint = .idle }
                lastExplicitIdleTitleAt = .now
                let stripped = Self.stripLeadingCLISpinnerPrefix(body)
                applyInteractiveCLITitleCandidate(stripped)
                reconcileActivityTransition(explicitIdleAfterBusy: hadBusySignal)
                return

            case .busy:
                if foregroundMode != .interactiveCLI { foregroundMode = .interactiveCLI }
                if oscTitleHint != .busy { oscTitleHint = .busy }
                sawExplicitBusySignalDuringRun = true
                busyTitleLeaseTask?.cancel()
                busyTitleLeaseTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(2_200))
                    } catch {
                        return
                    }
                    guard let self, !Task.isCancelled else { return }
                    if self.oscTitleHint == .busy {
                        self.oscTitleHint = .none
                        self.reconcileActivityTransition()
                    }
                }
                let stripped = Self.stripLeadingCLISpinnerPrefix(body)
                applyInteractiveCLITitleCandidate(stripped)
                reconcileActivityTransition()
                return

            case .none:
                break
            }
        }

        // Strip leading Braille / star spinner glyphs commonly animated at 10-15Hz in AI CLI OSC titles
        body = Self.stripLeadingCLISpinnerPrefix(body)
        guard !body.isEmpty else { return }

        if !nowAlt && (foregroundMode == .interactiveCLI || Self.isInteractiveCLICommand(body)) {
            if foregroundMode == .shellPrompt || foregroundMode == .batchCommand {
                foregroundMode = .interactiveCLI
            }
            applyInteractiveCLITitleCandidate(body)
        } else {
            let compact = String(body.prefix(Self.maxActiveCommandLength))
            if activeCommand != compact {
                activeCommand = compact
            }
        }
        reconcileActivityTransition()
    }

    static func classifyAIOSCTitle(_ rawBody: String) -> OSCTitleActivityHint {
        let trimmed = rawBody.drop(while: \.isWhitespace)
        guard let firstScalar = trimmed.unicodeScalars.first else { return .none }
        let v = firstScalar.value
        // Leading Idle / Waiting AI Glyph (`✳` Claude Code idle, `✱`, `◇` Gemini Ready, `✋` Gemini Action Required)
        if v == 0x2733 || v == 0x2731 || v == 0x25C7 || v == 0x270B {
            return .idle
        }
        // Leading Busy AI Glyph (`◐`..`◕`, `◴`..`◷`, Braille `U+2800...U+28FF`, `✦`, `✧`, `✶`, `✻`, `✽`, `✢`, `⏳`, `⌛`, `🔄`, `⏲`)
        if (0x25D0...0x25D5).contains(v)
            || (0x25F4...0x25F7).contains(v)
            || (0x2800...0x28FF).contains(v)
            || v == 0x2726 || v == 0x2727 || v == 0x2736 || v == 0x273B || v == 0x273D || v == 0x2722
            || v == 0x23F3 || v == 0x231B || v == 0x1F504 || v == 0x23F2 {
            return .busy
        }
        if rawBody.contains(" - Ready") || rawBody.contains("Action Required") {
            return .idle
        }
        return .none
    }

    static func stripLeadingCLISpinnerPrefix(_ raw: String) -> String {
        let scalarPrefixes: Set<UInt32> = [
            0x2733, 0x2731, 0x25C7, 0x270B, // ✳, ✱, ◇, ✋
            0x2726, 0x2727, 0x2736, 0x273B, 0x273D, 0x2722, // ✦, ✧, ✶, ✻, ✽, ✢
            0x23F3, 0x231B, 0x1F504, 0x23F2, // ⏳, ⌛, 🔄, ⏲
            0x00B7, 0x2022, 0xFE0E, 0xFE0F // ·, •, VS15, VS16
        ]
        var sub = Substring(raw).drop(while: { ch in
            if ch.isWhitespace { return true }
            return ch.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return scalarPrefixes.contains(v)
                    || (0x25D0...0x25D5).contains(v)
                    || (0x25F4...0x25F7).contains(v)
                    || (0x2800...0x28FF).contains(v)
            }
        })
        if sub.hasPrefix("- ") || sub.hasPrefix("— ") {
            sub = sub.dropFirst(2).drop(while: \.isWhitespace)
        }
        return String(sub)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // Receiving OSC 7 from shell precmd confirms the foreground command finished and returned to prompt,
        // unless an interactive AI CLI is actively running or was just launched in preexec.
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
        }
        if !nowAlt {
            let term = terminal.getTerminal()
            let justSubmittedInteractive = foregroundMode == .interactiveCLI
                && (lastCommandSubmittedAt.map { ContinuousClock.now - $0 < .milliseconds(450) } ?? false)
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
            let rawPath: String
            if let url = URL(string: directory), url.scheme?.lowercased() == "file" {
                rawPath = url.path
            } else {
                rawPath = directory
            }
            publishVerifiedDirectory(rawPath)
        } else {
            remoteDirectory = ""
            fullRemoteDirectory = ""
        }
    }

    func resolveCurrentRemoteDirectory() async -> String? {
        if isDemo {
            if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
            if !oscPromptDirectory.isEmpty { return oscPromptDirectory }
            return "/srv/app"
        }
        if status == .connected, let activeConnection = connection {
            if let probed = await activeConnection.probeInteractiveDirectory(), !probed.isEmpty {
                publishVerifiedDirectory(probed)
                return probed
            }
        }
        if !fullRemoteDirectory.isEmpty { return fullRemoteDirectory }
        if let promptPath = extractCurrentCursorPromptDirectory() {
            publishVerifiedDirectory(promptPath)
            return promptPath
        }
        return !oscPromptDirectory.isEmpty ? oscPromptDirectory : nil
    }

    func insertEscapedPath(_ path: String) {
        guard status == .connected && terminal.acceptsShellInput else { return }
        let escaped = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' "
        terminal.send(source: terminal, data: Array(escaped.utf8)[...])
        terminal.window?.makeFirstResponder(terminal)
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard status == .connected else { return }
        latencyProbeTask?.cancel(); latencyProbeTask = nil
        latencyMilliseconds = nil
        meshLinkType = .disconnected
        lastCommandSubmittedAt = nil
        streamQuietTask?.cancel(); streamQuietTask = nil
        busyTitleLeaseTask?.cancel(); busyTitleLeaseTask = nil
        progressTimeoutTask?.cancel(); progressTimeoutTask = nil
        foregroundMode = .shellPrompt
        oscTitleHint = .none
        oscProgressBusy = false
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = ""
        activeCommand = ""
        hasExplicitConversationTitle = false
        enteredInteractiveCLISession = false
        isStreamingOutput = false
        inAlternateScreen = false
        status = exitCode == 0 ? .ended : .failed
        message = exitCode == 0 ? "" : "SSH 会话已中断，输出已保留。"
        terminal.acceptsShellInput = false
        connection?.cancel(); connection = nil
        terminal.feed(text: "\r\n\u{1b}[90m会话已结束。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
        reconcileActivityTransition()
    }
}


struct SSHTerminalPane: View {
    let session: SSHTerminalSession
    @ObservedObject private var canvasState: SSHTerminalSession.CanvasViewState
    let hostState: HostState
    var tabs: [SSHTerminalSession] = []
    var availableServers: [ServerDefinition] = []
    var monitorCollapsed = false
    var sftpExpanded = false
    var visibleColumns: [WorkspaceColumn] = [.monitor, .terminal]
    var columnOrder: [WorkspaceColumn] = WorkspaceColumn.defaultOrder
    var toggleMonitorCollapsed: () -> Void = {}
    var toggleSFTP: () -> Void = {}
    var moveColumn: (Int) -> Void = { _ in }
    var setColumnPlacement: (WorkspaceColumnPlacement) -> Void = { _ in }
    var setColumnPreset: ([WorkspaceColumn]) -> Void = { _ in }
    var selectTab: (UUID) -> Void = { _ in }
    var closeTab: (UUID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: ((UUID) -> Void)?
    var openServerTab: (UUID) -> Void = { _ in }
    let connect: () -> Void
    let collapse: () -> Void
    var showsPin: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        session: SSHTerminalSession,
        hostState: HostState,
        tabs: [SSHTerminalSession] = [],
        availableServers: [ServerDefinition] = [],
        monitorCollapsed: Bool = false,
        sftpExpanded: Bool = false,
        visibleColumns: [WorkspaceColumn] = [.monitor, .terminal],
        columnOrder: [WorkspaceColumn] = WorkspaceColumn.defaultOrder,
        toggleMonitorCollapsed: @escaping () -> Void = {},
        toggleSFTP: @escaping () -> Void = {},
        moveColumn: @escaping (Int) -> Void = { _ in },
        setColumnPlacement: @escaping (WorkspaceColumnPlacement) -> Void = { _ in },
        setColumnPreset: @escaping ([WorkspaceColumn]) -> Void = { _ in },
        selectTab: @escaping (UUID) -> Void = { _ in },
        closeTab: @escaping (UUID) -> Void = { _ in },
        addSameServerTab: @escaping () -> Void = {},
        openTabInCurrentDirectory: ((UUID) -> Void)? = nil,
        openServerTab: @escaping (UUID) -> Void = { _ in },
        connect: @escaping () -> Void,
        collapse: @escaping () -> Void,
        showsPin: Bool = false
    ) {
        self.session = session
        self.canvasState = session.canvasState
        self.hostState = hostState
        self.tabs = tabs
        self.availableServers = availableServers
        self.monitorCollapsed = monitorCollapsed
        self.sftpExpanded = sftpExpanded
        self.visibleColumns = visibleColumns
        self.columnOrder = columnOrder
        self.toggleMonitorCollapsed = toggleMonitorCollapsed
        self.toggleSFTP = toggleSFTP
        self.moveColumn = moveColumn
        self.setColumnPlacement = setColumnPlacement
        self.setColumnPreset = setColumnPreset
        self.selectTab = selectTab
        self.closeTab = closeTab
        self.addSameServerTab = addSameServerTab
        self.openTabInCurrentDirectory = openTabInCurrentDirectory
        self.openServerTab = openServerTab
        self.connect = connect
        self.collapse = collapse
        self.showsPin = showsPin
    }

    private var effectiveTabs: [SSHTerminalSession] {
        tabs.isEmpty ? [session] : tabs
    }
    private var appIsDark: Bool { colorScheme == .dark }
    private var isDark: Bool { canvasState.colorTheme.resolvesDark(appIsDark: appIsDark) }
    private var canvasColor: Color {
        Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(theme: canvasState.colorTheme, appIsDark: appIsDark))
    }
    private var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
    }
    private var secondary: Color {
        isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
    }
    private var mint: Color {
        isDark ? Color(red: 0.49, green: 0.89, blue: 0.68) : Color(red: 0.08, green: 0.51, blue: 0.34)
    }
    private var lineSeparator: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
    }
    private var pillBackground: Color {
        isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
    }

    var body: some View {
        ZStack {
            TerminalGlass(isDark: isDark)
                .equatable()
            canvasColor.opacity(reduceTransparency ? 1 : (isDark ? 0.93 : 0.96))
            VStack(spacing: 0) {
                TerminalTopToolbar(
                    session: session,
                    workspaceHostID: hostState.server.id,
                    effectiveTabs: effectiveTabs,
                    availableServers: availableServers,
                    monitorCollapsed: monitorCollapsed,
                    sftpExpanded: sftpExpanded,
                    visibleColumns: visibleColumns,
                    columnOrder: columnOrder,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    toggleMonitorCollapsed: toggleMonitorCollapsed,
                    toggleSFTP: toggleSFTP,
                    moveColumn: moveColumn,
                    setColumnPlacement: setColumnPlacement,
                    setColumnPreset: setColumnPreset,
                    selectTab: selectTab,
                    closeTab: closeTab,
                    addSameServerTab: addSameServerTab,
                    openTabInCurrentDirectory: openTabInCurrentDirectory ?? { _ in },
                    openServerTab: openServerTab,
                    connect: connect,
                    collapse: collapse
                )
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }

                TerminalMultilinePasteSlot(
                    session: session,
                    isDark: isDark,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator
                )

                ZStack(alignment: .bottomTrailing) {
                    if canvasState.hasStarted {
                        TerminalEmulatorSurface(sessionID: session.id, view: session.terminal)
                            .equatable()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    } else {
                        emptyState
                    }

                    TerminalFloatingOverlayPills(
                        session: session,
                        isDark: isDark,
                        primaryText: primaryText,
                        mint: mint,
                        pillBackground: pillBackground,
                        lineSeparator: lineSeparator,
                        reduceMotion: reduceMotion,
                        connect: connect
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                TerminalBottomStatusBar(
                    session: session,
                    hostState: hostState,
                    monitorCollapsed: monitorCollapsed,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: mint,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion
                )
            }
        }
        .foregroundStyle(primaryText)
        .ignoresSafeArea()
        .onChange(of: colorScheme) { _, next in
            session.refreshAppearance(isDark: next == .dark)
        }
        .onChange(of: session.id) { _, _ in
            session.refreshAppearance(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
        .onChange(of: tabs.map(\.id)) { _, _ in
            bindTabShortcuts()
        }
        .onAppear {
            session.refreshAppearance(isDark: colorScheme == .dark)
            bindTabShortcuts()
        }
    }

    private func bindTabShortcuts() {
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
                closeTab(session.id)
            case .stepTab(let delta):
                let list = effectiveTabs
                guard list.count > 1,
                      let currentIdx = list.firstIndex(where: { $0.id == session.id }) else { return }
                let nextIdx = (currentIdx + delta % list.count + list.count) % list.count
                let target = list[nextIdx]
                target.markRead()
                selectTab(target.id)
            case .selectIndex(let oneBased):
                let list = effectiveTabs
                guard !list.isEmpty else { return }
                let targetIdx = oneBased == 9 ? (list.count - 1) : (oneBased - 1)
                guard list.indices.contains(targetIdx) else { return }
                let target = list[targetIdx]
                target.markRead()
                selectTab(target.id)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal").font(.system(size: 24, weight: .light)).foregroundStyle(secondary)
            Text("连接到 " + cleanLabel(session.server.displayName)).font(.system(size: 13, weight: .medium))
            Text(session.isDemo ? "演示终端不会连接服务器" : (session.isPeerDirect ? "通过加密直连通道接入对端终端（无需配置 SSHD）" : "使用此服务器已保存的 SSH 配置"))
                .font(.system(size: 11)).foregroundStyle(secondary)
            Button(session.isDemo ? "预览终端" : (session.isPeerDirect ? "打开直连终端" : "连接 SSH"), action: connect)
                .buttonStyle(.bordered).tint(mint).controlSize(.regular)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TerminalTopToolbar: View {
    @ObservedObject var session: SSHTerminalSession
    let workspaceHostID: UUID
    let effectiveTabs: [SSHTerminalSession]
    let availableServers: [ServerDefinition]
    let monitorCollapsed: Bool
    let sftpExpanded: Bool
    let visibleColumns: [WorkspaceColumn]
    let columnOrder: [WorkspaceColumn]
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let toggleMonitorCollapsed: () -> Void
    let toggleSFTP: () -> Void
    let moveColumn: (Int) -> Void
    let setColumnPlacement: (WorkspaceColumnPlacement) -> Void
    let setColumnPreset: ([WorkspaceColumn]) -> Void
    let selectTab: (UUID) -> Void
    let closeTab: (UUID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (UUID) -> Void
    let openServerTab: (UUID) -> Void
    let connect: () -> Void
    let collapse: () -> Void

    private var chipWidth: CGFloat {
        switch effectiveTabs.count {
        case ...2: return 168
        case 3: return 150
        default: return 132
        }
    }

    private var tabsContentWidth: CGFloat {
        let count = effectiveTabs.count
        guard count > 0 else { return 0 }
        return CGFloat(count) * chipWidth + CGFloat(max(0, count - 1)) * 5 + 2
    }

    private func shortcutLabel(forIndex index: Int, total: Int) -> String? {
        guard total > 1 else { return nil }
        if index < 8 {
            return "⌘\(index + 1)"
        }
        if index == total - 1 {
            return "⌘9"
        }
        return nil
    }

    var body: some View {
        let serverTabCounts: [UUID: Int] = {
            var counts: [UUID: Int] = [:]
            for t in effectiveTabs {
                counts[t.server.id, default: 0] += 1
            }
            return counts
        }()
        let sameServerOrdinals: [UUID: Int] = {
            var seenPerServer: [UUID: Int] = [:]
            var ordinals: [UUID: Int] = [:]
            for t in effectiveTabs {
                let next = (seenPerServer[t.server.id] ?? 0) + 1
                seenPerServer[t.server.id] = next
                ordinals[t.id] = next
            }
            return ordinals
        }()
        let hasMultipleServersInBar: Bool = {
            guard let firstID = effectiveTabs.first?.server.id else { return false }
            return effectiveTabs.contains { $0.server.id != firstID }
        }()

        HStack(spacing: 6) {
            Button(action: toggleMonitorCollapsed) {
                Image(systemName: monitorCollapsed ? "arrow.right.to.line" : "arrow.left.to.line")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(monitorCollapsed ? mint : secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help(monitorCollapsed ? "展开左侧服务器监控面板" : "收起左侧监控面板（推宽终端）")
            .accessibilityLabel(monitorCollapsed ? "展开左侧监控" : "收起左侧监控")

            lineSeparator.frame(width: 1, height: 14)

            HStack(spacing: 3) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) {
                            ForEach(Array(effectiveTabs.enumerated()), id: \.element.id) { index, tab in
                                if index > 0 {
                                    let prevTab = effectiveTabs[index - 1]
                                    let hideDivider = (prevTab.id == session.id) || (tab.id == session.id)
                                    lineSeparator
                                        .opacity(hideDivider ? 0 : 0.85)
                                        .frame(width: 1, height: 13)
                                }
                                TerminalTabChip(
                                    tab: tab,
                                    chipWidth: chipWidth,
                                    totalTabCount: effectiveTabs.count,
                                    sameServerTabCount: serverTabCounts[tab.server.id] ?? 1,
                                    sameServerOrdinal: sameServerOrdinals[tab.id] ?? 1,
                                    isWorkspaceServer: tab.server.id == workspaceHostID,
                                    hasMultipleServersInBar: hasMultipleServersInBar,
                                    shortcutLabel: shortcutLabel(forIndex: index, total: effectiveTabs.count),
                                    isSelected: tab.id == session.id,
                                    isDark: isDark,
                                    mint: mint,
                                    primaryText: primaryText,
                                    secondary: secondary,
                                    reduceMotion: reduceMotion,
                                    select: {
                                        tab.markRead()
                                        selectTab(tab.id)
                                    },
                                    openTabInCurrentDirectory: { openTabInCurrentDirectory(tab.id) },
                                    addSameServerTab: {
                                        if tab.id != session.id {
                                            tab.markRead()
                                            selectTab(tab.id)
                                        }
                                        addSameServerTab()
                                    },
                                    reconnectTab: {
                                        tab.markRead()
                                        selectTab(tab.id)
                                        tab.start(focusOnConnect: true)
                                    },
                                    closeOtherTabs: {
                                        let otherIDs = effectiveTabs.filter { $0.id != tab.id }.map(\.id)
                                        if tab.id != session.id {
                                            tab.markRead()
                                            selectTab(tab.id)
                                        }
                                        for otherID in otherIDs {
                                            closeTab(otherID)
                                        }
                                    },
                                    close: { closeTab(tab.id) }
                                )
                                .id(tab.id)
                            }
                        }
                        .padding(.vertical, 5)
                    }
                    .frame(maxWidth: tabsContentWidth, alignment: .leading)
                    .onChange(of: session.id) { _, activeID in
                        session.markRead()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                            proxy.scrollTo(activeID, anchor: .center)
                        }
                    }
                }

                HStack(spacing: 1) {
                    Button(action: addSameServerTab) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(secondary)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("在当前服务器（\(cleanLabel(session.server.displayName))）再开一个终端标签页（⌘T）")
                    .accessibilityLabel("当前服务器新开终端")

                    Menu {
                        Section("选择服务器打开终端（同步切换左侧监控）") {
                            ForEach(availableServers.isEmpty ? [session.server] : availableServers) { server in
                                Button {
                                    openServerTab(server.id)
                                } label: {
                                    HStack {
                                        Text(cleanLabel(server.displayName))
                                        if server.id == session.server.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 10, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7, weight: .bold))
                        }
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("选择其他服务器打开终端标签页")
                    .accessibilityLabel("打开其他服务器终端")
                }
                .fixedSize()

                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            lineSeparator.frame(width: 1, height: 14)

            HStack(spacing: 2) {
                if !session.isDemo && session.status != .connected && session.status != .preview {
                    TerminalConnectionActionButton(
                        session: session,
                        mint: mint,
                        secondary: secondary,
                        connect: connect
                    )
                }

                Button(action: session.findInOutput) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(!session.hasStarted)
                .help("查找输出（⌘F）")
                .accessibilityLabel("查找终端输出")

                Button(action: toggleSFTP) {
                    Image(systemName: sftpExpanded ? "folder.fill" : "folder")
                        .foregroundStyle(sftpExpanded ? mint : secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(sftpExpanded ? "收起 SFTP 文件面板" : "打开此服务器的 SFTP 文件管理")
                .accessibilityLabel(sftpExpanded ? "收起 SFTP 文件面板" : "打开 SFTP 文件面板")

                appearanceMenu

                if visibleColumns.count >= 2 {
                    WorkspaceColumnLayoutMenu(
                        column: .terminal,
                        currentOrder: columnOrder,
                        visibleColumns: visibleColumns,
                        tint: secondary,
                        onMove: moveColumn,
                        onSelectPlacement: setColumnPlacement,
                        onSelectPreset: setColumnPreset
                    )
                }

                Button(action: collapse) {
                    Image(systemName: "chevron.right.2")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("收起终端面板（后台保持连接）")
                .accessibilityLabel("收起终端面板")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private var appearanceMenu: some View {
        Menu {
            if session.status == .connected || session.status == .connecting {
                let statusPrefix = session.status == .connecting ? "正在连接" : "已连接"
                let linkKind = session.connectionModeLabel
                let rttSuffix = session.latencyMilliseconds.map { " (\($0) ms)" } ?? ""
                Text("\(statusPrefix) · \(linkKind)\(rttSuffix)")
                Button {
                    openTabInCurrentDirectory(session.id)
                } label: {
                    Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
                }
                Button(role: .destructive) {
                    session.stop()
                } label: {
                    Label(session.isPeerDirect ? "断开当前直连连接" : "断开当前 SSH 连接", systemImage: "bolt.slash")
                }
                Divider()
            } else if !session.isDemo {
                Button(action: connect) {
                    Label("重新连接终端", systemImage: "bolt.fill")
                }
                Divider()
            } else if session.status == .preview {
                Button {
                    openTabInCurrentDirectory(session.id)
                } label: {
                    Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
                }
                Divider()
            }
            Section("终端配色方案") {
                ForEach(TerminalColorTheme.allCases) { item in
                    Button {
                        session.selectTheme(item)
                    } label: {
                        HStack {
                            Text(item.title)
                            if session.colorTheme == item {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Section("终端字体（适配 Oh My Zsh / p10k 图标）") {
                ForEach(SSHTerminalAppearance.availableFontOptions()) { option in
                    Button {
                        session.selectFontFamily(option.id)
                    } label: {
                        HStack {
                            Text(option.title)
                            if session.fontFamily == option.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Divider()
            Button("放大字号  ⌘+") { session.changeFont(by: 1) }
            Button("缩小字号  ⌘−") { session.changeFont(by: -1) }
            Button("恢复默认字号 (\(Int(SSHTerminalAppearance.defaultFontSize))pt)  ⌘0", action: session.resetFont)
            Divider()
            Toggle("将 Option 作为 Meta 键", isOn: Binding(
                get: { session.optionAsMeta },
                set: { enabled in
                    if session.optionAsMeta != enabled {
                        session.toggleOptionAsMeta()
                    }
                }
            ))
            Toggle("粘贴多行命令前确认", isOn: Binding(
                get: { session.confirmMultilinePaste },
                set: { enabled in
                    if session.confirmMultilinePaste != enabled {
                        session.toggleConfirmMultilinePaste()
                    }
                }
            ))
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(session.colorTheme == .adaptive ? secondary : mint)
                .frame(width: 24, height: 24)
                .overlay(alignment: .bottomTrailing) {
                    if session.status == .connected {
                        Circle()
                            .fill(mint)
                            .frame(width: 5, height: 5)
                            .padding(2.5)
                    }
                }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("终端会话控制、配色与字体选项")
        .accessibilityLabel("终端会话与外观设置")
    }
}

private struct TerminalMultilinePasteSlot: View {
    @ObservedObject var session: SSHTerminalSession
    let isDark: Bool
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        if let pending = session.pendingMultilinePaste {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("确认粘贴 \(pending.lineCount) 行内容到终端？")
                        .font(.system(size: 10.5, weight: .semibold))
                    if !pending.preview.isEmpty {
                        Text(pending.preview)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)
                Button("粘贴") {
                    session.confirmPendingMultilinePaste()
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.mini)

                Button("粘贴且不再提示") {
                    session.confirmPendingMultilinePaste(disableFuturePrompts: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("取消") {
                    session.cancelPendingMultilinePaste()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(isDark ? 0.12 : 0.09))
            .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
        }
    }
}

private struct TerminalFloatingOverlayPills: View {
    @ObservedObject var session: SSHTerminalSession
    let isDark: Bool
    let primaryText: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connect: () -> Void

    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && session.hasStarted && (session.status == .ended || session.status == .failed)
    }

    var body: some View {
        HStack(spacing: 8) {
            if isDisconnectedAfterStart {
                Button(action: connect) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                        Text(session.status == .failed ? "连接已中断 · 点击重连" : "会话已结束 · 点击重连")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .foregroundStyle(isDark ? Color.white : primaryText)
                    .background(mint.opacity(isDark ? 0.22 : 0.14), in: Capsule())
                    .overlay { Capsule().strokeBorder(mint.opacity(0.55), lineWidth: 0.75) }
                }
                .buttonStyle(.plain)
                .help("立即重新连接 SSH 终端（或直接按回车键）")
                .accessibilityLabel("重新连接终端")
                .transition(.opacity)
            }

            if session.historyOffset > 0 {
                Button(action: session.returnToLatest) {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.down")
                        Text(session.hasNewOutput ? "有新输出 · 返回最新" : "返回最新")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .foregroundStyle(primaryText)
                    .background(pillBackground, in: Capsule())
                    .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                }
                .buttonStyle(.plain)
                .help("返回最新输出并恢复跟随")
                .accessibilityLabel(session.hasNewOutput ? "有新输出，返回最新" : "返回最新输出")
                .transition(.opacity)
            }
        }
        .padding(.trailing, 16)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.historyOffset > 0 || isDisconnectedAfterStart)
    }
}

private struct TerminalBottomStatusBar: View {
    @ObservedObject var session: SSHTerminalSession
    let hostState: HostState
    let monitorCollapsed: Bool
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    private var warmAmber: Color {
        Color(red: 0.98, green: 0.62, blue: 0.22)
    }
    private var skyBlue: Color {
        Color(red: 0.33, green: 0.68, blue: 0.98)
    }

    var body: some View {
        HStack(spacing: 8) {
            SSHLightningStatusIndicator(
                session: session,
                primaryText: primaryText,
                mint: mint,
                secondary: secondary,
                reduceMotion: reduceMotion
            )

            if monitorCollapsed {
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    CollapsedMonitorTelemetryStrip(
                        hostState: hostState,
                        now: context.date,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }
                .transition(.opacity)
            }

            Spacer(minLength: 6)

            HStack(spacing: 8) {
                foregroundActivityStatusPill

                if session.historyOffset > 0 {
                    Text("历史 · 距最新 \(session.historyOffset) 行")
                        .foregroundStyle(mint)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if session.hasStarted {
                    Text("\(session.columns) × \(session.rows)")
                        .monospacedDigit()
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .overlay(alignment: .top) { lineSeparator.frame(height: 0.5) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: monitorCollapsed)
    }

    @ViewBuilder
    private var foregroundActivityStatusPill: some View {
        switch session.tabActivityState {
        case .runningCommand:
            HStack(spacing: 4) {
                Circle()
                    .fill(warmAmber)
                    .frame(width: 5.5, height: 5.5)
                Text("运行中\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(warmAmber)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .interactiveIdle:
            HStack(spacing: 3.5) {
                Text("✦")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(skyBlue)
                Text("待输入\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(skyBlue)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .interactiveTUI:
            HStack(spacing: 4) {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
                Text("全屏交互\(session.activeCommand.isEmpty ? "" : " · " + session.activeCommand)")
                    .foregroundStyle(MonitorColor.blue)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 190, alignment: .trailing)

        case .idlePrompt:
            Text("空闲")
                .foregroundStyle(secondary)
                .fixedSize(horizontal: true, vertical: false)

        case .unstarted, .connecting, .abnormal:
            EmptyView()
        }
    }
}

private struct CollapsedMonitorTelemetryStrip: View {
    @ObservedObject var hostState: HostState
    let now: Date
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color

    var body: some View {
        let hasLiveOrCached = hostState.isDemo || hostState.isMonitoring || hostState.snapshot != nil
        if hasLiveOrCached {
            let fresh = hostState.isDemo || (hostState.isMonitoring && !hostState.isStale(at: now))
            let cpuVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 24.6)
                : hostState.snapshot?.cpu?.overallPercent
            let memUsage = hostState.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil }
            let memVal: Double? = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 38.2)
                : memUsage?.usedPercent
            let cpuPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [98.0, 99.0, 100.0, 99.0, 100.0, 100.0]
                        : [18.0, 17.0, 22.0, 20.0, 25.0, 19.0, 23.0, 26.0, 22.0, 24.6],
                    endingAt: now
                )
                : hostState.cpuHistory
            let memPoints: [MetricPoint] = hostState.isDemo
                ? HostState.demoSparklinePoints(
                    hostState.demoMaximum
                        ? [99.0, 100.0, 100.0, 100.0, 100.0, 100.0]
                        : [36.5, 36.8, 37.1, 37.4, 37.9, 38.0, 38.1, 38.2],
                    endingAt: now
                )
                : hostState.memoryHistory
            let cpuChartColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let cpuValueColor: Color = !fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint)
            let memChartColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : MonitorColor.blue)
            let memValueColor: Color = !fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : primaryText)
            let upText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "1.2 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.transmitBytesPerSecond)
            let downText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "8.6 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.receiveBytesPerSecond)

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("CPU")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: cpuPoints, color: cpuChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(cpuVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(cpuValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(cpuVal.map { "CPU 使用率 \(MetricFormat.percent($0))" } ?? "CPU 使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 4) {
                    Text("内存")
                        .foregroundStyle(secondary)
                        .fixedSize()
                    Sparkline(points: memPoints, color: memChartColor, ceiling: 100, lineWidth: 1.25, showBaseline: true)
                        .frame(width: 54, height: 13)
                    Text(MetricFormat.percent(memVal))
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(memValueColor)
                        .frame(width: 44, alignment: .trailing)
                }
                .help(memUsage.map { "已用 \(MetricFormat.bytes($0.usedBytes)) / 总量 \(MetricFormat.bytes($0.totalBytes))" } ?? "内存使用率")

                lineSeparator.frame(width: 1, height: 11)

                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 8, weight: .semibold))
                        Text(upText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? mint : secondary)

                    HStack(spacing: 2) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 8, weight: .semibold))
                        Text(downText)
                            .monospacedDigit()
                            .frame(width: 58, alignment: .trailing)
                    }
                    .foregroundStyle(fresh ? MonitorColor.blue : secondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background((isDark ? Color.white : Color.black).opacity(0.045), in: Capsule())
        } else {
            Button {
                hostState.connectSelected?()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.fill").font(.system(size: 7.5))
                    Text(hostState.connecting ? "正在连接监控…" : "开启实时监控指标")
                }
                .foregroundStyle(hostState.connecting ? MonitorColor.copper : mint)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(mint.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(hostState.connecting)
            .help("开启 \(cleanLabel(hostState.title)) 的 CPU / 内存 / 网络实时采集")
        }
    }
}

private struct TerminalTabChip: View {
    @ObservedObject var tab: SSHTerminalSession
    let chipWidth: CGFloat
    let totalTabCount: Int
    let sameServerTabCount: Int
    let sameServerOrdinal: Int
    let isWorkspaceServer: Bool
    let hasMultipleServersInBar: Bool
    let shortcutLabel: String?
    let isSelected: Bool
    let isDark: Bool
    let mint: Color
    let primaryText: Color
    let secondary: Color
    let reduceMotion: Bool
    let select: () -> Void
    let openTabInCurrentDirectory: () -> Void
    let addSameServerTab: () -> Void
    let reconnectTab: () -> Void
    let closeOtherTabs: () -> Void
    let close: () -> Void
    @State private var hovered = false
    @State private var closeHovered = false

    private var activityState: SSHTerminalSession.TabActivityState {
        tab.tabActivityState
    }
    private var isAbnormal: Bool {
        activityState == .abnormal
    }
    private var coralRed: Color {
        Color(red: 0.95, green: 0.37, blue: 0.37)
    }
    private var skyBlue: Color {
        Color(red: 0.33, green: 0.68, blue: 0.98)
    }
    private var warmAmber: Color {
        Color(red: 0.98, green: 0.62, blue: 0.22)
    }
    private var showsUnreadCompletionHighlight: Bool {
        !isSelected
            && tab.hasCompletedUnreadTask
            && (activityState == .interactiveIdle || activityState == .idlePrompt)
    }
    private var tooltipServerTitle: String {
        guard sameServerTabCount > 1 else { return tab.tabServerTitle }
        let badgeIndex = tab.instanceNumber > 1 ? tab.instanceNumber : sameServerOrdinal
        return "\(tab.tabServerTitle) #\(badgeIndex)"
    }
    private func isPathLabel(_ primary: String) -> Bool {
        guard tab.activeCommand.isEmpty else { return false }
        return primary.hasPrefix("~/") || primary.hasPrefix("/") || primary.contains("\\")
    }
    private var surfaceFill: Color {
        if isSelected {
            return isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.065)
        }
        if showsUnreadCompletionHighlight {
            return hovered ? mint.opacity(0.12) : mint.opacity(0.08)
        }
        if hovered {
            return isDark ? Color.white.opacity(0.048) : Color.black.opacity(0.038)
        }
        return .clear
    }
    private var borderStroke: Color {
        if showsUnreadCompletionHighlight {
            return mint.opacity(0.24)
        }
        guard isSelected else { return .clear }
        if isAbnormal {
            return coralRed.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.075)
    }
    private var activeUnderlineTint: Color {
        switch activityState {
        case .abnormal:
            return coralRed
        case .connecting, .runningCommand:
            return warmAmber
        case .interactiveIdle:
            return skyBlue
        case .interactiveTUI:
            return MonitorColor.blue
        case .idlePrompt, .unstarted:
            return mint
        }
    }

    var body: some View {
        let label = tab.tabDisplayLabel(
            ordinal: sameServerOrdinal,
            sameServerCount: sameServerTabCount,
            isWorkspaceServer: isWorkspaceServer,
            hasMultipleServersInBar: hasMultipleServersInBar
        )

        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 5) {
                    statusIndicator
                        .frame(width: 14, height: 14, alignment: .center)

                    HStack(spacing: 3.5) {
                        if let badge = label.badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(secondary.opacity(0.75))
                                .fixedSize()
                        }

                        if let serverPrefix = label.serverPrefix {
                            Text(serverPrefix)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(secondary.opacity(0.72))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("·")
                                .font(.system(size: 10))
                                .foregroundStyle(secondary.opacity(0.45))
                                .fixedSize()
                        }

                        Text(label.primary)
                            .font(.system(size: 11.5, weight: isSelected ? .medium : .regular, design: label.isMonospaced ? .monospaced : .default))
                            .foregroundStyle(isSelected ? primaryText : secondary.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(isPathLabel(label.primary) ? .middle : .tail)
                            .layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltipText)

            ZStack {
                if hovered {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(closeHovered ? primaryText : secondary.opacity(0.78))
                            .frame(width: 15, height: 15)
                            .background(
                                Circle()
                                    .fill(closeHovered ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.09)) : .clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { closeHovered = $0 }
                    .help("关闭标签页并断开此连接（⌘W）")
                    .accessibilityLabel("关闭并断开 \(tab.tabServerTitle) 标签页")
                } else if let shortcutLabel {
                    Text(shortcutLabel)
                        .font(.system(size: 9, weight: .regular, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(secondary.opacity(isSelected ? 0.50 : 0.34))
                        .lineLimit(1)
                }
            }
            .frame(width: 18, height: 18, alignment: .center)
            .padding(.trailing, 5)
        }
        .frame(width: chipWidth, height: 27)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(surfaceFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 0.65)
        }
        .overlay(alignment: .bottom) {
            if isSelected {
                Capsule()
                    .fill(activeUnderlineTint.opacity(isDark ? 0.85 : 0.92))
                    .frame(height: 1.5)
                    .padding(.horizontal, 9)
            }
        }
        .onHover { isHovering in
            hovered = isHovering
            if !isHovering { closeHovered = false }
        }
        .contextMenu {
            Button {
                openTabInCurrentDirectory()
            } label: {
                Label("在当前路径新开标签页", systemImage: "plus.rectangle.on.folder")
            }
            Button {
                addSameServerTab()
            } label: {
                Label("新建空白标签页", systemImage: "plus.square.on.square")
            }
            Divider()
            if let currentPath = tab.currentWorkingDirectoryForNewTab, !currentPath.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(currentPath, forType: .string)
                } label: {
                    Label("复制当前远程路径", systemImage: "doc.on.doc")
                }
            }
            Button {
                tab.clearScreen()
            } label: {
                Label("清屏并清空回滚", systemImage: "eraser")
            }
            .disabled(!tab.hasStarted)
            if !tab.isDemo && (tab.status == .ended || tab.status == .failed || tab.status == .idle) {
                Button {
                    reconnectTab()
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                }
            }
            Divider()
            if totalTabCount > 1 {
                Button(role: .destructive) {
                    closeOtherTabs()
                } label: {
                    Label("关闭其他标签页", systemImage: "xmark.square")
                }
            }
            Button(role: .destructive) {
                close()
            } label: {
                Label("关闭标签页", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if tab.bellActive {
            Image(systemName: "bell.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(warmAmber)
        } else {
            switch activityState {
            case .connecting:
                ITermMicroSpinner(tint: warmAmber, paused: reduceMotion)

            case .runningCommand:
                ITermMicroSpinner(tint: warmAmber, paused: reduceMotion)

            case .interactiveIdle:
                if !isSelected && tab.hasCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台任务已完成，等待输入")
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(skyBlue)
                        .help("交互式 CLI 空闲等待输入")
                }

            case .interactiveTUI:
                Image(systemName: "apple.terminal")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)

            case .idlePrompt:
                if !isSelected && tab.hasCompletedUnreadTask {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mint)
                        .help("后台命令已执行完成")
                } else if !isSelected && tab.hasUnreadOutput {
                    Circle()
                        .fill(skyBlue)
                        .frame(width: 6, height: 6)
                        .shadow(color: skyBlue.opacity(0.45), radius: 2)
                        .help("后台终端有新输出")
                } else {
                    Circle()
                        .fill(isSelected ? mint.opacity(0.9) : secondary.opacity(0.40))
                        .frame(width: 5.5, height: 5.5)
                }

            case .abnormal:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(coralRed)

            case .unstarted:
                Circle()
                    .strokeBorder(secondary.opacity(0.45), lineWidth: 1.2)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var tooltipText: String {
        var parts = [tooltipServerTitle, tab.tabActivitySubtitle]
        if !tab.remoteDirectory.isEmpty && !tab.tabActivitySubtitle.contains(tab.remoteDirectory) {
            parts.append(tab.remoteDirectory)
        }
        return parts.joined(separator: " · ")
    }
}

/// Crisp 8-spoke macOS / iTerm2 micro-activity wheel (`11×11` pt).
/// Only mounted while `.connecting` or `.runningCommand`, consuming 0% CPU when idle.
private struct ITermMicroSpinner: View {
    let tint: Color
    let paused: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: paused)) { context in
            let step = paused
                ? 0
                : Int(floor(context.date.timeIntervalSinceReferenceDate * 12.0)) % 8
            Canvas { graphics, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let innerR = min(size.width, size.height) * 0.24
                let outerR = min(size.width, size.height) * 0.46
                for index in 0..<8 {
                    let age = (step - index + 8) % 8
                    let alpha = max(0.16, 1.0 - Double(age) * 0.115)
                    let angle = Double(index) * (.pi / 4.0) - (.pi / 2.0)
                    let p0 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * innerR,
                        y: center.y + CGFloat(sin(angle)) * innerR
                    )
                    let p1 = CGPoint(
                        x: center.x + CGFloat(cos(angle)) * outerR,
                        y: center.y + CGFloat(sin(angle)) * outerR
                    )
                    var spoke = Path()
                    spoke.move(to: p0)
                    spoke.addLine(to: p1)
                    graphics.stroke(
                        spoke,
                        with: .color(tint.opacity(alpha)),
                        style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                    )
                }
            }
            .frame(width: 11, height: 11)
        }
    }
}

private struct TerminalConnectionActionButton: View {
    @ObservedObject var session: SSHTerminalSession
    let mint: Color
    let secondary: Color
    let connect: () -> Void
    @State private var hovered = false

    var body: some View {
        switch session.status {
        case .connecting:
            Button { session.stop() } label: {
                if hovered {
                    Image(systemName: "nosign")
                        .foregroundStyle(.red)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("正在建立 SSH 连接 · 点击取消")
            .accessibilityLabel("取消正在进行的 SSH 连接")

        case .connected:
            Button { session.stop() } label: {
                Image(systemName: hovered ? "nosign" : "powerplug.fill")
                    .foregroundStyle(hovered ? .red : mint)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help(session.isPeerDirect ? "直连终端已连接 · 点击中断连接" : "SSH 已连接 · 点击中断连接")
            .accessibilityLabel(session.isPeerDirect ? "中断直连终端" : "中断 SSH 连接")

        case .ended, .failed:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "nosign")
                    .foregroundStyle(hovered ? mint : (session.status == .failed ? .red : .orange))
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("SSH 连接已中断 · 点击重新连接")
            .accessibilityLabel("重新连接 SSH")

        case .idle, .preview:
            Button(action: connect) {
                Image(systemName: hovered ? "powerplug.fill" : "powerplug")
                    .foregroundStyle(hovered ? mint : secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .onHover { hovered = $0 }
            .help("连接 SSH 终端")
            .accessibilityLabel("连接 SSH 终端")
        }
    }
}

private struct SSHLightningStatusIndicator: View {
    @ObservedObject var session: SSHTerminalSession
    let primaryText: Color
    let mint: Color
    let secondary: Color
    let reduceMotion: Bool
    @State private var blinking = false

    private var isAbnormal: Bool {
        !session.isDemo && (session.status == .failed || (session.hasStarted && session.status == .ended))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }

    private var iconName: String {
        switch session.status {
        case .connected, .connecting, .preview:
            return "bolt.fill"
        case .ended, .failed:
            return "bolt.slash.fill"
        case .idle:
            return "bolt.fill"
        }
    }

    private var iconTint: Color {
        if session.bellActive { return MonitorColor.text }
        if isAbnormal { return .red }
        switch session.status {
        case .connected, .preview: return mint
        case .connecting: return .orange
        case .failed, .ended: return .red
        case .idle: return secondary.opacity(0.45)
        }
    }

    private func latencyTint(for ms: Int) -> Color {
        if ms < 50 {
            return mint
        }
        if ms <= 150 {
            return Color(red: 0.98, green: 0.62, blue: 0.22)
        }
        return Color(red: 0.95, green: 0.37, blue: 0.37)
    }

    private var connectedEndpointLabel: String {
        if session.isPeerDirect {
            return cleanLabel(session.server.displayName)
        }
        let hostPart = (session.isDemo && session.server.host == "demo.invalid")
            ? cleanLabel(session.server.displayName)
            : cleanLabel(session.server.host)
        return "\(session.userLabel)@\(hostPart)"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(iconTint)
                .scaleEffect(session.bellActive ? 1.25 : 1.0)
                .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)

            if session.status == .connected || session.status == .preview {
                let ms = session.latencyMilliseconds
                Text(ms.map { "\(min($0, 9999)) ms" } ?? "-- ms")
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .foregroundStyle(ms.map { latencyTint(for: $0) } ?? secondary.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .help(ms.map { "终端实时往返延迟：\($0) ms" } ?? "正在测量终端往返延迟…")

                Text("·")
                    .foregroundStyle(secondary.opacity(0.55))

                Text(session.connectionModeLabel)
                    .fontWeight(.medium)
                    .foregroundStyle(
                        session.isRelayFallback
                            ? Color(red: 0.98, green: 0.62, blue: 0.22)
                            : primaryText.opacity(0.88)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(connectedEndpointLabel)

                if !session.remoteDirectory.isEmpty {
                    Text("·")
                        .foregroundStyle(secondary.opacity(0.55))
                    Text(session.remoteDirectory)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(session.remoteDirectory)
                }
            } else {
                Text(session.statusText)
                    .foregroundStyle(isAbnormal ? Color.red.opacity(0.92) : secondary)
                    .lineLimit(1)
                if !session.message.isEmpty {
                    Text("·")
                    Text(session.message)
                        .foregroundStyle(isAbnormal ? Color.red.opacity(0.85) : secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(session.message)
                }
            }
        }
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
        .onChange(of: session.status) { _, _ in syncBlink() }
    }

    private func syncBlink() {
        guard shouldBlinkAlert else {
            withAnimation(nil) { blinking = false }
            return
        }
        blinking = false
        withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
            blinking = true
        }
    }
}

private struct TerminalEmulatorSurface: View, Equatable {
    let sessionID: UUID
    let view: SSHShellView

    nonisolated static func == (lhs: TerminalEmulatorSurface, rhs: TerminalEmulatorSurface) -> Bool {
        lhs.sessionID == rhs.sessionID && lhs.view === rhs.view
    }

    var body: some View {
        TerminalEmulator(view: view)
            .id(sessionID)
    }
}

private struct TerminalEmulator: NSViewRepresentable {
    let view: SSHShellView
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer(terminal: view) }
    func updateNSView(_ nsView: TerminalContainer, context: Context) {
        nsView.install(terminal: view)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 700, height: proposal.height ?? 350)
    }
}

private final class TerminalContainer: NSView {
    private var terminal: SSHShellView
    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        wantsLayer = true; layer?.masksToBounds = true
        addSubview(terminal)
    }
    required init?(coder: NSCoder) { nil }
    func install(terminal next: SSHShellView) {
        guard terminal !== next else { return }
        terminal.removeFromSuperview()
        terminal = next
        addSubview(next)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        // Ignore SwiftUI's sizing probes; they must not mutate the live emulator.
        if !terminal.geometrySuspended, bounds.width >= 200, bounds.height >= 80, terminal.frame != bounds { terminal.frame = bounds }
    }
}

private struct TerminalGlass: NSViewRepresentable, Equatable {
    let isDark: Bool

    nonisolated static func == (lhs: TerminalGlass, rhs: TerminalGlass) -> Bool {
        lhs.isDark == rhs.isDark
    }
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = isDark ? .hudWindow : .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        let targetMaterial: NSVisualEffectView.Material = isDark ? .hudWindow : .underWindowBackground
        if nsView.material != targetMaterial {
            nsView.material = targetMaterial
        }
    }
}
