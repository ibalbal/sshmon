import AppKit
import Darwin
import Foundation
import Observation
import SSHMonCore
import SwiftTerm

/// Real local `This Mac` interactive PTY session hosted inside the shared 120Hz Metal
/// `SSHShellView`. Preserves user proxy env vars (N10) and NEVER runs a shell in `--demo` mode.
@MainActor
@Observable
final class LocalPTYSession: Identifiable {
    let id: UUID
    let directory: String
    let launchCommand: String?
    let agentKind: WorkbenchAgentKind?
    let isDemo: Bool

    var title: String
    var statusText: String
    var isRunning = false
    var isConnected = false
    var exitCode: Int32?
    var hasUnreadOutput = false
    var turnState: WorkbenchTurnState = .idle
    var columns: Int = 80
    var rows: Int = 24
    var fontSize: CGFloat
    private(set) var temporaryFontSizeDelta: CGFloat = 0
    var colorTheme: TerminalColorTheme
    var fontFamily: String
    var fontLigaturesEnabled: Bool
    var scrollbackLimit: Int
    var visualBellEnabled: Bool
    var osc52Policy: TerminalOSC52Policy
    var lineHeightMultiplier: CGFloat
    var cursorStyle: TerminalCursorStyle

    @ObservationIgnored let terminal: SSHShellView
    @ObservationIgnored let appearanceStore: TerminalAppearanceStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isDarkAppearance: Bool
    @ObservationIgnored private var lastAppliedStoreLineHeight: CGFloat
    @ObservationIgnored private var lastAppliedStoreCursorStyle: TerminalCursorStyle
    @ObservationIgnored private var isApplyingAppearanceStore = false
    @ObservationIgnored private let childSlot = LocalPTYChildSlot()
    @ObservationIgnored private var hasRenderedDemoBanner = false
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.airtty.local-pty.io", qos: .userInteractive)

    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabInCurrentDirectoryRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onCloseRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onSwitchTabByDeltaRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onSelectTabIndexRequested: (@MainActor (Int) -> Void)?
    @ObservationIgnored var onOpenCommandPaletteRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onOutputChunk: (@MainActor (String) -> Void)?

    var childPID: pid_t? { childSlot.activePID }

    init(
        id: UUID = UUID(),
        request: WorkbenchLaunchRequest,
        isDemo: Bool,
        isDark: Bool,
        defaults: UserDefaults = .standard,
        appearanceStore: TerminalAppearanceStore
    ) {
        self.id = id
        let trimmedDir = request.normalizedDirectory
        self.directory = trimmedDir.isEmpty ? "~" : trimmedDir
        self.launchCommand = request.resolvedCommand
        self.agentKind = request.preset.agentKind
            ?? request.resolvedCommand.flatMap { AppModel.inferAgentKind(from: $0) }
        self.isDemo = isDemo
        self.defaults = defaults
        self.isDarkAppearance = isDark
        self.appearanceStore = appearanceStore
        let shellName = URL(fileURLWithPath: Self.resolveLoginShell(environment: ProcessInfo.processInfo.environment)).lastPathComponent
        self.title = request.resolvedCommand ?? shellName
        self.statusText = isDemo ? "演示模式（已禁用本机 Shell 执行）" : "正在启动本机终端…"
        self.fontSize = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize)
        self.fontFamily = SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily)
        self.colorTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: isDark)
        self.fontLigaturesEnabled = appearanceStore.ligaturesEnabled
        self.scrollbackLimit = appearanceStore.scrollbackLines
        self.visualBellEnabled = appearanceStore.visualBell
        self.osc52Policy = appearanceStore.osc52Policy
        let initialLineHeight = CGFloat(appearanceStore.lineHeightMultiplier)
        let initialCursorStyle = appearanceStore.cursorStyle
        self.lineHeightMultiplier = initialLineHeight
        self.cursorStyle = initialCursorStyle
        self.lastAppliedStoreLineHeight = initialLineHeight
        self.lastAppliedStoreCursorStyle = initialCursorStyle
        self.terminal = SSHShellView(frame: CGRect(x: 0, y: 0, width: 760, height: 460))
        configureTerminalView()
        observeAppearanceStore()
    }

    deinit {
        childSlot.terminateAndReap()
    }

    var isScaffoldOnly: Bool {
        #if SSHMON_MAS
        return true
        #else
        return isDemo
        #endif
    }

    @discardableResult
    func start(additionalEnv: [String: String] = [:]) -> Bool {
        guard !isRunning else { return true }
        isStopped = false
        exitCode = nil

        if isDemo {
            isRunning = false; isConnected = false
            statusText = "演示模式（已禁用本机 Shell 执行）"
            if !hasRenderedDemoBanner {
                hasRenderedDemoBanner = true
                terminal.feed(text: "\u{1b}[2m[AirTTY Demo] This Mac 本地终端预览（\(directory) · \(launchCommand ?? "zsh -l")）— 演示模式不执行真实 Shell。\u{1b}[0m\r\n")
            }
            onStateChanged?(); return false
        }
        #if SSHMON_MAS
        _ = additionalEnv
        isRunning = false; isConnected = false
        statusText = "App Store 沙盒版不支持直接启动本机 PTY，请使用官网直装版。"
        terminal.feed(text: "\u{1b}[33mApp Store 沙盒模式无法直接启动本机 Shell，请改用官网直装版或连接远程 SSH/Mesh 节点。\u{1b}[0m\r\n")
        onStateChanged?(); return false
        #else
        let term = terminal.getTerminal()
        let cols = UInt16(clamping: max(20, term.cols)), rows = UInt16(clamping: max(5, term.rows))
        columns = Int(cols); self.rows = Int(rows)
        do {
            let handle = try LocalPTYProcessTransport.openAndSpawn(
                cols: cols, rows: rows,
                directory: directory, command: launchCommand,
                additionalEnv: additionalEnv, ioQueue: ioQueue
            )
            attachRunningProcess(handle)
            return true
        } catch {
            statusText = "启动失败：\(error.localizedDescription)"
            terminal.feed(text: "\u{1b}[31m启动本机终端失败：\(error.localizedDescription)\u{1b}[0m\r\n")
            onStateChanged?(); return false
        }
        #endif
    }

    func restart(additionalEnv: [String: String] = [:]) {
        stop()
        terminal.feed(text: "\r\n\u{1b}[2m── 正在重新启动 ──\u{1b}[0m\r\n")
        _ = start(additionalEnv: additionalEnv)
    }

    func clearScreen() {
        terminal.returnToLatest()
        if isRunning && terminal.acceptsShellInput {
            if !terminal.isAlternateScreen { terminal.feed(text: "\u{1b}[3J") }
            terminal.send(source: terminal, data: [0x0C][...])
        } else {
            terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        }
    }

    func refreshAppearance(isDark: Bool) {
        isDarkAppearance = isDark
        let resolvedTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: isDark)
        if colorTheme != resolvedTheme { colorTheme = resolvedTheme }
        SSHTerminalAppearance.applyColors(to: terminal, theme: resolvedTheme, isDark: isDark)
    }

    func selectTheme(_ next: TerminalColorTheme) {
        appearanceStore.themeIDLight = next.rawValue
        appearanceStore.themeIDDark = next.rawValue
        syncAppearanceFromStore()
    }

    func selectFontFamily(_ family: String) {
        appearanceStore.fontFamily = SSHTerminalAppearance.normalizedFontFamily(family)
        syncAppearanceFromStore()
    }

    func changeFont(by delta: CGFloat) {
        let base = CGFloat(appearanceStore.fontSize)
        let current = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize, delta: temporaryFontSizeDelta)
        let next = min(SSHTerminalAppearance.maxFontSize, max(SSHTerminalAppearance.minFontSize, current + delta))
        let nextDelta = next - base
        guard abs(next - fontSize) > 0.001 || abs(nextDelta - temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = nextDelta
        fontSize = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: next)
        terminal.syncPtyWindowSizeIfNeeded(force: true)
    }

    func resetFont() {
        let target = SSHTerminalAppearance.effectiveFontSize(baseSize: appearanceStore.fontSize)
        guard abs(temporaryFontSizeDelta) > 0.001 || abs(fontSize - target) > 0.001 else { return }
        temporaryFontSizeDelta = 0
        fontSize = target
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: target)
        terminal.syncPtyWindowSizeIfNeeded(force: true)
    }

    func setFontLigaturesEnabled(_ enabled: Bool) { appearanceStore.ligaturesEnabled = enabled; syncAppearanceFromStore() }
    func toggleFontLigatures() { setFontLigaturesEnabled(!appearanceStore.ligaturesEnabled) }
    func setVisualBellEnabled(_ enabled: Bool) { appearanceStore.visualBell = enabled; syncAppearanceFromStore() }
    func toggleVisualBell() { setVisualBellEnabled(!appearanceStore.visualBell) }
    func setOSC52Policy(_ policy: TerminalOSC52Policy) { appearanceStore.osc52Policy = policy; syncAppearanceFromStore() }
    func toggleAllowOSC52Clipboard() { setOSC52Policy(appearanceStore.osc52Policy == .block ? .allow : .block) }

    func focus(in window: NSWindow?) {
        hasUnreadOutput = false
        if let window, window.isVisible, terminal.window === window {
            _ = window.makeFirstResponder(terminal)
            terminal.resetCursorBlink()
        } else {
            terminal.requestFocusWhenAttached()
        }
    }

    func stop() {
        isStopped = true
        terminal.inProcessCallbacks = nil
        childSlot.terminateAndReap()
        if isRunning || isConnected {
            isRunning = false
            isConnected = false
            if exitCode == nil { statusText = "已停止" }
            turnState = .idle
            onStateChanged?()
        }
    }

    func toSessionItem(pendingApproval: WorkbenchPendingApproval? = nil) -> WorkbenchSessionItem {
        WorkbenchSessionItem(
            id: id, nodeID: WorkbenchNodeItem.localMacNodeID,
            title: title, directory: directory, statusText: statusText,
            isConnected: isConnected, isDetached: false, hasUnreadOutput: hasUnreadOutput,
            isLocalScaffold: isScaffoldOnly, launchCommand: launchCommand, agentKind: agentKind,
            turnState: pendingApproval != nil ? .waitingApproval : turnState,
            pendingApproval: pendingApproval,
            isOffline: !isScaffoldOnly && exitCode != nil && !isRunning
        )
    }

    static func buildEnvironment(base: [String: String], additionalEnv: [String: String] = [:]) -> [String: String] {
        LocalPTYProcessTransport.buildEnvironment(base: base, additionalEnv: additionalEnv)
    }
    static func resolveLoginShell(environment: [String: String]) -> String {
        LocalPTYProcessTransport.resolveLoginShell(environment: environment)
    }
    static func resolveArgv(shellPath: String, command: String?) -> [String] {
        LocalPTYProcessTransport.resolveArgv(shellPath: shellPath, command: command)
    }
    static func resolveWorkingDirectory(_ raw: String) -> String {
        LocalPTYProcessTransport.resolveWorkingDirectory(raw)
    }

    // MARK: - Private Setup

    private func configureTerminalView() {
        let prefs: UserDefaults? = isDemo ? nil : defaults
        SSHTerminalAppearance.apply(
            to: terminal, fontSize: fontSize, fontFamily: fontFamily,
            lineHeightMultiplier: lineHeightMultiplier, fontLigatures: fontLigaturesEnabled,
            scrollbackLimit: scrollbackLimit, cursorStyle: cursorStyle,
            theme: colorTheme, isDark: isDarkAppearance
        )
        terminal.optionAsMetaKey = SSHTerminalAppearance.preferredOptionAsMeta(defaults: prefs)
        terminal.copyOnSelectEnabled = SSHTerminalAppearance.preferredCopyOnSelect(defaults: prefs)
        terminal.confirmMultilinePasteEnabled = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: prefs)
        terminal.allowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting(defaults: prefs)
        terminal.allowRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: prefs)
        terminal.osc52Policy = osc52Policy
        terminal.visualBellEnabled = visualBellEnabled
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
        terminal.windowAttachmentChanged = { [weak self] attached in
            guard let self, attached else { return }
            self.enableMetalIfSupported(); self.terminal.syncPtyWindowSizeIfNeeded(force: true)
        }
    }

    private func observeAppearanceStore() {
        withObservationTracking {
            _ = appearanceStore.version
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppearanceStoreDidChange() }
            } else {
                Task { @MainActor [weak self] in self?.handleAppearanceStoreDidChange() }
            }
        }
    }

    private func handleAppearanceStoreDidChange() {
        observeAppearanceStore()
        syncAppearanceFromStore()
    }

    private func syncAppearanceFromStore() {
        guard !isApplyingAppearanceStore else { return }
        isApplyingAppearanceStore = true
        defer { isApplyingAppearanceStore = false }

        let targetFamily = SSHTerminalAppearance.normalizedFontFamily(appearanceStore.fontFamily)
        let targetFontSize = SSHTerminalAppearance.effectiveFontSize(
            baseSize: appearanceStore.fontSize,
            delta: temporaryFontSizeDelta
        )
        let targetLineHeight = CGFloat(appearanceStore.lineHeightMultiplier)
        let targetTheme = SSHTerminalAppearance.resolvedTheme(from: appearanceStore, isDark: isDarkAppearance)
        let targetLigatures = appearanceStore.ligaturesEnabled
        let targetCursorStyle = appearanceStore.cursorStyle
        let targetVisualBell = appearanceStore.visualBell
        let targetOSC52Policy = appearanceStore.osc52Policy
        let targetScrollback = appearanceStore.scrollbackLines

        var needsPtySizeSync = false
        let familyChanged = fontFamily != targetFamily
        let sizeChanged = abs(fontSize - targetFontSize) > 0.001
        if familyChanged { fontFamily = targetFamily }
        if sizeChanged { fontSize = targetFontSize }
        if familyChanged || sizeChanged {
            terminal.font = SSHTerminalAppearance.resolvedFont(family: targetFamily, size: targetFontSize)
            needsPtySizeSync = true
        }
        if abs(lastAppliedStoreLineHeight - targetLineHeight) > 0.0001 {
            lastAppliedStoreLineHeight = targetLineHeight
            if abs(lineHeightMultiplier - targetLineHeight) > 0.0001 { lineHeightMultiplier = targetLineHeight }
            if abs(terminal.lineHeightMultiplier - targetLineHeight) > 0.0001 { terminal.lineHeightMultiplier = targetLineHeight }
            needsPtySizeSync = true
        }
        if fontLigaturesEnabled != targetLigatures { fontLigaturesEnabled = targetLigatures }
        if terminal.fontLigaturesEnabled != targetLigatures { terminal.fontLigaturesEnabled = targetLigatures }
        if scrollbackLimit != targetScrollback { scrollbackLimit = targetScrollback }
        if terminal.getTerminal().options.scrollback != targetScrollback { terminal.changeScrollback(targetScrollback) }
        if lastAppliedStoreCursorStyle != targetCursorStyle {
            lastAppliedStoreCursorStyle = targetCursorStyle
            if cursorStyle != targetCursorStyle { cursorStyle = targetCursorStyle }
            terminal.getTerminal().setCursorStyle(SSHTerminalAppearance.swiftTermCursorStyle(for: targetCursorStyle))
        }
        if visualBellEnabled != targetVisualBell { visualBellEnabled = targetVisualBell }
        if terminal.visualBellEnabled != targetVisualBell { terminal.visualBellEnabled = targetVisualBell }
        if osc52Policy != targetOSC52Policy { osc52Policy = targetOSC52Policy }
        if terminal.osc52Policy != targetOSC52Policy { terminal.osc52Policy = targetOSC52Policy }
        if colorTheme != targetTheme { colorTheme = targetTheme }
        SSHTerminalAppearance.applyColors(to: terminal, theme: targetTheme, isDark: isDarkAppearance)
        if needsPtySizeSync { terminal.syncPtyWindowSizeIfNeeded(force: true) }
    }

    private func enableMetalIfSupported() {
        #if canImport(MetalKit)
        guard !isDemo, terminal.window != nil,
              SSHTerminalSession.isMetalHardwareSupported,
              terminal.metalRendererEnabled,
              !terminal.isUsingMetalRenderer else { return }
        try? terminal.setUseMetal(true)
        terminal.performSurfaceActivationRefresh(forceFullRedraw: true)
        #endif
    }

    #if !SSHMON_MAS
    private func attachRunningProcess(_ handle: LocalPTYChildHandle) {
        childSlot.replace(with: handle)?.terminateAndReap()
        let box = handle.box
        isRunning = true; isConnected = true
        statusText = "本地运行中 · PID \(handle.initialPID)"

        terminal.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { [weak self] in self?.isRunning == true },
            sendData: { [ioQueue, box] bytes, _ in ioQueue.async { box.enqueueWrite(bytes) } },
            deliverData: { [weak self, ioQueue, box] bytes in
                guard self?.isRunning == true, !bytes.isEmpty else { return false }
                return await withCheckedContinuation { continuation in
                    ioQueue.async { continuation.resume(returning: box.enqueueWrite(bytes)) }
                }
            },
            resize: { [weak self, box] cols, rows in
                let c = UInt16(clamping: max(1, cols)), r = UInt16(clamping: max(1, rows))
                self?.columns = Int(c); self?.rows = Int(r)
                box.resize(cols: c, rows: r)
            },
            terminate: { [weak self] in self?.stop() }
        )

        handle.start(
            onData: { [weak self] bytes in
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.terminal.receiveInProcessOutput(bytes)
                    if let onOutputChunk = self.onOutputChunk, bytes.count >= 6 {
                        let text = String(decoding: bytes, as: UTF8.self)
                        if WorkbenchQuotaCoordinator.containsQuotaHint(text) {
                            onOutputChunk(text)
                        }
                    }
                }
            },
            onExit: { [weak self, weak handle] tailBytes, code in
                Task { @MainActor [weak self, weak handle] in
                    guard let handle else { return }
                    self?.handleChildExit(handle: handle, tailBytes: tailBytes, code: code)
                }
            }
        )
        enableMetalIfSupported()
        terminal.syncPtyWindowSizeIfNeeded(force: true)
        onStateChanged?()
    }

    private func handleChildExit(handle: LocalPTYChildHandle, tailBytes: [UInt8], code: Int32) {
        guard childSlot.clearIfMatching(handle), !isStopped else { return }
        if !tailBytes.isEmpty { terminal.receiveInProcessOutput(tailBytes) }
        exitCode = code
        isRunning = false; isConnected = false
        turnState = code == 0 ? .idle : .failed
        statusText = "已退出（状态码 \(code)）"
        terminal.inProcessCallbacks = nil
        terminal.feed(text: "\r\n\u{1b}[2m[进程已退出，状态码 \(code)]\u{1b}[0m\r\n")
        onStateChanged?()
    }
    #endif
}
