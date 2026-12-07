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

    @ObservationIgnored let terminal: SSHShellView
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let colorTheme: TerminalColorTheme
    @ObservationIgnored private let fontFamily: String
    @ObservationIgnored private var isDarkAppearance: Bool
    @ObservationIgnored private var fdBox: PTYMasterDescriptorBox?
    @ObservationIgnored private var readSource: (any DispatchSourceRead)?
    @ObservationIgnored private var exitSource: (any DispatchSourceProcess)?
    @ObservationIgnored private(set) var childPID: pid_t?
    @ObservationIgnored private var hasRenderedDemoBanner = false
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.airtty.local-pty.io", qos: .userInteractive)

    @ObservationIgnored var onStateChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onNewTabRequested: (@MainActor () -> Void)?
    @ObservationIgnored var onCloseRequested: (@MainActor () -> Void)?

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
        self.terminal = SSHShellView(frame: CGRect(x: 0, y: 0, width: 760, height: 460))
        configureTerminalView()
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
            let launched = try LocalPTYProcessTransport.openAndSpawn(
                cols: cols, rows: rows, directory: directory, command: launchCommand, additionalEnv: additionalEnv
            )
            attachRunningProcess(pid: launched.pid, box: launched.box)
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
        let pidToSignal = childPID
        childPID = nil
        terminal.inProcessCallbacks = nil
        exitSource?.cancel(); exitSource = nil
        if let source = readSource { readSource = nil; source.cancel() } else { fdBox?.closeOnce() }
        fdBox = nil
        if let pid = pidToSignal, pid > 0 {
            _ = Darwin.kill(-pid, SIGHUP)
            _ = Darwin.kill(-pid, SIGTERM)
            var rawStatus: Int32 = 0
            _ = Darwin.waitpid(pid, &rawStatus, WNOHANG)
        }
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
            pendingApproval: pendingApproval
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
        terminal.closeTabRequested = { [weak self] in self?.onCloseRequested?() }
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
    private func attachRunningProcess(pid: pid_t, box: PTYMasterDescriptorBox) {
        childPID = pid; fdBox = box
        isRunning = true; isConnected = true
        statusText = "本地运行中 · PID \(pid)"

        terminal.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { [weak self] in self?.isRunning == true },
            sendData: { [ioQueue, box] bytes in ioQueue.async { box.write(bytes) } },
            resize: { [weak self, box] cols, rows in
                let c = UInt16(clamping: max(1, cols)), r = UInt16(clamping: max(1, rows))
                self?.columns = Int(c); self?.rows = Int(r)
                box.resize(cols: c, rows: r)
            },
            terminate: { [weak self] in self?.stop() }
        )

        let reader = DispatchSource.makeReadSource(fileDescriptor: box.rawFD, queue: ioQueue)
        reader.setEventHandler { [weak self, box] in
            let chunk = box.readAvailable()
            if !chunk.bytes.isEmpty {
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped else { return }
                    self.terminal.receiveInProcessOutput(chunk.bytes)
                }
            }
            if chunk.eof { Task { @MainActor [weak self] in self?.reapIfExited(pid: pid) } }
        }
        reader.setCancelHandler { box.closeOnce() }
        readSource = reader; reader.resume()

        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler { [weak self] in
            var rawStatus: Int32 = 0
            let waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
            let code: Int32 = waited == pid ? Self.decodeExit(rawStatus) : 0
            Task { @MainActor [weak self] in self?.handleChildExit(pid: pid, code: code) }
        }
        exitSource = procSource; procSource.resume()
        enableMetalIfSupported()
        terminal.syncPtyWindowSizeIfNeeded(force: true)
        onStateChanged?()
    }

    private func reapIfExited(pid: pid_t) {
        guard childPID == pid else { return }
        var rawStatus: Int32 = 0
        if Darwin.waitpid(pid, &rawStatus, WNOHANG) == pid {
            handleChildExit(pid: pid, code: Self.decodeExit(rawStatus))
        }
    }

    private func handleChildExit(pid: pid_t, code: Int32) {
        guard childPID == pid, !isStopped else { return }
        childPID = nil; exitCode = code
        isRunning = false; isConnected = false
        turnState = code == 0 ? .idle : .failed
        statusText = "已退出（状态码 \(code)）"
        terminal.inProcessCallbacks = nil
        exitSource?.cancel(); exitSource = nil
        readSource?.cancel(); readSource = nil
        fdBox = nil
        terminal.feed(text: "\r\n\u{1b}[2m[进程已退出，状态码 \(code)]\u{1b}[0m\r\n")
        onStateChanged?()
    }

    private static func decodeExit(_ raw: Int32) -> Int32 {
        let sig = raw & 0x7f
        return sig == 0 ? ((raw >> 8) & 0xff) : (128 + sig)
    }
    #endif
}
