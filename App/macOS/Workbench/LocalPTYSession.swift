import SSHMonShared
import AppKit
import Foundation
import Observation
import SSHMonCore
import SwiftTerm

/// Thin macOS platform shell for a local `This Mac` terminal session managed by `sshmon-netd`
/// over `TerminalSessionCore`, `SSHShellView`, and `MacTerminalSurfaceView` (P2-05C §2.2, §3.2; P2-00 §13.5).
@MainActor
@Observable
final class LocalPTYSession: Identifiable {
    @ObservationIgnored weak var tab: TerminalSplitContainer<LocalPTYSession>?
    /// The pane's identity, also its PTY, Hook and archive identity.
    let id: TerminalPaneID
    let directory: String
    let launchCommand: String?
    let agentKind: WorkbenchAgentKind?
    let isDemo: Bool
    private(set) var directoryAttachment: TerminalOpenTab.Attachment?
    var attachmentTrigger: MacAttachmentTrigger = .selection
    let controller: AirTTYLocalPTYSessionController

    var temporaryFontSizeDelta: CGFloat = 0
    var isDarkAppearance: Bool
    private var brokerTurnState: WorkbenchTurnState?
    var hasUnreadOutput = false

    /// Authoritative terminal dimensions projected from `surfaceView.currentLayoutSnapshot`
    /// (single owner — stays current across window/pane resizes even while detached or exited).
    var currentTerminalSize: TerminalSize {
        let layout = surfaceView.currentLayoutSnapshot
        return TerminalSize(cols: max(2, layout.columns), rows: max(1, layout.rows))
    }
    var columns: Int { currentTerminalSize.cols }
    var rows: Int { currentTerminalSize.rows }

    @ObservationIgnored let terminal: SSHShellView
    @ObservationIgnored let surfaceView: MacTerminalSurfaceView
    @ObservationIgnored let appearanceStore: TerminalAppearanceStore
    @ObservationIgnored let launchRequest: WorkbenchLaunchRequest
    @ObservationIgnored private let defaults: AirTTYPreferences
    @ObservationIgnored private let fallbackTitle: String
    @ObservationIgnored private weak var boundCore: TerminalSessionCore?
    @ObservationIgnored private var lastObservedBellCount: UInt64 = 0
    @ObservationIgnored private var accessibilityObservation: NotificationObserverToken?

    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabInCurrentDirectoryRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onSwitchTabByDeltaRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onSelectTabIndexRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onOpenCommandPaletteRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onOutputChunk: (@MainActor (String) -> Void)?
    @ObservationIgnored var onCommandFinished: (@MainActor (TerminalCommandCompletion) -> Void)?

    init(
        id: TerminalPaneID = TerminalPaneID(),
        request: WorkbenchLaunchRequest,
        isDemo: Bool,
        isDark: Bool,
        defaults: AirTTYPreferences,
        appearanceStore: TerminalAppearanceStore,
        connectionService: (any ConnectionService)?,
        localPTYLauncher: (any AirTTYLocalPTYLaunching)?,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext? = nil,
        isDirectDaemon: Bool = true,
        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24)
    ) {
        self.id = id
        self.launchRequest = request
        let trimmedDir = request.normalizedDirectory
        self.directory = trimmedDir.isEmpty ? "~" : trimmedDir
        self.launchCommand = request.resolvedCommand
        self.agentKind = request.preset.agentKind
            ?? request.resolvedCommand.flatMap { AppModel.inferAgentKind(from: $0) }
        self.isDemo = isDemo
        self.isDarkAppearance = isDark
        self.defaults = defaults
        self.appearanceStore = appearanceStore
        let resolvedCols = max(2, initialSize.cols)
        let resolvedRows = max(1, initialSize.rows)

        let shellPath = LocalPTYLaunchSpec.resolveLoginShell(environment: ProcessInfo.processInfo.environment)
        let shellName = URL(fileURLWithPath: shellPath).lastPathComponent
        self.fallbackTitle = request.resolvedCommand ?? shellName

        #if SSHMON_MAS
        let effectiveDirectDaemon = false
        let effectiveLauncher: (any AirTTYLocalPTYLaunching)? = AirTTYUnsupportedLocalPTYLauncher()
        let effectiveService: (any ConnectionService)? = nil
        #else
        let effectiveDirectDaemon = isDirectDaemon && !isDemo
        let effectiveLauncher = isDemo ? nil : localPTYLauncher
        let effectiveService = isDemo ? nil : connectionService
        #endif

        self.controller = AirTTYLocalPTYSessionController(
            id: id.rawValue,
            displayName: fallbackTitle,
            appearanceStore: appearanceStore,
            checkpoints: checkpoints,
            checkpointing: isDemo ? nil : checkpointing,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: effectiveDirectDaemon),
            connectionService: effectiveService,
            launcher: effectiveLauncher,
            initialSize: TerminalSize(cols: resolvedCols, rows: resolvedRows)
        )
        let initialInput = MacTerminalAppearanceInput(
            store: appearanceStore,
            temporaryFontSizeDelta: 0,
            isDarkAppearance: isDark
        )
        let initialFont = SSHTerminalAppearance.presentationBuilder.fontDescription(for: initialInput)
        let initialMetrics = SSHTerminalAppearance.layoutMetrics.cellMetrics(for: initialFont, backingScale: 2.0)
        let initialFrame = CGRect(
            x: 0,
            y: 0,
            width: max(160, ceil(CGFloat(resolvedCols) * CGFloat(initialMetrics.widthPoints))),
            height: max(80, ceil(CGFloat(resolvedRows) * CGFloat(initialMetrics.heightPoints)))
        )
        self.surfaceView = MacTerminalSurfaceView(frame: initialFrame)
        self.terminal = SSHShellView(frame: initialFrame)
        self.terminal.attachSurfaceHost(surfaceView)
        configureControllerCallbacks()
        configureTerminalView()
        observeAppearanceStore()
        self.accessibilityObservation = NotificationObserverToken(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applyAppearanceToSurface() }
        }
    }

    // MARK: - Single-Source Read-Only State Projections

    var core: TerminalSessionCore? { controller.core }
    var sessionState: TerminalSessionState? { controller.state }
    var hostedPTYSessionID: String? { controller.hostedPTYSessionID }
    var currentAttachmentIdentity: TerminalAttachmentIdentity? { controller.currentAttachmentIdentity }
    var writeTarget: TerminalWriteTarget? { controller.core?.writeTarget }
    var isAwaitingDeferredAttach: Bool { controller.core?.isAwaitingDeferredAttach == true }
    var isRunning: Bool { !isDemo && controller.isRunning }
    var isConnected: Bool { !isDemo && controller.isAttached }
    var isConnecting: Bool { !isDemo && controller.isConnecting }
    var isHistoryOnly: Bool { controller.isHistoryOnly || (attachmentTrigger == .request && isAwaitingDeferredAttach) }
    var isObserverReadOnly: Bool { !isDemo && controller.isObserverReadOnly }
    var isRequestingControl: Bool { controller.isRequestingControl }
    var isCreationAbandoned: Bool { controller.isCreationAbandoned }
    var createFailure: AirTTYLocalPTYLaunchError? { controller.createFailure }
    var reconciledExit: AirTTYLocalPTYReconciledExit? { controller.reconciledExit }
    var canRetryAttachOnly: Bool { controller.canRetryAttachOnly }
    var isReconciling: Bool { controller.isReconciling }
    var lastControlClaimError: String? { controller.lastControlClaimError }
    var lastLifecycleNotice: AirTTYLocalPTYLifecycleNotice? { controller.lastLifecycleNotice }
    var exitCode: Int32? { controller.exitCode }
    var linkError: AirTTYConnError? { controller.linkError }

    var requiresFreshSessionForNewLaunch: Bool {
        if createFailure?.isIndeterminate == true || canRetryAttachOnly { return true }
        if case .conflict = createFailure { return true }
        return false
    }

    var checkpointStatus: TerminalCheckpointStatus {
        controller.state?.checkpoint ?? TerminalCheckpointStatus(eligibility: .disabled)
    }

    var title: String {
        let liveTitle = controller.state?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return liveTitle.isEmpty ? fallbackTitle : liveTitle
    }

    var workingDirectory: String {
        let liveDir = controller.state?.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return liveDir.isEmpty ? directory : liveDir
    }

    var statusText: String {
        if isDemo { return "演示模式（本地终端预览）" }
        if controller.isReconciling { return "正在核对后台会话…" }
        if let reconciled = controller.reconciledExit {
            if let code = reconciled.exitCode { return "已退出（退出码 \(code)）" }
            return "已退出（退出码未知）"
        }
        if let failure = controller.createFailure { return failure.userFacingSummary }
        if controller.isCreationAbandoned { return "已放弃本次创建" }
        if controller.isCreating { return "正在创建本机终端…" }
        guard let state = controller.state else { return "未启动" }
        if state.isHistoryOnly { return "上次画面 · 只读" }
        switch state.link {
        case .restored: return "正在恢复本地存档…"
        case .connecting: return "正在连接本机终端…"
        case .reconnecting(let attempt, _): return "正在重连本机终端（第 \(attempt) 次）…"
        case .daemonRestarting: return "本地后台服务正在重启…"
        case .attached:
            if isObserverReadOnly {
                if let holder = state.controllerDeviceName, !holder.isEmpty {
                    return "正在旁观 · 只读（\(holder) 控制中）"
                }
                return "正在旁观 · 只读"
            }
            return "本地后台运行中"
        case .ended(let code, let error):
            if let error { return error.message.isEmpty ? "本机终端连接失败" : error.message }
            if let code { return "已退出（状态码 \(code)）" }
            return "已断开"
        }
    }

    var turnState: WorkbenchTurnState {
        get {
            if isDemo { return .idle }
            if createFailure != nil || linkError != nil { return .failed }
            if let code = exitCode { return code == 0 ? .idle : .failed }
            if reconciledExit != nil { return .failed }
            if let brokerTurnState { return brokerTurnState }
            switch controller.state?.activity {
            case .runningCommand: return .working
            case .waitingApproval: return .waitingApproval
            case .abnormal: return .failed
            default: return .idle
            }
        }
        set { brokerTurnState = newValue }
    }

    // MARK: - Launch, Retry, Control & Lifecycle Actions

    func start(additionalEnv: [String: String] = [:], injectHookEnv: Bool = false) {
        brokerTurnState = nil
        if isDemo {
            startDemoTransport()
            return
        }
        controller.start(request: buildLaunchRequest(additionalEnv: additionalEnv, injectHookEnv: injectHookEnv))
        syncTerminalDriverBinding()
    }

    /// Restarts the hosted PTY while keeping `self.id` as the single owner of pane & Hook UUID.
    func restart(additionalEnv: [String: String] = [:], injectHookEnv: Bool = false) {
        brokerTurnState = nil
        if isDemo {
            startDemoTransport()
            return
        }
        controller.restart(request: buildLaunchRequest(additionalEnv: additionalEnv, injectHookEnv: injectHookEnv))
        syncTerminalDriverBinding()
    }

    private func startDemoTransport() {
        let demoTransport = DemoTerminalPTYTransport(
            scenario: .localPreview(directory: directory, launchCommand: launchCommand)
        )
        controller.startCustomTransport(
            demoTransport,
            hostingResolver: DemoTerminalHostingResolver(),
            size: currentTerminalSize
        )
        syncTerminalDriverBinding()
    }

    private func buildLaunchRequest(
        additionalEnv: [String: String],
        injectHookEnv: Bool
    ) -> AirTTYLocalPTYLaunchRequest {
        let liveSize = currentTerminalSize
        #if SSHMON_MAS
        _ = additionalEnv
        _ = injectHookEnv
        return AirTTYLocalPTYLaunchRequest(
            sessionID: id.rawValue,
            cwd: LocalPTYLaunchSpec.resolveWorkingDirectory(directory),
            size: liveSize
        )
        #else
        return LocalPTYLaunchSpec.buildRequest(
            sessionID: id,
            launchRequest: launchRequest,
            environment: ProcessInfo.processInfo.environment,
            additionalEnv: additionalEnv,
            injectHookEnv: injectHookEnv,
            size: liveSize
        )
        #endif
    }

    func attachExisting(
        ptySessionID: String,
        resumeOffset: UInt64 = 0,
        labels: [String: String] = [:],
        checkpointRead: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic
    ) {
        guard !isDemo else { return }
        controller.attachExisting(
            ptySessionID: ptySessionID,
            resumeOffset: resumeOffset,
            labels: labels,
            size: currentTerminalSize,
            checkpointRead: checkpointRead,
            restorationMode: restorationMode
        )
        syncTerminalDriverBinding()
    }

    func attachIfDeferred() {
        guard attachmentTrigger == .selection, let active = controller.core, active.isAwaitingDeferredAttach else { return }
        Task { @MainActor [weak active] in _ = await active?.attachIfDeferred() }
    }

    func retryAttach() { controller.retryAttach(); syncTerminalDriverBinding() }
    @discardableResult func reconcileIndeterminateCreation() async -> Bool {
        let found = await controller.reconcileIndeterminateCreation()
        syncTerminalDriverBinding()
        return found
    }
    func abandonIndeterminateCreation() { controller.abandonIndeterminateCreation() }
    func waitForLaunchSettlement() async { await controller.waitForLaunchSettlement(); syncTerminalDriverBinding() }
    @discardableResult func requestControl() async -> TerminalControlRequestResult { await controller.requestControl() }
    func reconnectNow() { controller.reconnectNow() }
    func saveCheckpoint() async { await controller.saveCheckpoint() }
    func detach() async { await controller.detach() }
    @discardableResult func terminateAndForget(confirmed: MacConfirmedTermination) async -> TerminalForgetOutcome {
        guard let expected = confirmed.expectedIdentity(for: id) else {
            return .targetChanged
        }
        return await controller.forget(.terminating(expecting: expected))
    }
    @discardableResult func closeUnattachedPane() async -> TerminalForgetOutcome {
        if case .removalFailed(let confirmed) = lastLifecycleNotice {
            return .removalFailed(hostExitConfirmed: confirmed)
        }
        guard let core else { return await controller.closeUnattachedTab() }
        guard core.currentAttachmentIdentity == nil else { return .targetChanged }
        switch core.directoryState {
        case .exited, .history:
            await detach()
            return .forgotten
        default:
            return await controller.closeUnattachedTab()
        }
    }
    func clearLifecycleNotice() { controller.clearLifecycleNotice() }

    func revokeRenderAccessAndUnbind() {
        terminal.unbind()
        boundCore = nil
        Task { @MainActor [weak self] in await self?.controller.detach() }
    }

    func unbindPresentedSurface() {
        terminal.unbindSurface()
    }

    func rebindPresentedSurfaceIfNeeded() {
        terminal.rebindSurfaceIfNeeded()
    }

    func clearScreen() {
        guard let core = controller.core else { return }
        core.scroll(.toBottom)
        core.clearScrollback()
        if isRunning && sessionState?.canWrite == true {
            core.send(.bytes(Data([0x0C])))
        }
    }

    func focus(in window: NSWindow?) {
        hasUnreadOutput = false
        rebindPresentedSurfaceIfNeeded()
        attachIfDeferred()
        if let window, window.isVisible, terminal.window === window {
            _ = window.makeFirstResponder(terminal)
        } else {
            terminal.requestFocusWhenAttached()
        }
    }

    /// The sidebar row of tab `tabID` while this pane is the one it displays.
    func toSessionItem(tabID: TerminalTabID, pendingApproval: WorkbenchPendingApproval? = nil) -> WorkbenchSessionItem {
        WorkbenchSessionItem(
            id: tabID,
            nodeID: WorkbenchNodeItem.localMacNodeID,
            title: title,
            directory: workingDirectory,
            statusText: statusText,
            isConnected: isConnected,
            isDetached: false,
            hasUnreadOutput: hasUnreadOutput,
            launchCommand: launchCommand,
            agentKind: agentKind,
            turnState: pendingApproval != nil ? .waitingApproval : turnState,
            pendingApproval: pendingApproval,
            isOffline: !isDemo && !isRunning && !isConnecting
                && (exitCode != nil || reconciledExit != nil || createFailure != nil || linkError != nil),
            isDemoPreview: isDemo
        )
    }

    static func resolveWorkingDirectory(_ raw: String) -> String {
        LocalPTYLaunchSpec.resolveWorkingDirectory(raw)
    }

    // MARK: - Private Setup

    private func syncTerminalDriverBinding() {
        guard let nextCore = controller.core else { return }
        if boundCore !== nextCore {
            boundCore = nextCore
            lastObservedBellCount = 0
            terminal.bind(driver: nextCore, surfaceHost: surfaceView)
        }
        if let bellCount = nextCore.state.bellCount as UInt64?, bellCount > lastObservedBellCount {
            lastObservedBellCount = bellCount
            if visualBellEnabled {
                terminal.triggerVisualBellFlash(duration: SSHShellView.visualBellDurationSeconds)
            }
        }
    }

    private func configureControllerCallbacks() {
        controller.onStateChanged = { [weak self] in
            guard let self else { return }
            let attachment = self.core.flatMap { TerminalOpenTab.Attachment(observing: $0, previous: self.directoryAttachment) }
            if attachment != self.directoryAttachment { self.directoryAttachment = attachment }
            self.syncTerminalDriverBinding()
            self.onStateChanged?()
        }
        controller.onOutputChunk = { [weak self] text in self?.onOutputChunk?(text) }
        controller.platformCallbacksProvider = { [weak self] in
            TerminalSessionPlatformCallbacks(
                clipboardCopy: { [weak self] request in
                    Task { @MainActor [weak self] in self?.terminal.handleOSC52ClipboardCopy(request) }
                },
                sizeChanged: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.onStateChanged?()
                    }
                },
                inputFollowRequested: { [weak self] in
                    self?.terminal.returnToLatest()
                },
                commandFinished: { [weak self] completion in
                    Task { @MainActor [weak self] in self?.onCommandFinished?(completion) }
                }
            )
        }
    }

    private func configureTerminalView() {
        let prefs: AirTTYPreferences? = isDemo ? nil : defaults
        applyAppearanceToSurface(forceLayout: true)
        terminal.optionAsMetaKey = SSHTerminalAppearance.preferredOptionAsMeta(defaults: prefs)
        terminal.copyOnSelectEnabled = SSHTerminalAppearance.preferredCopyOnSelect(defaults: prefs)
        terminal.confirmMultilinePasteEnabled = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: prefs)
        terminal.allowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting(defaults: prefs)
        terminal.allowRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: prefs)
        terminal.clearRequested = { [weak self] in self?.clearScreen() }
        terminal.newTabRequested = { [weak self] in self?.onNewTabRequested?() }
        terminal.newTabInCurrentDirectoryRequested = { [weak self] in self?.onNewTabInCurrentDirectoryRequested?() }
        terminal.requestControlRequested = { [weak self] in
            Task { @MainActor [weak self] in _ = await self?.requestControl() }
        }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onSwitchTabByDeltaRequested?(delta) }
        terminal.selectTabIndexRequested = { [weak self] digit in self?.onSelectTabIndexRequested?(digit) }
        terminal.openCommandPaletteRequested = { [weak self] in self?.onOpenCommandPaletteRequested?() }
        terminal.fontAdjustment = { [weak self] delta in self?.changeFont(by: delta) }
        terminal.resetFontRequested = { [weak self] in self?.resetFont() }
        terminal.toggleFontLigaturesRequested = { [weak self] in self?.toggleFontLigatures() }
        terminal.toggleVisualBellRequested = { [weak self] in self?.toggleVisualBell() }
        terminal.toggleAllowOSC52Requested = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        terminal.selectOSC52PolicyRequested = { [weak self] policy in self?.setOSC52Policy(policy) }
        terminal.appearanceChanged = { [weak self] in
            guard let self else { return }
            let resolvedDark = self.terminal.window.map { AppAppearanceStore.shared.resolvedIsDark(for: $0.contentView) }
                ?? self.isDarkAppearance
            self.refreshAppearance(isDark: resolvedDark)
        }
    }

}
