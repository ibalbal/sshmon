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
        case interactiveTUI
        case abnormal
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
    @Published private(set) var status: Status
    @Published private(set) var message = ""
    @Published private(set) var columns = 80
    @Published private(set) var rows = 24
    @Published private(set) var fontSize: CGFloat
    @Published private(set) var historyOffset = 0
    @Published private(set) var hasNewOutput = false
    @Published private(set) var canCopy = false
    @Published private(set) var hasStarted = false
    @Published var inputFocused = false
    @Published var isPinned = true
    @Published private(set) var optionAsMeta = false
    @Published private(set) var confirmMultilinePaste = true
    @Published private(set) var pendingMultilinePaste: PendingMultilinePaste?
    @Published private(set) var colorTheme: TerminalColorTheme
    @Published private(set) var fontFamily: String
    @Published private(set) var remoteDirectory = ""
    @Published private(set) var fullRemoteDirectory = ""
    @Published private(set) var bellActive = false
    @Published private(set) var activeCommand = ""
    @Published private(set) var isStreamingOutput = false
    @Published private(set) var inAlternateScreen = false
    @Published private(set) var hasUnreadOutput = false
    private var oscPromptDirectory = ""
    private var streamQuietTask: Task<Void, Never>?
    private var lastOutputActivityAt: ContinuousClock.Instant = .now
    private var burstWindowStartAt: ContinuousClock.Instant = .now
    private var burstAccumulatedBytes: Int = 0
    private var directoryProbeTask: Task<Void, Never>?
    private var directoryChangeSeq: UInt64 = 0
    var isPresented = false {
        didSet {
            if isPresented && hasUnreadOutput {
                hasUnreadOutput = false
            }
        }
    }
    var didConnect: (() -> Void)?
    var onRemoteDirectoryChanged: ((String) -> Void)?
    var onHeuristicDirectoryChanged: ((String) -> Void)?
    var shouldLiveSyncDirectory: (() -> Bool)?
    var onTabShortcut: ((TabShortcutAction) -> Void)?

    static func installTabShortcutHandler(
        for session: SSHTerminalSession,
        tabsProvider: @escaping () -> [SSHTerminalSession],
        addSameServerTab: @escaping () -> Void,
        closeTab: @escaping (UUID) -> Void,
        selectTab: @escaping (UUID) -> Void
    ) {
        let sessionID = session.id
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
        fontFamily = initialFontFamily
        status = .idle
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
        case .preview:
            if inAlternateScreen { return .interactiveTUI }
            if !activeCommand.isEmpty || isStreamingOutput { return .runningCommand }
            return .idlePrompt
        case .connected:
            if inAlternateScreen { return .interactiveTUI }
            if !activeCommand.isEmpty || isStreamingOutput { return .runningCommand }
            return .idlePrompt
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
            if inAlternateScreen {
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            }
            if !activeCommand.isEmpty {
                return activeCommand
            }
            let dir = compactDirectoryLabel
            return dir.isEmpty ? "终端预览" : "\(dir) · 预览"
        case .connected:
            if inAlternateScreen {
                return activeCommand.isEmpty ? "全屏交互" : activeCommand
            }
            if !activeCommand.isEmpty {
                return activeCommand
            }
            if isStreamingOutput {
                return "正在输出…"
            }
            let dir = compactDirectoryLabel
            return dir.isEmpty ? "空闲待命" : "\(dir) · 空闲"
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
        let targetHeight = max(80, floor(windowSize.height - 70))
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
        stop()
        hasStarted = true
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = ""
        activeCommand = ""
        isStreamingOutput = false
        inAlternateScreen = false
        hasUnreadOutput = false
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
                didConnect?()
                flushQueuedCommandIfNeeded()
                schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 260)
                if launch.credentialWarning { message = "已连接；凭据未能保存到钥匙串。" }
                if isPresented && focusOnConnect { terminal.window?.makeFirstResponder(terminal) }
            } catch {
                guard !Task.isCancelled, generation == current else { return }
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
        bellTask?.cancel(); bellTask = nil
        streamQuietTask?.cancel(); streamQuietTask = nil
        directoryProbeTask?.cancel(); directoryProbeTask = nil
        if bellActive { bellActive = false }
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = ""
        activeCommand = ""
        isStreamingOutput = false
        inAlternateScreen = false
        hasUnreadOutput = false
        pendingMultilinePaste = nil
        presenter.cancel(hostID: authenticationScope)
        terminal.acceptsShellInput = false
        if terminal.process.running { terminal.terminate() }
        connection?.cancel(); connection = nil
        if !isDemo { status = hasStarted ? .ended : .idle }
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
    }

    private func handleOutputActivity(byteCount: Int, alternateScreen: Bool) {
        if inAlternateScreen != alternateScreen {
            inAlternateScreen = alternateScreen
            if !alternateScreen {
                // Exiting vim/htop/tmux/yazi alternate screen returns to shell prompt
                activeCommand = ""
                schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 180)
            }
        }
        if !isPresented && hasStarted && !hasUnreadOutput {
            hasUnreadOutput = true
        }
        let nowInstant = ContinuousClock.now
        if nowInstant - burstWindowStartAt > .milliseconds(220) {
            burstWindowStartAt = nowInstant
            burstAccumulatedBytes = byteCount
        } else {
            burstAccumulatedBytes += byteCount
        }
        lastOutputActivityAt = nowInstant

        // Avoid flipping @Published `isStreamingOutput` (and mounting a 12Hz SwiftUI TimelineView spinner)
        // on small interactive keystroke echoes at an idle shell prompt!
        let shouldMarkStreaming = !alternateScreen && (!activeCommand.isEmpty || burstAccumulatedBytes >= 512)
        if shouldMarkStreaming && !isStreamingOutput {
            isStreamingOutput = true
        }
        guard isStreamingOutput || !activeCommand.isEmpty else { return }
        guard streamQuietTask == nil else { return }
        streamQuietTask = Task { @MainActor [weak self] in
            defer { self?.streamQuietTask = nil }
            while let self, !Task.isCancelled {
                let quietDeadline = self.lastOutputActivityAt + .milliseconds(1_200)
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
            if !nowAlt, self.looksLikeIdlePromptBeforeCursor() {
                if !self.activeCommand.isEmpty {
                    self.activeCommand = ""
                }
                if self.shouldLiveSyncDirectory?() == true {
                    self.schedulePostCommandDirectorySync(cdTarget: nil, delayMilliseconds: 40)
                }
            }
        }
    }

    private func handleInterruptSent() {
        if !terminal.isAlternateScreen, !activeCommand.isEmpty {
            activeCommand = ""
        }
    }

    func looksLikeIdlePromptBeforeCursor() -> Bool {
        let term = terminal.getTerminal()
        let col = max(0, term.buffer.x)
        guard col > 0 else { return false }
        let fullRow = term.getLine(row: term.buffer.y)?.translateToString(trimRight: false, skipNullCellsFollowingWide: true) ?? ""
        let prefix = String(fullRow.prefix(min(fullRow.count, col + 1))).trimmingCharacters(in: .whitespaces)
        guard let last = prefix.last,
              (last == "$" || last == "#" || last == "%" || last == "❯" || last == "➜" || last == ">") else {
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

    func recordSubmittedCommandLine(_ echoedRow: String) {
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
                activeCommand = ""
            }
            return
        }
        if activeCommand != extracted {
            activeCommand = extracted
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

            // 1. SSH connections: probe real foreground shell CWD via multiplexed ControlMaster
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

            // 2. If OSC 7 / OSC 0 already updated directory after Enter was pressed, nothing else needed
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
        return String(summary.prefix(28))
    }

    func showPreview() {
        guard isDemo, !previewShown else { return }
        previewShown = true
        hasStarted = true; status = .preview
        oscPromptDirectory = "~"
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
        deploy\u{1b}[38;2;154;201;169m@\(cleanLabel(server.displayName))\u{1b}[0m:\u{1b}[38;2;139;172;196m~\u{1b}[0m$ 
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
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
        }
        let cleaned = cleanLabel(SSHOutputSanitizer.clean(title))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        // Strip leading `user@host:` or `user@host ` prefixes commonly set by bash/zsh precmd
        var body = cleaned
        if let range = body.range(of: #"^[^@\s]+@[^:\s]+[:\s]+"#, options: .regularExpression) {
            body = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard !body.isEmpty else { return }

        let lower = body.lowercased()
        let idleShellNames: Set<String> = ["bash", "-bash", "zsh", "-zsh", "sh", "-sh", "fish", "-fish", "login"]
        if idleShellNames.contains(lower) {
            if !nowAlt, !activeCommand.isEmpty { activeCommand = "" }
            return
        }
        // Directory-only title (e.g. `~/app`, `/var/log`, `~/app — zsh`, `C:\Users\Admin`) means shell returned to prompt
        let isWindowsTitlePath = body.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
        if body.hasPrefix("~") || body.hasPrefix("/") || isWindowsTitlePath {
            let pathPart = body.components(separatedBy: " — ").first?
                .components(separatedBy: " - ").first?
                .trimmingCharacters(in: .whitespaces) ?? body
            let looksLikeCommandFlag = pathPart.contains(" -")
            if !looksLikeCommandFlag {
                let short = String(pathPart.prefix(64))
                if oscPromptDirectory != short { oscPromptDirectory = short }
                if !nowAlt {
                    if !activeCommand.isEmpty { activeCommand = "" }
                    publishVerifiedDirectory(pathPart)
                }
                return
            }
        }
        // Strip leading Braille / star spinner glyphs commonly animated at 10-15Hz in AI CLI OSC titles
        body = Self.stripLeadingCLISpinnerPrefix(body)
        guard !body.isEmpty else { return }

        let compact = String(body.prefix(28))
        if activeCommand != compact {
            activeCommand = compact
        }
    }

    static func stripLeadingCLISpinnerPrefix(_ raw: String) -> String {
        let spinnerGlyphs: Set<Character> = [
            "✳", "✶", "✻", "✽", "✢", "·", "•", "◐", "◓", "◑", "◒", "◴", "◷", "◶", "◵", "⏳", "🔄"
        ]
        var sub = Substring(raw).drop(while: { ch in
            if ch.isWhitespace { return true }
            if spinnerGlyphs.contains(ch) { return true }
            if ch.unicodeScalars.allSatisfy({ (0x2800...0x28FF).contains($0.value) || $0.value == 0xFE0F }) {
                return true
            }
            return false
        })
        if sub.hasPrefix("- ") || sub.hasPrefix("— ") {
            sub = sub.dropFirst(2).drop(while: \.isWhitespace)
        }
        return String(sub)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        // Receiving OSC 7 from shell precmd confirms the foreground command finished and returned to prompt.
        let nowAlt = terminal.isAlternateScreen
        if inAlternateScreen != nowAlt {
            inAlternateScreen = nowAlt
        }
        if !nowAlt && !activeCommand.isEmpty {
            activeCommand = ""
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
        streamQuietTask?.cancel(); streamQuietTask = nil
        status = exitCode == 0 ? .ended : .failed
        message = exitCode == 0 ? "" : "SSH 会话已中断，输出已保留。"
        remoteDirectory = ""
        fullRemoteDirectory = ""
        oscPromptDirectory = ""
        activeCommand = ""
        isStreamingOutput = false
        inAlternateScreen = false
        terminal.acceptsShellInput = false
        connection?.cancel(); connection = nil
        terminal.feed(text: "\r\n\u{1b}[90m会话已结束。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
    }
}


struct SSHTerminalPane: View {
    @ObservedObject var session: SSHTerminalSession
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
    var openServerTab: (UUID) -> Void = { _ in }
    let connect: () -> Void
    let collapse: () -> Void
    var showsPin: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectiveTabs: [SSHTerminalSession] {
        tabs.isEmpty ? [session] : tabs
    }
    private var appIsDark: Bool { colorScheme == .dark }
    private var isDark: Bool { session.colorTheme.resolvesDark(appIsDark: appIsDark) }
    private var canvasColor: Color {
        Color(nsColor: SSHTerminalAppearance.swiftUICanvasColor(theme: session.colorTheme, appIsDark: appIsDark))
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
    private var isDisconnectedAfterStart: Bool {
        !session.isDemo && session.hasStarted && (session.status == .ended || session.status == .failed)
    }

    var body: some View {
        ZStack {
            TerminalGlass(isDark: isDark)
            canvasColor.opacity(reduceTransparency ? 1 : (isDark ? 0.93 : 0.96))
            VStack(spacing: 0) {
                toolbar
                    .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
                if let pendingPaste = session.pendingMultilinePaste {
                    multilinePasteBanner(pendingPaste)
                        .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
                }
                ZStack(alignment: .bottomTrailing) {
                    if session.hasStarted {
                        TerminalEmulator(view: session.terminal).id(session.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                    } else { emptyState }

                    HStack(spacing: 8) {
                        if isDisconnectedAfterStart {
                            Button(action: connect) {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise")
                                    Text(session.status == .failed ? "连接已中断 · 点击重连" : "会话已结束 · 点击重连")
                                }
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 12).padding(.vertical, 7)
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
                                }.font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .foregroundStyle(primaryText)
                                    .background(pillBackground, in: Capsule())
                                    .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                            }.buttonStyle(.plain).help("返回最新输出并恢复跟随")
                                .accessibilityLabel(session.hasNewOutput ? "有新输出，返回最新" : "返回最新输出")
                                .transition(.opacity)
                        }
                    }
                    .padding(.trailing, 16).padding(.bottom, 8)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                statusBar
            }
        }.foregroundStyle(primaryText).ignoresSafeArea()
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
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.historyOffset > 0 || isDisconnectedAfterStart)
    }

    private var toolbar: some View {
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
                                close: { closeTab(tab.id) }
                            )
                            .id(tab.id)
                        }
                    }
                    .padding(.vertical, 5)
                }
                .onChange(of: session.id) { _, activeID in
                    session.markRead()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        proxy.scrollTo(activeID, anchor: .center)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                Button(action: addSameServerTab) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("在当前服务器（\(cleanLabel(session.server.displayName))）再开一个终端标签页")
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
                    Image(systemName: "server.rack")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondary)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("选择其他服务器打开终端标签页")
                .accessibilityLabel("打开其他服务器终端")
            }

            lineSeparator.frame(width: 1, height: 14)

            HStack(spacing: 2) {
                if !session.isDemo {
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
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("关闭终端页面（不中断后台 SSH 连接）")
                .accessibilityLabel("关闭终端页面")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private var appearanceMenu: some View {
        Menu {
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
            Image(systemName: "paintpalette")
                .foregroundStyle(session.colorTheme == .adaptive ? secondary : mint)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("终端配色、字体与按键选项（当前：\(session.colorTheme.shortTitle)）")
        .accessibilityLabel("终端配色与按键设置")
    }

    private func bindTabShortcuts() {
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

    private func multilinePasteBanner(_ pending: SSHTerminalSession.PendingMultilinePaste) -> some View {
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

    private var statusBar: some View {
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

private struct TerminalBottomStatusBar: View {
    @ObservedObject var session: SSHTerminalSession
    @ObservedObject var hostState: HostState
    let monitorCollapsed: Bool
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let lineSeparator: Color
    let reduceMotion: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    ServerOnlineStatusIndicator(
                        hostState: hostState,
                        now: now,
                        mint: mint,
                        secondary: secondary,
                        reduceMotion: reduceMotion
                    )
                    Text("·").foregroundStyle(secondary.opacity(0.6))
                    SSHLightningStatusIndicator(
                        session: session,
                        mint: mint,
                        secondary: secondary,
                        reduceMotion: reduceMotion
                    )
                }

                if monitorCollapsed {
                    Spacer(minLength: 6)
                    collapsedTelemetryStrip(at: now)
                        .transition(.opacity)
                }

                Spacer(minLength: 6)

                HStack(spacing: 8) {
                    if session.historyOffset > 0 {
                        Text("历史 · 距最新 \(session.historyOffset) 行")
                            .foregroundStyle(mint)
                            .lineLimit(1)
                    }
                    Text("UTF-8")
                    if session.hasStarted {
                        Text("\(session.columns) × \(session.rows)")
                            .monospacedDigit()
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .font(.system(size: 10))
            .foregroundStyle(secondary)
            .padding(.horizontal, 14)
            .frame(height: 24)
            .overlay(alignment: .top) { lineSeparator.frame(height: 0.5) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: monitorCollapsed)
        }
    }

    @ViewBuilder
    private func collapsedTelemetryStrip(at date: Date) -> some View {
        let hasLiveOrCached = hostState.isDemo || hostState.isMonitoring || hostState.snapshot != nil
        if hasLiveOrCached {
            let fresh = hostState.isDemo || (hostState.isMonitoring && !hostState.isStale(at: date))
            let cpuVal = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 24.6)
                : hostState.snapshot?.cpu?.overallPercent
            let memUsage = hostState.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil }
            let memVal = hostState.isDemo
                ? (hostState.demoMaximum ? 100.0 : 38.2)
                : memUsage?.usedPercent
            let upText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "1.2 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.transmitBytesPerSecond)
            let downText = hostState.isDemo
                ? (hostState.demoMaximum ? "999 MB/s" : "8.6 MB/s")
                : MetricFormat.rate(hostState.selectedNetwork?.receiveBytesPerSecond)

            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    Text("CPU").foregroundStyle(secondary)
                    Text(MetricFormat.percent(cpuVal))
                        .fontWeight(.medium)
                        .foregroundStyle(!fresh ? secondary : ((cpuVal ?? 0) >= 85 ? MonitorColor.copper : mint))
                }
                lineSeparator.frame(width: 1, height: 10)
                HStack(spacing: 3) {
                    Text("内存").foregroundStyle(secondary)
                    Text(MetricFormat.percent(memVal))
                        .fontWeight(.medium)
                        .foregroundStyle(!fresh ? secondary : ((memVal ?? 0) >= 90 ? MonitorColor.copper : primaryText))
                }
                .help(memUsage.map { "已用 \(MetricFormat.bytes($0.usedBytes)) / 总量 \(MetricFormat.bytes($0.totalBytes))" } ?? "内存使用率")
                lineSeparator.frame(width: 1, height: 10)
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.up").font(.system(size: 8, weight: .semibold))
                        Text(upText)
                    }
                    .foregroundStyle(fresh ? mint : secondary)
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.down").font(.system(size: 8, weight: .semibold))
                        Text(downText)
                    }
                    .foregroundStyle(fresh ? MonitorColor.blue : secondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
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
    let isSelected: Bool
    let isDark: Bool
    let mint: Color
    let primaryText: Color
    let secondary: Color
    let reduceMotion: Bool
    let select: () -> Void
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
        Color(red: 0.98, green: 0.66, blue: 0.22)
    }
    private var contextTint: Color {
        if !tab.activeCommand.isEmpty {
            return isSelected ? secondary.opacity(0.92) : secondary.opacity(0.72)
        }
        return isSelected ? secondary.opacity(0.76) : secondary.opacity(0.58)
    }
    private var surfaceFill: Color {
        if isSelected {
            return isDark ? Color.white.opacity(0.095) : Color.black.opacity(0.065)
        }
        if hovered {
            return isDark ? Color.white.opacity(0.048) : Color.black.opacity(0.038)
        }
        return .clear
    }
    private var borderStroke: Color {
        guard isSelected else { return .clear }
        if isAbnormal {
            return coralRed.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.075)
    }
    private var activeUnderlineTint: Color {
        if isAbnormal { return coralRed }
        if activityState == .connecting { return warmAmber }
        if activityState == .interactiveTUI { return MonitorColor.blue }
        return mint
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: select) {
                HStack(spacing: 6) {
                    statusIndicator
                        .frame(width: 13, height: 13, alignment: .center)

                    HStack(spacing: 4) {
                        Text(tab.tabServerTitle)
                            .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? primaryText : secondary.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)

                        if let inlineContext = tab.tabInlineContext {
                            Text("—")
                                .font(.system(size: 10))
                                .foregroundStyle(secondary.opacity(0.45))
                            Text(inlineContext)
                                .font(.system(size: 10.5, weight: .regular, design: tab.activeCommand.isEmpty ? .default : .monospaced))
                                .foregroundStyle(contextTint)
                                .lineLimit(1)
                                .truncationMode(tab.activeCommand.isEmpty ? .middle : .tail)
                        }
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 2)
                .frame(height: 27, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltipText)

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
            .opacity((isSelected || hovered) ? 1 : 0)
            .allowsHitTesting(isSelected || hovered)
            .onHover { closeHovered = $0 }
            .help("关闭此终端标签页（保持后台 SSH 连接不断开）")
            .accessibilityLabel("关闭 \(tab.tabServerTitle) 标签页")
            .padding(.trailing, 5)
        }
        .frame(minWidth: 104, maxWidth: 210, minHeight: 27, maxHeight: 27)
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
                ITermMicroSpinner(tint: isSelected ? mint : skyBlue, paused: reduceMotion)
            case .interactiveTUI:
                Image(systemName: "apple.terminal")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(MonitorColor.blue)
            case .idlePrompt:
                if !isSelected && tab.hasUnreadOutput {
                    Circle()
                        .fill(skyBlue)
                        .frame(width: 6, height: 6)
                        .shadow(color: skyBlue.opacity(0.45), radius: 2)
                        .help("后台终端有新输出")
                } else {
                    Circle()
                        .fill(mint.opacity(isSelected ? 0.95 : 0.58))
                        .frame(width: 6, height: 6)
                }
            case .abnormal:
                Circle()
                    .fill(coralRed)
                    .frame(width: 6, height: 6)
            case .unstarted:
                Circle()
                    .strokeBorder(secondary.opacity(0.45), lineWidth: 1.2)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var tooltipText: String {
        var parts = [tab.tabServerTitle, tab.tabActivitySubtitle]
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

private struct ServerOnlineStatusIndicator: View {
    @ObservedObject var hostState: HostState
    let now: Date
    let mint: Color
    let secondary: Color
    let reduceMotion: Bool
    @State private var blinking = false

    private var isOnline: Bool {
        hostState.isDemo || (hostState.isMonitoring && !hostState.isStale(at: now) && hostState.alertMessage.isEmpty && !hostState.hostKeyChanged)
    }
    private var isConnecting: Bool {
        !hostState.isDemo && hostState.connecting
    }
    private var isAbnormal: Bool {
        guard !hostState.isDemo else { return false }
        return hostState.hostKeyChanged
            || !hostState.diagnostic.isEmpty
            || !hostState.alertMessage.isEmpty
            || (hostState.isMonitoring && hostState.isStale(at: now))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }
    private var tint: Color {
        if isAbnormal { return .red }
        if isOnline { return mint }
        if isConnecting { return .orange }
        return secondary.opacity(0.6)
    }
    private var statusLabel: String {
        if hostState.isDemo { return "联网正常" }
        if isAbnormal { return "监控异常" }
        if isOnline { return "联网正常" }
        if isConnecting { return "连接中" }
        return "未监控"
    }

    var body: some View {
        Button {
            guard !hostState.isDemo else { return }
            if hostState.isMonitoring || hostState.connecting {
                hostState.disconnect()
            } else {
                hostState.connectSelected?()
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                    .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                    .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)
                Text(statusLabel)
                    .foregroundStyle(isAbnormal ? Color.red.opacity(0.92) : secondary)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .help("\(cleanLabel(hostState.title)) · \(hostState.isDemo ? "演示模式" : hostState.connectionMessage)\(hostState.isDemo ? "" : "（点击切换监控连接）")")
        .accessibilityLabel("服务器联网状态：\(statusLabel)")
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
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

private struct SSHLightningStatusIndicator: View {
    @ObservedObject var session: SSHTerminalSession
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

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(iconTint)
                .scaleEffect(session.bellActive ? 1.25 : 1.0)
                .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)

            if session.status == .connected {
                Text(session.isPeerDirect ? cleanLabel(session.server.displayName) : "\(session.userLabel)@\(cleanLabel(session.server.host))")
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !session.remoteDirectory.isEmpty {
                    Text("·")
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

private struct TerminalGlass: NSViewRepresentable {
    let isDark: Bool
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = isDark ? .hudWindow : .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = isDark ? .hudWindow : .underWindowBackground
    }
}
