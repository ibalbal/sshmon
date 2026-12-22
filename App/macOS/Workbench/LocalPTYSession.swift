import AppKit
import Foundation
import Observation
import SSHMonCore

/// Thin macOS platform shell for a local `This Mac` terminal session managed by `sshmon-netd`
/// over `TerminalSessionCore` (P2-05C §2.2, §3.2; P2-00 §13.5).
///
/// Ownership invariants:
/// - All local processes are hosted out-of-process by `sshmon-netd` through `TerminalSessionCore`.
/// - Single state owner: `controller` (`AirTTYLocalPTYSessionController` -> `TerminalSessionCore`).
/// - Appearance reads directly from `appearanceStore` (zero duplicated preference shadow copies).
/// - Demo mode runs through `DemoTerminalPTYTransport` -> `TerminalSessionCore` with zero shell execution.
/// - MAS sandbox builds fail closed with `.policyDenied` and never fake readiness.
@MainActor
@Observable
final class LocalPTYSession: Identifiable {
    let id: UUID
    let directory: String
    let launchCommand: String?
    let agentKind: WorkbenchAgentKind?
    let isDemo: Bool
    let controller: AirTTYLocalPTYSessionController

    private(set) var temporaryFontSizeDelta: CGFloat = 0
    private(set) var isDarkAppearance: Bool
    private var brokerTurnState: WorkbenchTurnState?
    var hasUnreadOutput = false
    var columns: Int
    var rows: Int

    @ObservationIgnored let terminal: SSHShellView
    @ObservationIgnored let appearanceStore: TerminalAppearanceStore
    @ObservationIgnored let launchRequest: WorkbenchLaunchRequest
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fallbackTitle: String

    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabInCurrentDirectoryRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onCloseRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onRetryForgetRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onSwitchTabByDeltaRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onSelectTabIndexRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onOpenCommandPaletteRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onOutputChunk: (@MainActor (String) -> Void)?

    init(
        id: UUID = UUID(),
        request: WorkbenchLaunchRequest,
        isDemo: Bool,
        isDark: Bool,
        defaults: UserDefaults = .standard,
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
        self.columns = max(2, initialSize.cols)
        self.rows = max(1, initialSize.rows)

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
            id: id,
            displayName: fallbackTitle,
            appearanceStore: appearanceStore,
            checkpoints: checkpoints,
            checkpointing: isDemo ? nil : checkpointing,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: effectiveDirectDaemon),
            connectionService: effectiveService,
            launcher: effectiveLauncher,
            initialSize: TerminalSize(cols: self.columns, rows: self.rows)
        )
        self.terminal = SSHShellView(frame: CGRect(x: 0, y: 0, width: 760, height: 460))
        configureControllerCallbacks()
        configureTerminalView()
        observeAppearanceStore()
    }

    // MARK: - Single-Source Read-Only State Projections

    var core: TerminalSessionCore? { controller.core }
    var sessionState: TerminalSessionState? { controller.state }
    var hostedPTYSessionID: String? { controller.hostedPTYSessionID }
    var isRunning: Bool { !isDemo && controller.isRunning }
    var isConnected: Bool { !isDemo && controller.isAttached }
    var isConnecting: Bool { !isDemo && controller.isConnecting }
    var isHistoryOnly: Bool { controller.isHistoryOnly }
    var isObserverReadOnly: Bool { !isDemo && controller.isObserverReadOnly }
    var isRequestingControl: Bool { controller.isRequestingControl }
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
        set {
            brokerTurnState = newValue
        }
    }

    // MARK: - Single-Source Appearance Projections (Zero Shadow Copies)

    var colorTheme: TerminalColorTheme {
        SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: isDarkAppearance)
    }

    var fontFamily: String { SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily) }
    var fontSize: CGFloat { SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta) }
    var fontLigaturesEnabled: Bool { appearanceStore.ligaturesEnabled }
    var scrollbackLimit: Int { appearanceStore.scrollbackLines }
    var visualBellEnabled: Bool { appearanceStore.visualBell }
    var osc52Policy: TerminalOSC52Policy { appearanceStore.osc52Policy }
    var lineHeightMultiplier: CGFloat { CGFloat(appearanceStore.lineHeightMultiplier) }
    var cursorStyle: TerminalCursorStyle { appearanceStore.cursorStyle }

    // MARK: - Launch, Retry, Control & Lifecycle Actions

    func start(additionalEnv: [String: String] = [:], injectHookEnv: Bool = false) {
        brokerTurnState = nil
        if isDemo {
            startDemoTransport()
            return
        }
        controller.start(request: buildLaunchRequest(additionalEnv: additionalEnv, injectHookEnv: injectHookEnv))
    }

    /// Restarts the hosted PTY while keeping `self.id` as the single owner of pane & Hook UUID.
    func restart(additionalEnv: [String: String] = [:], injectHookEnv: Bool = false) {
        brokerTurnState = nil
        if isDemo {
            startDemoTransport()
            return
        }
        controller.restart(request: buildLaunchRequest(additionalEnv: additionalEnv, injectHookEnv: injectHookEnv))
    }

    private func startDemoTransport() {
        let demoTransport = DemoTerminalPTYTransport(
            scenario: .localPreview(directory: directory, launchCommand: launchCommand)
        )
        controller.startCustomTransport(
            demoTransport,
            hostingResolver: DemoTerminalHostingResolver(),
            size: TerminalSize(cols: columns, rows: rows)
        )
    }

    private func buildLaunchRequest(
        additionalEnv: [String: String],
        injectHookEnv: Bool
    ) -> AirTTYLocalPTYLaunchRequest {
        #if SSHMON_MAS
        _ = additionalEnv
        _ = injectHookEnv
        return AirTTYLocalPTYLaunchRequest(
            sessionID: id,
            cwd: LocalPTYLaunchSpec.resolveWorkingDirectory(directory),
            size: TerminalSize(cols: columns, rows: rows)
        )
        #else
        return LocalPTYLaunchSpec.buildRequest(
            sessionID: id,
            launchRequest: launchRequest,
            environment: ProcessInfo.processInfo.environment,
            additionalEnv: additionalEnv,
            injectHookEnv: injectHookEnv,
            size: TerminalSize(cols: columns, rows: rows)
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
            checkpointRead: checkpointRead,
            restorationMode: restorationMode
        )
    }

    func retryAttach() { controller.retryAttach() }
    @discardableResult func reconcileIndeterminateCreation() async -> Bool { await controller.reconcileIndeterminateCreation() }
    func waitForLaunchSettlement() async { await controller.waitForLaunchSettlement() }
    @discardableResult func requestControl() async -> TerminalControlRequestResult { await controller.requestControl() }
    func reconnectNow() { controller.reconnectNow() }
    func saveCheckpoint() async { await controller.saveCheckpoint() }
    func detach() async { await controller.detach() }
    @discardableResult func close() async -> TerminalCloseOutcome? { await controller.close() }
    @discardableResult func forget(terminating: Bool) async -> TerminalForgetOutcome { await controller.forget(terminating: terminating) }
    func clearLifecycleNotice() { controller.clearLifecycleNotice() }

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
        if let window, window.isVisible, terminal.window === window {
            _ = window.makeFirstResponder(terminal)
            terminal.resetCursorBlink()
        } else {
            terminal.requestFocusWhenAttached()
        }
    }

    // MARK: - Appearance Controls

    func refreshAppearance(isDark: Bool) {
        isDarkAppearance = isDark
        applyAppearanceToSurface()
    }

    func selectTheme(_ next: TerminalColorTheme) {
        appearanceStore.themeIDLight = next.rawValue
        appearanceStore.themeIDDark = next.rawValue
        applyAppearanceToSurface()
    }

    func selectFontFamily(_ family: String) {
        appearanceStore.fontFamily = SSHTerminalAppearance.normalizedFontFamily(family)
        applyAppearanceToSurface()
    }

    func changeFont(by delta: CGFloat) {
        let base = CGFloat(appearanceStore.fontSize)
        let current = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta)
        let next = min(SSHTerminalAppearance.maxFontSize, max(SSHTerminalAppearance.minFontSize, current + delta))
        let nextDelta = next - base
        guard abs(nextDelta - temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = nextDelta
        applyAppearanceToSurface()
    }

    func resetFont() {
        guard abs(temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = 0
        applyAppearanceToSurface()
    }

    func setFontLigaturesEnabled(_ enabled: Bool) { appearanceStore.ligaturesEnabled = enabled; applyAppearanceToSurface() }
    func toggleFontLigatures() { setFontLigaturesEnabled(!appearanceStore.ligaturesEnabled) }
    func setVisualBellEnabled(_ enabled: Bool) { appearanceStore.visualBell = enabled; applyAppearanceToSurface() }
    func toggleVisualBell() { setVisualBellEnabled(!appearanceStore.visualBell) }
    func setOSC52Policy(_ policy: TerminalOSC52Policy) { appearanceStore.osc52Policy = policy; applyAppearanceToSurface() }
    func toggleAllowOSC52Clipboard() { setOSC52Policy(appearanceStore.osc52Policy == .block ? .allow : .block) }

    func toSessionItem(pendingApproval: WorkbenchPendingApproval? = nil) -> WorkbenchSessionItem {
        WorkbenchSessionItem(
            id: id,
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

    private func configureControllerCallbacks() {
        controller.onStateChanged = { [weak self] in
            guard let self else { return }
            self.onStateChanged?()
        }
        controller.onOutputChunk = { [weak self] text in
            self?.onOutputChunk?(text)
        }
        controller.platformCallbacksProvider = { [weak self] in
            TerminalSessionPlatformCallbacks(
                sizeChanged: { [weak self] size in
                    Task { @MainActor [weak self] in
                        self?.columns = size.cols
                        self?.rows = size.rows
                        self?.onStateChanged?()
                    }
                }
            )
        }
    }

    private func configureTerminalView() {
        let prefs: UserDefaults? = isDemo ? nil : defaults
        applyAppearanceToSurface()
        terminal.optionAsMetaKey = SSHTerminalAppearance.preferredOptionAsMeta(defaults: prefs)
        terminal.copyOnSelectEnabled = SSHTerminalAppearance.preferredCopyOnSelect(defaults: prefs)
        terminal.confirmMultilinePasteEnabled = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: prefs)
        terminal.allowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting(defaults: prefs)
        terminal.allowRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: prefs)
        terminal.clearRequested = { [weak self] in self?.clearScreen() }
        terminal.newTabRequested = { [weak self] in self?.onNewTabRequested?() }
        terminal.newTabInCurrentDirectoryRequested = { [weak self] in self?.onNewTabInCurrentDirectoryRequested?() }
        terminal.closeTabRequested = { [weak self] in self?.onCloseRequested?() }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onSwitchTabByDeltaRequested?(delta) }
        terminal.selectTabIndexRequested = { [weak self] digit in self?.onSelectTabIndexRequested?(digit) }
        terminal.openCommandPaletteRequested = { [weak self] in self?.onOpenCommandPaletteRequested?() }
        terminal.fontAdjustment = { [weak self] delta in self?.changeFont(by: delta) }
        terminal.resetFontRequested = { [weak self] in self?.resetFont() }
        terminal.toggleFontLigaturesRequested = { [weak self] in self?.toggleFontLigatures() }
        terminal.toggleVisualBellRequested = { [weak self] in self?.toggleVisualBell() }
        terminal.toggleAllowOSC52Requested = { [weak self] in self?.toggleAllowOSC52Clipboard() }
        terminal.selectOSC52PolicyRequested = { [weak self] policy in self?.setOSC52Policy(policy) }
        terminal.bellTriggered = { [weak self] in
            guard let self, self.visualBellEnabled else { return }
            self.terminal.triggerVisualBellFlash(duration: SSHShellView.visualBellDurationSeconds)
        }
        terminal.appearanceChanged = { [weak self] in
            guard let self else { return }
            let resolvedDark = self.terminal.window.map { AppAppearanceStore.shared.resolvedIsDark(for: $0.contentView) }
                ?? self.isDarkAppearance
            self.refreshAppearance(isDark: resolvedDark)
        }
    }

    private func observeAppearanceStore() {
        withObservationTracking {
            _ = appearanceStore.version
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeAppearanceStore()
                self.applyAppearanceToSurface()
            }
        }
    }

    private func applyAppearanceToSurface() {
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: fontSize)
        if abs(terminal.lineHeightMultiplier - lineHeightMultiplier) > 0.0001 {
            terminal.lineHeightMultiplier = lineHeightMultiplier
        }
        terminal.fontLigaturesEnabled = fontLigaturesEnabled
        terminal.visualBellEnabled = visualBellEnabled
        terminal.osc52Policy = osc52Policy
        SSHTerminalAppearance.applyColors(to: terminal, theme: colorTheme, isDark: isDarkAppearance)
    }
}
