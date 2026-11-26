import AppKit
import Combine
import Network
import SwiftUI
import SSHMonCore
import SSHMonShared

@main
enum ApplicationMain {
    static var demoMode: Bool { CommandLine.arguments.contains("--demo") || Bundle.main.bundleIdentifier == "com.sshmon.mac.demo" }
    @MainActor static func main() {
        if CommandLine.arguments.contains("--render-view"), let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
            let state = HostState(server: ServerDefinition(name: "production-01", host: "demo.invalid"), isDemo: demoMode)
            let renderer = ImageRenderer(content: PanelView(model: state).frame(width: 320, height: 660)); renderer.scale = 2
            if let image = renderer.nsImage, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            }
            return
        }
        if CommandLine.arguments.contains("--render-settings"), let index = CommandLine.arguments.firstIndex(of: "--output"), index + 1 < CommandLine.arguments.count {
            renderSettingsGallery(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
            return
        }
        let app = NSApplication.shared, delegate = ApplicationDelegate()
        app.delegate = delegate; app.setActivationPolicy(.accessory); app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSMenuItemValidation {
    private var model: AppModel!
    private var pendingHostURLs: [URL] = []
    private(set) var settingsWindow: NSWindow?
    var testingKeyWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var terminationPending = false
    private var terminationReplied = false
    private var sleeping = false
    private var pathAvailable: Bool?
    private var activeInterfaceNames: [String]?
    private let pathMonitor = NWPathMonitor()
    private var statusBarCancellables: Set<AnyCancellable> = []
    private(set) var statusBarStaleTimer: Timer?

    func configureForTesting(model: AppModel, observeStatusBar: Bool = false) {
        self.model = model
        installMainMenu()
        if observeStatusBar {
            observeStatusBarUpdates()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        var sharedDirectory: URL?
        if let index = CommandLine.arguments.firstIndex(of: "--shared-snapshot-directory"), index + 1 < CommandLine.arguments.count {
            sharedDirectory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
        }
        model = AppModel(isDemo: ApplicationMain.demoMode, sharedDirectory: sharedDirectory)
        AppAppearanceStore.shared.apply()
        model.appearanceDidChange = { [weak self] appearance in
            self?.settingsWindow?.appearance = appearance.nativeAppearance
        }
        if !model.isDemo {
            DispatchQueue.global(qos: .utility).async { SSHOrphanSweeper.sweep() }
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        model.openSettings = { [weak self] in self?.openSettings() }
        model.standardWindowsDidChange = { [weak self] activate in
            self?.reconcileActivationPolicy(activateIfRegular: activate)
        }
        createStatusItem()
        observeStatusBarUpdates()
        model.showInitialPanels()
        if model.isDemo && CommandLine.arguments.contains("--terminal-preview") { model.showTerminalPreview() }
        for url in pendingHostURLs { openHostURL(url) }; pendingHostURLs = []
        if CommandLine.arguments.contains("--settings") { openSettings() }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name).sorted()
            Task { @MainActor [weak self] in self?.networkChanged(available, interfaces: interfaces) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "sshmon.network-path"))
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"), index + 1 < CommandLine.arguments.count {
            let output = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                try? self?.model.writeSelectedSnapshot(to: output)
                NSApp.terminate(nil)
            }
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if model == nil { pendingHostURLs = Array((pendingHostURLs + urls).suffix(16)); return }
        for url in urls.prefix(16) { openHostURL(url) }
    }
    private func openHostURL(_ url: URL) {
        if let share = MeshShareLinkParser.parse(url) {
            model.handleMeshShareLink(share)
            openSettings()
            return
        }
        guard let id = WidgetSnapshotContract.hostID(from: url), model.states[id] != nil else { return }
        // Showing a configured panel never starts or changes a connection.
        model.showPanel(for: id)
    }
    @objc private func willSleep() { sleeping = true; model.suspendAll() }
    @objc private func didWake() { sleeping = false; if pathAvailable != false { model.resumeAll() } }
    private func networkChanged(_ available: Bool, interfaces: [String] = []) {
        let previous = pathAvailable
        let previousInterfaces = activeInterfaceNames
        pathAvailable = available
        activeInterfaceNames = interfaces
        if previous != available {
            if !available {
                // Suspend metrics polling immediately, but let interactive terminals ride out
                // transient network drops (resumable PEER_PTY / SSH ServerAlive / auto-reconnect).
                model.suspendAll()
            } else if !sleeping, previous == false {
                model.resumeAll()
                model.triggerTerminalAutoReconnectAfterNetworkRecovery()
            }
        } else if available, !sleeping, let previousInterfaces, previousInterfaces != interfaces {
            model.handleNetworkRouteChanged()
            model.triggerTerminalAutoReconnectAfterNetworkRecovery()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let workspace = model?.workspaceWindows.last(where: { $0.window.isMiniaturized })
            ?? model?.workspaceWindows.last(where: { $0.window.isVisible }) {
            workspace.bringToFront()
            return true
        }
        if let settingsWindow, settingsWindow.isMiniaturized || settingsWindow.isVisible {
            if settingsWindow.isMiniaturized { settingsWindow.deminiaturize(nil) }
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        return false
    }
    func reconcileActivationPolicy(excluding closingWindow: NSWindow? = nil, activateIfRegular: Bool = false) {
        let hasWorkspace = model?.workspaceWindows.contains {
            $0.window !== closingWindow && ($0.window.isVisible || $0.window.isMiniaturized)
        } ?? false
        let hasSettings = settingsWindow != nil
            && settingsWindow !== closingWindow
            && (settingsWindow?.isVisible == true || settingsWindow?.isMiniaturized == true)
        let hasStandardWindow = hasWorkspace || hasSettings
        let desiredPolicy: NSApplication.ActivationPolicy = hasStandardWindow ? .regular : .accessory
        if NSApp.activationPolicy() != desiredPolicy {
            NSApp.setActivationPolicy(desiredPolicy)
        }
        if hasStandardWindow && activateIfRegular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing === settingsWindow {
            model?.meshController.setSettingsVisible(false)
        }
        reconcileActivationPolicy(excluding: closing, activateIfRegular: false)
        DispatchQueue.main.async { [weak self] in
            self?.reconcileActivationPolicy(activateIfRegular: false)
        }
    }
    func windowDidMiniaturize(_ notification: Notification) {
        reconcileActivationPolicy(activateIfRegular: false)
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        reconcileActivationPolicy(activateIfRegular: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model != nil else { return .terminateNow }
        if terminationPending { return .terminateLater }
        terminationPending = true
        statusBarStaleTimer?.invalidate(); statusBarStaleTimer = nil
        statusBarCancellables.removeAll()
        pathMonitor.cancel()
        Task { [weak self] in guard let self else { return }; await model.shutdown(); finishTermination() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.finishTermination() }
        return .terminateLater
    }
    private func finishTermination() { guard terminationPending, !terminationReplied else { return }; terminationReplied = true; NSApp.reply(toApplicationShouldTerminate: true) }
    func applicationWillTerminate(_ notification: Notification) { model?.presenter.cancelAll() }
    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refreshStatusItemIcon()
        let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu; rebuildMenu(menu)
    }

    private func observeStatusBarUpdates() {
        model.objectWillChange
            .debounce(for: .milliseconds(160), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshStatusItemIcon()
                    self?.reconcileStatusBarStaleTimer()
                }
            }
            .store(in: &statusBarCancellables)

        reconcileStatusBarStaleTimer()
    }

    private func reconcileStatusBarStaleTimer() {
        let anyMonitoring = !terminationPending
            && (model?.servers.contains { model.states[$0.id]?.isMonitoring == true } == true)
        if anyMonitoring {
            guard statusBarStaleTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.reconcileStatusBarStaleTimer()
                    guard self.statusBarStaleTimer != nil else { return }
                    self.refreshStatusItemIcon()
                }
            }
            timer.tolerance = 1.5
            statusBarStaleTimer = timer
        } else if let timer = statusBarStaleTimer {
            timer.invalidate()
            statusBarStaleTimer = nil
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        model.services.options.refreshLoginStatus()
        rebuildMenu(menu)
        refreshStatusItemIcon()
    }

    private func refreshStatusItemIcon() {
        guard statusItem != nil, let model else { return }
        let now = Date()
        let alertCount = model.servers.filter { server in
            guard let state = model.states[server.id] else { return false }
            return state.hostKeyChanged || !state.alertMessage.isEmpty || (state.isMonitoring && state.isStale(at: now))
        }.count
        let hasAlert = alertCount > 0
        let symbol = hasAlert ? "exclamationmark.triangle.fill" : "waveform.path.ecg.rectangle"
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: hasAlert ? "SSH Mon（\(alertCount) 台异常）" : "SSH Mon")
            img?.isTemplate = !hasAlert
            if hasAlert {
                let config = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
                button.image = img?.withSymbolConfiguration(config) ?? img
                button.title = alertCount > 1 ? " \(alertCount)" : ""
                button.imagePosition = alertCount > 1 ? .imageLeading : .imageOnly
            } else {
                button.image = img
                button.title = ""
                button.imagePosition = .imageOnly
            }
        }
    }
    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let onlineCount = model.servers.filter { model.states[$0.id]?.isMonitoring == true }.count
        let headerText = model.isDemo
            ? "SSH Mon · DEMO"
            : (model.servers.isEmpty ? "SSH Mon · 尚未添加主机" : "SSH Mon · \(onlineCount)/\(model.servers.count) 台在线")
        let title = NSMenuItem(title: headerText, action: nil, keyEquivalent: ""); title.isEnabled = false; menu.addItem(title)

        let openConsoleItem = NSMenuItem(title: "打开管理控制台…", action: #selector(openFleetConsole), keyEquivalent: "o")
        openConsoleItem.keyEquivalentModifierMask = [.command, .shift]
        openConsoleItem.target = self
        menu.addItem(openConsoleItem)

        if !model.servers.isEmpty {
            menu.addItem(.separator())
            for server in model.servers {
                let state = model.states[server.id]
                let dot: String
                let summary: String
                if state?.hostKeyChanged == true || !(state?.alertMessage.isEmpty ?? true) {
                    dot = "🟠"
                    summary = "异常"
                } else if state?.isMonitoring == true {
                    dot = "🟢"
                    let cpu = MetricFormat.percent(state?.snapshot?.cpu?.overallPercent)
                    let mem = MetricFormat.percent(state?.snapshot?.memory?.usedPercent)
                    summary = "CPU \(cpu) · 内存 \(mem)"
                } else if state?.connecting == true {
                    dot = "🟡"
                    summary = "连接中…"
                } else {
                    dot = "⚪"
                    summary = "未连接"
                }

                let entry = NSMenuItem(title: "\(dot) \(cleanLabel(server.displayName))  —  \(summary)", action: nil, keyEquivalent: "")
                let submenu = NSMenu()

                let openTerm = NSMenuItem(title: "打开监控与终端", action: #selector(openHostTerminal(_:)), keyEquivalent: "")
                openTerm.target = self; openTerm.representedObject = server.id.uuidString; openTerm.isEnabled = !model.isUpdatingServers
                submenu.addItem(openTerm)

                let openTermNewWindow = NSMenuItem(title: "在新窗口打开终端", action: #selector(openHostTerminalInNewWindow(_:)), keyEquivalent: "")
                openTermNewWindow.target = self; openTermNewWindow.representedObject = server.id.uuidString; openTermNewWindow.isEnabled = !model.isUpdatingServers
                submenu.addItem(openTermNewWindow)

                let openFiles = NSMenuItem(title: "打开 SFTP 文件管理", action: #selector(openHostSFTP(_:)), keyEquivalent: "")
                openFiles.target = self; openFiles.representedObject = server.id.uuidString; openFiles.isEnabled = !model.isUpdatingServers
                submenu.addItem(openFiles)

                let show = NSMenuItem(title: "独立显示悬浮面板", action: #selector(showHost(_:)), keyEquivalent: "")
                show.target = self; show.representedObject = server.id.uuidString
                submenu.addItem(show)

                let connect = NSMenuItem(title: state?.isMonitoring == true || state?.connecting == true ? "断开监控连接" : "开始实时监控", action: #selector(toggleHost(_:)), keyEquivalent: "")
                connect.target = self; connect.representedObject = server.id.uuidString; connect.isEnabled = !model.isDemo && !model.isUpdatingServers
                submenu.addItem(connect)

                submenu.addItem(.separator())

                let editItem = NSMenuItem(title: "编辑服务器配置…", action: #selector(editHost(_:)), keyEquivalent: "")
                editItem.target = self; editItem.representedObject = server.id.uuidString
                submenu.addItem(editItem)

                entry.submenu = submenu
                menu.addItem(entry)
            }
        }
        menu.addItem(.separator())
        let toggleWorkspace = NSMenuItem(title: "显示 / 隐藏监控工作台", action: #selector(toggleWorkspaceShortcut), keyEquivalent: "m")
        toggleWorkspace.keyEquivalentModifierMask = [.command, .option]
        toggleWorkspace.target = self
        menu.addItem(toggleWorkspace)
        add(menu, "显示 / 隐藏独立浮窗", #selector(togglePanels))
        add(menu, "收纳全部浮窗到监控坞", #selector(collectPanels))
        add(menu, "恢复全部鼠标交互", #selector(restoreInteraction))
        add(menu, "重置全部位置", #selector(resetPanels))
        add(menu, "多服务器监控坞", #selector(toggleStrip), checked: model.stripVisible)
        menu.addItem(.separator())
        add(menu, "添加服务器…", #selector(addServer))
        if !model.isDemo {
            add(menu, "登录时自动启动", #selector(toggleLaunchAtLogin), checked: model.services.options.launchAtLogin)
            add(menu, "导出脱敏配置…", #selector(exportConfiguration))
            add(menu, "导入配置文件…", #selector(importConfiguration))
        }
        add(menu, "偏好设置…", #selector(openGlobalSettings), key: ",")
        add(menu, "退出", #selector(quit), key: "q")
    }
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "", checked: Bool = false) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; item.state = checked ? .on : .off; menu.addItem(item)
    }
    @objc private func showHost(_ sender: NSMenuItem) { if let text = sender.representedObject as? String, let id = UUID(uuidString: text) { model.showPanel(for: id) } }
    @objc private func openHostTerminal(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model.openTerminal(for: id, toggle: false)
        }
    }
    @objc private func openHostTerminalInNewWindow(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            _ = model.openWorkspaceTerminal(for: id, inNewWindow: true)
        }
    }
    @objc private func openHostSFTP(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model.openSFTP(for: id, toggle: false)
        }
    }
    @objc private func toggleLaunchAtLogin() {
        let options = model.services.options
        options.setLaunchAtLogin(!options.launchAtLogin)
    }
    @objc private func editHost(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model.selectServer(id)
            openSettings()
        }
    }
    @objc private func toggleHost(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, let id = UUID(uuidString: text), let state = model.states[id] else { return }
        state.isMonitoring || state.connecting ? model.stop(id) : model.start(id)
    }
    @objc private func togglePanels() { model.toggleAllPanels() }
    @objc private func toggleWorkspaceShortcut() { model.toggleWorkspaceVisibility() }
    @objc private func exportConfiguration() { model.exportConfigurationInteractive() }
    @objc private func importConfiguration() { model.importConfigurationInteractive() }
    @objc private func collectPanels() { model.collectPanels() }
    @objc private func restoreInteraction() { model.restoreInteraction() }
    @objc private func resetPanels() { model.resetAllPositions() }
    @objc private func toggleStrip() { model.toggleStrip() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func addServer() { model.selectServer(nil); openSettings() }
    @objc private func openFleetConsole() {
        model.selectServer(model.selectedID ?? model.servers.first?.id)
        openSettings()
    }
    @objc private func openGlobalSettings() { model.showGlobalSettings(); openSettings() }
    private var effectiveKeyWindow: NSWindow? {
        testingKeyWindow ?? NSApp.keyWindow
    }

    private func keyWorkspaceController() -> WorkspaceWindowController? {
        guard let model else { return nil }
        return model.workspaceWindow(for: effectiveKeyWindow)
    }

    private func fallbackMenuHostID() -> UUID? {
        guard let model else { return nil }
        if let ws = model.primaryWorkspaceWindow {
            return ws.terminalSession?.server.id ?? ws.currentHostID
        }
        return model.selectedID ?? model.orderedDockServers.first?.id ?? model.servers.first?.id
    }

    @objc func newTerminalTab(_ sender: Any?) {
        guard model != nil, !model.isUpdatingServers else { return }
        if let workspace = keyWorkspaceController() {
            workspace.addSameServerTab()
            return
        }
        if let hostID = fallbackMenuHostID() {
            _ = model.openWorkspaceTerminal(for: hostID, inNewWindow: false)
        }
    }

    @objc func newTerminalTabInCurrentDirectory(_ sender: Any?) {
        guard let workspace = keyWorkspaceController() else { return }
        if let activeTab = workspace.terminalSession {
            workspace.openTabInCurrentDirectory(from: activeTab.id)
        } else {
            workspace.addSameServerTab()
        }
    }

    @objc func smartCloseTabOrWindow(_ sender: Any?) {
        if let workspace = keyWorkspaceController() {
            let responder = workspace.window.firstResponder
            let isShellResponder = (responder is SSHShellView)
                || (workspace.terminalSession?.terminal.ownsInputResponder == true)
            if isShellResponder,
               let shell = (responder as? SSHShellView) ?? workspace.terminalSession?.terminal,
               let closeAction = shell.closeTabRequested {
                closeAction()
                return
            }
            if workspace.openTabs.count > 1, let activeTab = workspace.terminalSession {
                workspace.closeTab(activeTab.id)
                return
            }
            if !isShellResponder && workspace.sftpSession != nil && !workspace.openTabs.isEmpty {
                workspace.collapseSFTP()
                return
            }
            workspace.window.performClose(sender)
            return
        }
        guard let keyWindow = effectiveKeyWindow else { return }
        if let panelEntry = model?.panels.first(where: { $0.value.panel === keyWindow }) {
            model.hidePanel(for: panelEntry.key)
            return
        }
        keyWindow.performClose(sender)
    }

    @objc func toggleWorkspaceSFTPColumn(_ sender: Any?) {
        keyWorkspaceController()?.toggleSFTP()
    }

    @objc func toggleWorkspaceMonitorColumn(_ sender: Any?) {
        keyWorkspaceController()?.toggleMonitorCollapsed()
    }

    @objc func selectPreviousWorkspaceTab(_ sender: Any?) {
        keyWorkspaceController()?.stepTab(by: -1)
    }

    @objc func selectNextWorkspaceTab(_ sender: Any?) {
        keyWorkspaceController()?.stepTab(by: 1)
    }

    @objc func selectWorkspaceTabByNumber(_ sender: NSMenuItem) {
        keyWorkspaceController()?.selectTabAtShortcutIndex(sender.tag)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(quit):
            return true
        case #selector(openHostTerminal(_:)),
             #selector(openHostTerminalInNewWindow(_:)),
             #selector(openHostSFTP(_:)):
            return model != nil && !model.isUpdatingServers
        case #selector(toggleHost(_:)):
            return model != nil && !model.isDemo && !model.isUpdatingServers
        case #selector(newTerminalTab(_:)):
            return model != nil && !model.isUpdatingServers && (keyWorkspaceController() != nil || fallbackMenuHostID() != nil)
        case #selector(newTerminalTabInCurrentDirectory(_:)):
            return keyWorkspaceController()?.terminalSession != nil
        case #selector(smartCloseTabOrWindow(_:)):
            if let workspace = keyWorkspaceController() {
                let isShellResponder = (workspace.window.firstResponder is SSHShellView)
                    || (workspace.terminalSession?.terminal.ownsInputResponder == true)
                if workspace.openTabs.count > 1 {
                    menuItem.title = "关闭标签页"
                } else if !isShellResponder && workspace.sftpSession != nil && !workspace.openTabs.isEmpty {
                    menuItem.title = "关闭 SFTP 分栏"
                } else {
                    menuItem.title = "关闭窗口"
                }
                return true
            }
            if let keyWindow = effectiveKeyWindow {
                menuItem.title = "关闭窗口"
                return keyWindow.styleMask.contains(.closable)
                    || (model?.panels.values.contains { $0.panel === keyWindow } ?? false)
            }
            menuItem.title = "关闭标签页 / 窗口"
            return false
        case #selector(toggleWorkspaceSFTPColumn(_:)):
            return keyWorkspaceController() != nil
        case #selector(toggleWorkspaceMonitorColumn(_:)):
            guard let workspace = keyWorkspaceController() else { return false }
            return workspace.terminalSession != nil || workspace.sftpSession != nil
        case #selector(selectPreviousWorkspaceTab(_:)),
             #selector(selectNextWorkspaceTab(_:)):
            return (keyWorkspaceController()?.openTabs.count ?? 0) > 1
        case #selector(selectWorkspaceTabByNumber(_:)):
            return !(keyWorkspaceController()?.openTabs.isEmpty ?? true)
        default:
            return model != nil
        }
    }

    @objc func navigateSidebar(_ sender: NSMenuItem) {
        guard model != nil else { return }
        switch sender.tag {
        case 1: model.selectServer(model.selectedID ?? model.servers.first?.id)
        case 2: model.settingsRoute = .mesh
        case 3: model.settingsRoute = .channels
        case 4: model.showGlobalSettings(page: .panels)
        case 5: model.showGlobalSettings(page: .monitoring)
        case 6: model.showGlobalSettings(page: .watch)
        default: break
        }
        if model.settingsRoute != .mesh {
            model.meshController.setSettingsVisible(false)
        }
        openSettings()
    }
    func installMainMenu() {
        let main = NSMenu()
        let application = NSMenuItem(title: "SSH Mon", action: nil, keyEquivalent: "")
        let applicationMenu = NSMenu(title: "SSH Mon")
        let consoleItem = NSMenuItem(title: "打开管理控制台…", action: #selector(openFleetConsole), keyEquivalent: "o")
        consoleItem.keyEquivalentModifierMask = [.command, .shift]
        consoleItem.target = self
        applicationMenu.addItem(consoleItem)
        let preferences = NSMenuItem(title: "偏好设置…", action: #selector(openGlobalSettings), keyEquivalent: ",")
        preferences.target = self; applicationMenu.addItem(preferences)
        applicationMenu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 SSH Mon", action: #selector(quit), keyEquivalent: "q")
        quit.target = self; applicationMenu.addItem(quit)
        application.submenu = applicationMenu; main.addItem(application)

        let shellItem = NSMenuItem(title: "终端", action: nil, keyEquivalent: "")
        let shellMenu = NSMenu(title: "终端")
        let newTab = NSMenuItem(title: "新建标签页", action: #selector(newTerminalTab(_:)), keyEquivalent: "t")
        newTab.target = self
        shellMenu.addItem(newTab)
        let newTabCwd = NSMenuItem(title: "在当前路径新建标签页", action: #selector(newTerminalTabInCurrentDirectory(_:)), keyEquivalent: "t")
        newTabCwd.keyEquivalentModifierMask = [.command, .shift]
        newTabCwd.target = self
        shellMenu.addItem(newTabCwd)
        let splitRight = NSMenuItem(title: "向右分屏", action: #selector(SSHShellView.sshmonSplitRight(_:)), keyEquivalent: "d")
        splitRight.target = nil
        shellMenu.addItem(splitRight)
        let splitDown = NSMenuItem(title: "向下分屏", action: #selector(SSHShellView.sshmonSplitDown(_:)), keyEquivalent: "d")
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        splitDown.target = nil
        shellMenu.addItem(splitDown)
        shellMenu.addItem(.separator())
        let clearScrollback = NSMenuItem(title: "清屏", action: #selector(SSHShellView.sshmonClearScrollback(_:)), keyEquivalent: "k")
        clearScrollback.target = nil
        shellMenu.addItem(clearScrollback)
        let reconnectTerminal = NSMenuItem(title: "重新连接终端", action: #selector(SSHShellView.sshmonReconnectSession(_:)), keyEquivalent: "r")
        reconnectTerminal.keyEquivalentModifierMask = [.command, .shift]
        reconnectTerminal.target = nil
        shellMenu.addItem(reconnectTerminal)
        shellMenu.addItem(.separator())
        let smartClose = NSMenuItem(title: "关闭标签页 / 窗口", action: #selector(smartCloseTabOrWindow(_:)), keyEquivalent: "w")
        smartClose.target = self
        shellMenu.addItem(smartClose)
        shellItem.submenu = shellMenu
        main.addItem(shellItem)

        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editing = NSMenu(title: "编辑")
        for (title, action, key) in [("撤销", Selector(("undo:")), "z"),
                                     ("剪切", #selector(NSText.cut(_:)), "x"),
                                     ("拷贝", #selector(NSText.copy(_:)), "c"),
                                     ("粘贴", #selector(NSText.paste(_:)), "v"),
                                     ("全选", #selector(NSText.selectAll(_:)), "a")] {
            editing.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))
        }
        editing.addItem(.separator())
        let find = NSMenuItem(title: "查找…", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        editing.addItem(find)
        let findNext = NSMenuItem(title: "查找下一个", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findNext.tag = Int(NSTextFinder.Action.nextMatch.rawValue)
        editing.addItem(findNext)
        let findPrevious = NSMenuItem(title: "查找上一个", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        findPrevious.tag = Int(NSTextFinder.Action.previousMatch.rawValue)
        editing.addItem(findPrevious)
        edit.submenu = editing; main.addItem(edit)

        let viewItem = NSMenuItem(title: "视图", action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: "视图")
        let toggleSFTPItem = NSMenuItem(title: "显示 / 隐藏 SFTP 文件栏", action: #selector(toggleWorkspaceSFTPColumn(_:)), keyEquivalent: "e")
        toggleSFTPItem.keyEquivalentModifierMask = [.command, .shift]
        toggleSFTPItem.target = self
        viewMenu.addItem(toggleSFTPItem)
        let toggleMonitorItem = NSMenuItem(title: "显示 / 隐藏左侧监控栏", action: #selector(toggleWorkspaceMonitorColumn(_:)), keyEquivalent: "s")
        toggleMonitorItem.keyEquivalentModifierMask = [.command, .control]
        toggleMonitorItem.target = self
        viewMenu.addItem(toggleMonitorItem)
        viewMenu.addItem(.separator())
        let zoomIn = NSMenuItem(title: "放大终端字体", action: #selector(SSHShellView.sshmonZoomIn(_:)), keyEquivalent: "=")
        zoomIn.target = nil
        viewMenu.addItem(zoomIn)
        let zoomOut = NSMenuItem(title: "缩小终端字体", action: #selector(SSHShellView.sshmonZoomOut(_:)), keyEquivalent: "-")
        zoomOut.target = nil
        viewMenu.addItem(zoomOut)
        let zoomReset = NSMenuItem(title: "实际字体大小", action: #selector(SSHShellView.sshmonZoomReset(_:)), keyEquivalent: "0")
        zoomReset.target = nil
        viewMenu.addItem(zoomReset)
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        let closeWindowDirectly = NSMenuItem(title: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeWindowDirectly.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(closeWindowDirectly)
        windowMenu.addItem(NSMenuItem(title: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(.separator())
        let prevTab = NSMenuItem(title: "上一个标签页", action: #selector(selectPreviousWorkspaceTab(_:)), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        prevTab.target = self
        windowMenu.addItem(prevTab)
        let nextTab = NSMenuItem(title: "下一个标签页", action: #selector(selectNextWorkspaceTab(_:)), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        nextTab.target = self
        windowMenu.addItem(nextTab)
        for idx in 1...9 {
            let tabTitle = idx == 9 ? "切换至最后一个标签页" : "切换标签页 \(idx)"
            let selectTabItem = NSMenuItem(title: tabTitle, action: #selector(selectWorkspaceTabByNumber(_:)), keyEquivalent: "\(idx)")
            selectTabItem.keyEquivalentModifierMask = [.command]
            selectTabItem.tag = idx
            selectTabItem.target = self
            windowMenu.addItem(selectTabItem)
        }
        windowMenu.addItem(.separator())
        for (idx, label) in [(1, "服务器"), (2, "组网与协作"), (3, "跳板通道"), (4, "悬浮外观"), (5, "告警与历史"), (6, "通用与跨端")] {
            let nav = NSMenuItem(title: label, action: #selector(navigateSidebar(_:)), keyEquivalent: "\(idx)")
            nav.keyEquivalentModifierMask = [.command, .control]
            nav.tag = idx
            nav.target = self
            windowMenu.addItem(nav)
        }
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = main
    }
    @objc func openSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model).ignoresSafeArea(.container, edges: .top))
            hosting.safeAreaRegions = []
            let window = NSWindow(contentViewController: hosting)
            window.title = "SSH Mon"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false
            window.appearance = model.appAppearance.nativeAppearance
            let availableHeight = NSScreen.main?.visibleFrame.height ?? 860
            window.setContentSize(NSSize(width: 860, height: min(680, max(580, availableHeight - 80))))
            window.contentMinSize = NSSize(width: 780, height: 560)
            window.isReleasedWhenClosed = false; window.delegate = self; window.center(); settingsWindow = window
        }
        if model.settingsRoute == .mesh {
            model.meshController.setSettingsVisible(true)
        }
        settingsWindow?.appearance = model.appAppearance.nativeAppearance
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        reconcileActivationPolicy(activateIfRegular: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        reconcileActivationPolicy(activateIfRegular: true)
    }
}

@MainActor
private func renderSettingsGallery(to directory: URL) {
    _ = NSApplication.shared
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let model = AppModel(isDemo: true)
    let rect = NSRect(x: 0, y: 0, width: 860, height: 660)
    let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    window.isReleasedWhenClosed = false

    let pages: [(String, ColorScheme, () -> Void)] = [
        ("01-fleet-dark", .dark, { model.selectServer(model.servers.first?.id) }),
        ("02-fleet-light", .light, { model.selectServer(model.servers.first?.id) }),
        ("03-add-server-dark", .dark, { model.selectServer(nil) }),
        ("04-host-panel-dark", .dark, { if let id = model.servers.first?.id { model.showPanelSettings(for: id) } }),
        ("05-mesh-dark", .dark, { model.settingsRoute = .mesh }),
        ("06-mesh-light", .light, { model.settingsRoute = .mesh }),
        ("07-channels-dark", .dark, { model.settingsRoute = .channels }),
        ("08-workspace-panels-dark", .dark, { model.showGlobalSettings(page: .panels) }),
        ("08b-workspace-panels-light", .light, { model.showGlobalSettings(page: .panels) }),
        ("09-workspace-dock-dark", .dark, { model.showGlobalSettings(page: .strip) }),
        ("10-alerts-history-dark", .dark, { model.showGlobalSettings(page: .monitoring) }),
        ("11-system-watch-dark", .dark, { model.showGlobalSettings(page: .watch) })
    ]
    for (name, scheme, configure) in pages {
        model.updateAppAppearance(scheme == .dark ? .dark : .light)
        configure()
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.appearance = appearance
        let hosting = NSHostingView(rootView: SettingsView(model: model).ignoresSafeArea(.container, edges: .top).environment(\.colorScheme, scheme))
        hosting.safeAreaRegions = []
        hosting.appearance = appearance
        hosting.frame = rect
        window.contentView = hosting
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hosting.layoutSubtreeIfNeeded()
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: directory.appendingPathComponent("\(name).png"))
            }
        }
    }
}
