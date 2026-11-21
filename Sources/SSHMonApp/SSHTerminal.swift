import AppKit
import Combine
import SwiftUI
import SwiftTerm
import SSHMonCore

private typealias Color = SwiftUI.Color

/// Owns one interactive shell, independently from monitoring and other hosts.
@MainActor
final class SSHTerminalSession: ObservableObject, @preconcurrency LocalProcessTerminalViewDelegate {
    enum Status { case idle, preview, connecting, connected, ended, failed }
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
    @Published private(set) var colorTheme: TerminalColorTheme
    @Published private(set) var fontFamily: String
    @Published private(set) var remoteDirectory = ""
    @Published private(set) var bellActive = false
    var isPresented = false
    var didConnect: (() -> Void)?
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

    init(server: ServerDefinition,
         isDemo: Bool,
         presenter: AuthenticationPresenter,
         jumpHost: SSHJumpChannel? = nil,
         useSavedCredentials: @escaping () -> Bool = { true },
         netdURLProvider: @escaping () -> URL? = { SSHAppSupport.netdURL() },
         meshControlSocketProvider: @escaping () -> String? = { nil },
         ensureMeshDaemonReady: @escaping () async -> Bool = { true }) {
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
        let initialTheme = isDemo ? .adaptive : SSHTerminalAppearance.preferredTheme()
        let initialFontFamily = isDemo ? SSHTerminalAppearance.autoFontID : SSHTerminalAppearance.preferredFontFamily()
        fontSize = initialFontSize
        optionAsMeta = initialOptionAsMeta
        colorTheme = initialTheme
        fontFamily = initialFontFamily
        status = .idle
        terminal = SSHShellView(frame: NSRect(x: 0, y: 0, width: 680, height: 350))
        terminal.processDelegate = self
        terminal.acceptsShellInput = false
        terminal.optionAsMetaKey = initialOptionAsMeta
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
        terminal.reconnectRequested = { [weak self] in
            guard let self, !self.isDemo else { return }
            self.start(focusOnConnect: true)
        }
        terminal.bellTriggered = { [weak self] in self?.triggerBell() }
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

    /// Pre-sizes the underlying emulator to the destination expanded pane geometry BEFORE
    /// `ServerDetailPresentation` freezes layout or `startProcess` forks the PTY.
    /// Prevents starting zsh/p10k at a dummy 680x350 size and then resizing mid-startup
    /// (which leaves an orphan PROMPT_SP `%` at row 0 and reprints duplicate prompts).
    func prepareViewport(windowSize: CGSize, monitorWidth: CGFloat) {
        let paneWidth = windowSize.width - monitorWidth - 1
        let targetWidth = max(200, floor(paneWidth - 24))
        let targetHeight = max(80, floor(windowSize.height - 64))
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
        if bellActive { bellActive = false }
        remoteDirectory = ""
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
        bellTask?.cancel()
        if !bellActive { bellActive = true }
        bellTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            self?.bellActive = false
        }
    }

    func showPreview() {
        guard isDemo, !previewShown else { return }
        previewShown = true
        hasStarted = true; status = .preview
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
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { /* Keep the trusted host identity in the chrome. */ }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        let next: String
        if let directory, !directory.isEmpty {
            let rawPath: String
            if let url = URL(string: directory), url.scheme?.lowercased() == "file" {
                rawPath = url.path
            } else {
                rawPath = directory
            }
            let sanitized = cleanLabel(SSHOutputSanitizer.clean(rawPath))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            next = String(sanitized.prefix(64))
        } else {
            next = ""
        }
        if remoteDirectory != next {
            remoteDirectory = next
        }
    }
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard status == .connected else { return }
        status = exitCode == 0 ? .ended : .failed
        message = exitCode == 0 ? "" : "SSH 会话已中断，输出已保留。"
        remoteDirectory = ""
        terminal.acceptsShellInput = false
        connection?.cancel(); connection = nil
        terminal.feed(text: "\r\n\u{1b}[90m会话已结束。按回车键或点击右上角重新连接。\u{1b}[0m\r\n")
    }
}


struct SSHTerminalPane: View {
    @ObservedObject var session: SSHTerminalSession
    let connect: () -> Void
    let collapse: () -> Void
    var showsPin: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                ZStack(alignment: .bottomTrailing) {
                    if session.hasStarted {
                        TerminalEmulator(view: session.terminal).id(session.server.id)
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
            .onAppear {
                session.refreshAppearance(isDark: colorScheme == .dark)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.historyOffset > 0 || isDisconnectedAfterStart)
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            Image(systemName: "terminal").font(.system(size: 11.5)).foregroundStyle(secondary)
            Text(cleanLabel(session.server.displayName)).font(.system(size: 12, weight: .semibold))
                .lineLimit(1).truncationMode(.middle).help(session.server.host)
            Text(session.userLabel).font(.system(size: 11)).foregroundStyle(secondary).lineLimit(1)
            Spacer(minLength: 8)
            if session.status == .connecting {
                ProgressView().controlSize(.mini).help("正在连接 SSH")
            } else if !session.isDemo && session.hasStarted {
                if session.status == .connected {
                    Button { session.stop() } label: {
                        Image(systemName: "bolt.slash")
                    }
                    .help(session.isPeerDirect ? "断开直连终端" : "断开 SSH")
                    .accessibilityLabel(session.isPeerDirect ? "断开直连终端" : "断开 SSH")
                } else {
                    Button(action: connect) { Image(systemName: "arrow.clockwise") }
                        .help("重新连接").accessibilityLabel("重新连接 SSH")
                }
            }
            if session.inputFocused {
                Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(secondary)
                    .help("终端输入中；明确点击另一台服务器才会切换")
                    .accessibilityLabel("终端输入已锁定服务器")
            }
            Button(action: session.clearScreen) { Image(systemName: "eraser") }
                .disabled(!session.hasStarted).help("清屏（⌘K）").accessibilityLabel("清空终端屏幕")
            Button(action: session.findInOutput) { Image(systemName: "magnifyingglass") }
                .disabled(!session.hasStarted).help("查找输出（⌘F）").accessibilityLabel("查找终端输出")
            Button(action: session.copyOutput) { Image(systemName: "doc.on.doc") }
                .disabled(!session.canCopy).help("复制选中文字（⌘C）").accessibilityLabel("复制选中的终端输出")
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
            } label: {
                Image(systemName: "paintpalette")
                    .foregroundStyle(session.colorTheme == .adaptive ? secondary : mint)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("终端配色与字体（当前：\(session.colorTheme.shortTitle)）")
            .accessibilityLabel("终端配色与字体")
            if showsPin {
                Button { session.isPinned.toggle() } label: {
                    Image(systemName: session.isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(session.isPinned ? mint : secondary)
                }
                .help(session.isPinned ? "已常驻桌面（切换应用不隐藏；点击取消）" : "固定在桌面（切换应用或点击外部时不隐藏）")
                .accessibilityLabel(session.isPinned ? "取消常驻桌面" : "固定终端窗口")
            }
            Menu {
                Button("粘贴…") { session.terminal.paste(NSNull()) }.disabled(session.status != .connected)
                Divider()
                Toggle("将 Option 作为 Meta 键", isOn: Binding(
                    get: { session.optionAsMeta },
                    set: { enabled in
                        if session.optionAsMeta != enabled {
                            session.toggleOptionAsMeta()
                        }
                    }
                ))
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("终端粘贴与按键选项")
                .accessibilityLabel("终端更多操作")
            Button(action: collapse) {
                Image(systemName: "xmark.rectangle")
                    .foregroundStyle(secondary)
            }
            .help("关闭终端（下次仅打开监控）").accessibilityLabel("关闭终端")
        }.font(.system(size: 11)).buttonStyle(MonitorControlStyle(icon: true))
            .padding(.leading, 16).padding(.trailing, 10).frame(height: 34)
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
        HStack(spacing: 6) {
            Circle()
                .fill(session.bellActive ? MonitorColor.text : statusColor)
                .frame(width: 4, height: 4)
                .scaleEffect(session.bellActive ? 1.35 : 1)
                .shadow(color: session.bellActive ? mint.opacity(0.75) : .clear, radius: 3)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.bellActive)
            Text(session.statusText)
            if !session.message.isEmpty {
                Text("·")
                Text(session.message).lineLimit(1).truncationMode(.tail).help(session.message)
            } else if session.status == .connected {
                Text("·")
                Text(session.isPeerDirect ? cleanLabel(session.server.displayName) : "\(session.userLabel)@\(cleanLabel(session.server.host))")
                    .lineLimit(1).truncationMode(.middle)
                if !session.remoteDirectory.isEmpty {
                    Text("·")
                    Text(session.remoteDirectory).lineLimit(1).truncationMode(.head).help(session.remoteDirectory)
                }
            }
            Spacer(minLength: 8)
            if session.historyOffset > 0 {
                Text("历史 · 距最新 \(session.historyOffset) 行").foregroundStyle(mint).lineLimit(1)
            } else if session.status == .connected { Text("实时输出").foregroundStyle(secondary) }
            Text("UTF-8").padding(.leading, 6)
            if session.hasStarted { Text("\(session.columns) × \(session.rows)").monospacedDigit().padding(.leading, 6) }
        }.font(.system(size: 9.5)).foregroundStyle(secondary)
            .padding(.horizontal, 16).frame(height: 22)
            .overlay(alignment: .top) { lineSeparator.frame(height: 0.5) }
    }
    private var statusColor: Color {
        switch session.status {
        case .idle, .ended: return secondary
        case .connected: return mint
        case .connecting, .preview: return .orange
        case .failed: return .red
        }
    }
}

private struct TerminalEmulator: NSViewRepresentable {
    let view: SSHShellView
    func makeNSView(context: Context) -> TerminalContainer { TerminalContainer(terminal: view) }
    func updateNSView(_ nsView: TerminalContainer, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalContainer, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 700, height: proposal.height ?? 350)
    }
}

private final class TerminalContainer: NSView {
    private let terminal: SSHShellView
    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        wantsLayer = true; layer?.masksToBounds = true
        addSubview(terminal)
    }
    required init?(coder: NSCoder) { nil }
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
