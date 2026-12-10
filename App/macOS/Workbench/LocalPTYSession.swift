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
    var colorTheme: TerminalColorTheme
    var fontFamily: String
    var fontLigaturesEnabled: Bool

    @ObservationIgnored let terminal: SSHShellView
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var isDarkAppearance: Bool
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
        defaults: UserDefaults = .standard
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
        let shellName = URL(fileURLWithPath: Self.resolveLoginShell(environment: ProcessInfo.processInfo.environment)).lastPathComponent
        self.title = request.resolvedCommand ?? shellName
        self.statusText = isDemo ? "演示模式（已禁用本机 Shell 执行）" : "正在启动本机终端…"
        self.fontSize = SSHTerminalAppearance.preferredFontSize(defaults: isDemo ? nil : defaults)
        self.fontFamily = SSHTerminalAppearance.preferredFontFamily(defaults: isDemo ? nil : defaults)
        self.colorTheme = SSHTerminalAppearance.preferredTheme(defaults: isDemo ? nil : defaults)
        self.fontLigaturesEnabled = SSHTerminalAppearance.preferredFontLigaturesEnabled(defaults: isDemo ? nil : defaults)
        self.terminal = SSHShellView(frame: CGRect(x: 0, y: 0, width: 760, height: 460))
        configureTerminalView()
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
        SSHTerminalAppearance.applyColors(to: terminal, theme: colorTheme, isDark: isDark)
    }

    func selectTheme(_ next: TerminalColorTheme) {
        colorTheme = next
        if !isDemo { SSHTerminalAppearance.savePreferredTheme(next, defaults: defaults) }
        SSHTerminalAppearance.applyColors(to: terminal, theme: next, isDark: isDarkAppearance)
    }

    func selectFontFamily(_ family: String) {
        fontFamily = family
        if !isDemo { SSHTerminalAppearance.savePreferredFontFamily(family, defaults: defaults) }
        terminal.font = SSHTerminalAppearance.resolvedFont(family: family, size: fontSize)
        terminal.syncPtyWindowSizeIfNeeded(force: true)
    }

    func changeFont(by delta: CGFloat) {
        applyFontSize(min(22, max(10, fontSize + delta)))
    }

    func resetFont() {
        applyFontSize(SSHTerminalAppearance.defaultFontSize)
    }

    func setFontLigaturesEnabled(_ enabled: Bool) {
        fontLigaturesEnabled = enabled
        if !isDemo { SSHTerminalAppearance.savePreferredFontLigaturesEnabled(enabled, defaults: defaults) }
        terminal.fontLigaturesEnabled = enabled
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
            fontLigatures: SSHTerminalAppearance.preferredFontLigaturesEnabled(defaults: prefs),
            scrollbackLimit: SSHTerminalAppearance.preferredScrollbackLimit(defaults: prefs),
            theme: colorTheme, isDark: isDarkAppearance
        )
        terminal.optionAsMetaKey = SSHTerminalAppearance.preferredOptionAsMeta(defaults: prefs)
        terminal.copyOnSelectEnabled = SSHTerminalAppearance.preferredCopyOnSelect(defaults: prefs)
        terminal.confirmMultilinePasteEnabled = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: prefs)
        terminal.osc52Policy = SSHTerminalAppearance.preferredOSC52Policy(defaults: prefs)
        terminal.visualBellEnabled = SSHTerminalAppearance.preferredVisualBellEnabled(defaults: prefs)
        terminal.clearRequested = { [weak self] in self?.clearScreen() }
        terminal.newTabRequested = { [weak self] in self?.onNewTabRequested?() }
        terminal.newTabInCurrentDirectoryRequested = { [weak self] in self?.onNewTabInCurrentDirectoryRequested?() }
        terminal.closeTabRequested = { [weak self] in self?.onCloseRequested?() }
        terminal.switchTabByDeltaRequested = { [weak self] delta in self?.onSwitchTabByDeltaRequested?(delta) }
        terminal.selectTabIndexRequested = { [weak self] digit in self?.onSelectTabIndexRequested?(digit) }
        terminal.openCommandPaletteRequested = { [weak self] in self?.onOpenCommandPaletteRequested?() }
        terminal.fontAdjustment = { [weak self] d in if let self { self.applyFontSize(min(22, max(10, self.fontSize + d))) } }
        terminal.resetFontRequested = { [weak self] in self?.applyFontSize(SSHTerminalAppearance.defaultFontSize) }
        terminal.windowAttachmentChanged = { [weak self] attached in
            guard let self, attached else { return }
            self.enableMetalIfSupported(); self.terminal.syncPtyWindowSizeIfNeeded(force: true)
        }
    }

    private func applyFontSize(_ next: CGFloat) {
        fontSize = next
        terminal.font = SSHTerminalAppearance.resolvedFont(family: fontFamily, size: next)
        if !isDemo { SSHTerminalAppearance.savePreferredFontSize(next, defaults: defaults) }
        terminal.syncPtyWindowSizeIfNeeded(force: true)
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
