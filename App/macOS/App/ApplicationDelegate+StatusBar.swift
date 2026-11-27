import AppKit
import Foundation
import Observation
import SSHMonCore

extension ApplicationDelegate {
    private func statusTr(_ key: String) -> String {
        AppLanguageStore.shared.tr(key)
    }

    func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        refreshStatusItemIcon()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        rebuildMenu(menu)
    }

    func observeStatusBarUpdates() {
        statusBarObservationActive = true
        trackStatusBarModelChanges()
        reconcileStatusBarStaleTimer()
    }

    private func trackStatusBarModelChanges() {
        guard statusBarObservationActive, !terminationPending, let model else { return }
        withObservationTracking {
            _ = model.servers
            _ = model.statusRevision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.statusBarObservationActive, !self.terminationPending else { return }
                self.scheduleStatusBarRefresh()
                self.trackStatusBarModelChanges()
            }
        }
    }

    private func scheduleStatusBarRefresh() {
        statusBarDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.terminationPending else { return }
                self.refreshStatusItemIcon()
                self.reconcileStatusBarStaleTimer()
            }
        }
        statusBarDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(160), execute: work)
    }

    func reconcileStatusBarStaleTimer() {
        let anyMonitoring = !terminationPending
            && (model.map { appModel in
                appModel.servers.contains { appModel.states[$0.id]?.isMonitoring == true }
            } ?? false)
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
        guard let model else { return }
        model.services.options.refreshLoginStatus()
        rebuildMenu(menu)
        refreshStatusItemIcon()
    }

    func refreshStatusItemIcon() {
        guard let statusItem, let model else { return }
        let now = Date()
        let alertCount = model.servers.filter { server in
            guard let state = model.states[server.id] else { return false }
            return state.hostKeyChanged || !state.alertMessage.isEmpty || (state.isMonitoring && state.isStale(at: now))
        }.count
        let hasAlert = alertCount > 0
        let symbol = hasAlert ? "exclamationmark.triangle.fill" : "waveform.path.ecg.rectangle"
        if let button = statusItem.button {
            let desc = hasAlert
                ? AppLanguageStore.shared.trFormat("SSH Mon（%lld 台异常）", alertCount)
                : "SSH Mon"
            let img = NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: desc
            )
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

    func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let model else { return }
        let onlineCount = model.servers.filter { model.states[$0.id]?.isMonitoring == true }.count
        let headerText = model.isDemo
            ? "SSH Mon · DEMO"
            : (model.servers.isEmpty
                ? statusTr("SSH Mon · 尚未添加主机")
                : AppLanguageStore.shared.trFormat("SSH Mon · %lld/%lld 台在线", onlineCount, model.servers.count))
        let title = NSMenuItem(title: headerText, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)

        let openConsoleItem = NSMenuItem(title: statusTr("打开管理控制台…"), action: #selector(openFleetConsole), keyEquivalent: "o")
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
                    summary = statusTr("异常")
                } else if state?.isMonitoring == true {
                    dot = "🟢"
                    let cpu = MetricFormat.percent(state?.snapshot?.cpu?.overallPercent)
                    let mem = MetricFormat.percent(state?.snapshot?.memory?.usedPercent)
                    summary = "CPU \(cpu) · \(statusTr("内存")) \(mem)"
                } else if state?.connecting == true {
                    dot = "🟡"
                    summary = statusTr("连接中…")
                } else {
                    dot = "⚪"
                    summary = statusTr("未连接")
                }

                let entry = NSMenuItem(title: "\(dot) \(cleanLabel(server.displayName))  —  \(summary)", action: nil, keyEquivalent: "")
                let submenu = NSMenu()

                let openTerm = NSMenuItem(title: statusTr("打开监控与终端"), action: #selector(openHostTerminal(_:)), keyEquivalent: "")
                openTerm.target = self
                openTerm.representedObject = server.id.uuidString
                openTerm.isEnabled = !model.isUpdatingServers
                submenu.addItem(openTerm)

                let openTermNewWindow = NSMenuItem(title: statusTr("在新窗口打开终端"), action: #selector(openHostTerminalInNewWindow(_:)), keyEquivalent: "")
                openTermNewWindow.target = self
                openTermNewWindow.representedObject = server.id.uuidString
                openTermNewWindow.isEnabled = !model.isUpdatingServers
                submenu.addItem(openTermNewWindow)

                let openFiles = NSMenuItem(title: statusTr("打开 SFTP 文件管理"), action: #selector(openHostSFTP(_:)), keyEquivalent: "")
                openFiles.target = self
                openFiles.representedObject = server.id.uuidString
                openFiles.isEnabled = !model.isUpdatingServers
                submenu.addItem(openFiles)

                let show = NSMenuItem(title: statusTr("独立显示悬浮面板"), action: #selector(showHost(_:)), keyEquivalent: "")
                show.target = self
                show.representedObject = server.id.uuidString
                submenu.addItem(show)

                let connect = NSMenuItem(
                    title: state?.isMonitoring == true || state?.connecting == true
                        ? statusTr("断开监控连接")
                        : statusTr("开始实时监控"),
                    action: #selector(toggleHost(_:)),
                    keyEquivalent: ""
                )
                connect.target = self
                connect.representedObject = server.id.uuidString
                connect.isEnabled = !model.isDemo && !model.isUpdatingServers
                submenu.addItem(connect)

                submenu.addItem(.separator())

                let editItem = NSMenuItem(title: statusTr("编辑服务器配置…"), action: #selector(editHost(_:)), keyEquivalent: "")
                editItem.target = self
                editItem.representedObject = server.id.uuidString
                submenu.addItem(editItem)

                entry.submenu = submenu
                menu.addItem(entry)
            }
        }
        menu.addItem(.separator())
        let toggleWorkspace = NSMenuItem(title: statusTr("显示 / 隐藏监控工作台"), action: #selector(toggleWorkspaceShortcut), keyEquivalent: "m")
        toggleWorkspace.keyEquivalentModifierMask = [.command, .option]
        toggleWorkspace.target = self
        menu.addItem(toggleWorkspace)
        addMenuItem(menu, statusTr("显示 / 隐藏独立浮窗"), #selector(togglePanels))
        addMenuItem(menu, statusTr("收纳全部浮窗到监控坞"), #selector(collectPanels))
        addMenuItem(menu, statusTr("恢复全部鼠标交互"), #selector(restoreInteraction))
        addMenuItem(menu, statusTr("重置全部位置"), #selector(resetPanels))
        addMenuItem(menu, statusTr("多服务器监控坞"), #selector(toggleStrip), checked: model.stripVisible)
        menu.addItem(.separator())
        addMenuItem(menu, statusTr("添加服务器…"), #selector(addServer))
        if !model.isDemo {
            addMenuItem(menu, statusTr("登录时自动启动"), #selector(toggleLaunchAtLogin), checked: model.services.options.launchAtLogin)
            addMenuItem(menu, statusTr("导出脱敏配置…"), #selector(exportConfiguration))
            addMenuItem(menu, statusTr("导入配置文件…"), #selector(importConfiguration))
        }
        addMenuItem(menu, statusTr("偏好设置…"), #selector(openGlobalSettings), key: ",")
        addMenuItem(menu, statusTr("退出"), #selector(quit), key: "q")
    }

    private func addMenuItem(_ menu: NSMenu, _ title: String, _ action: Selector, key: String = "", checked: Bool = false) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.state = checked ? .on : .off
        menu.addItem(item)
    }

    @objc func showHost(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model?.showPanel(for: id)
        }
    }

    @objc func openHostTerminal(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model?.openTerminal(for: id, toggle: false)
        }
    }

    @objc func openHostTerminalInNewWindow(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            _ = model?.openWorkspaceTerminal(for: id, inNewWindow: true)
        }
    }

    @objc func openHostSFTP(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model?.openSFTP(for: id, toggle: false)
        }
    }

    @objc func toggleLaunchAtLogin() {
        guard let options = model?.services.options else { return }
        options.setLaunchAtLogin(!options.launchAtLogin)
    }

    @objc func editHost(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String, let id = UUID(uuidString: text) {
            model?.selectServer(id)
            openSettings()
        }
    }

    @objc func toggleHost(_ sender: NSMenuItem) {
        guard let model,
              let text = sender.representedObject as? String,
              let id = UUID(uuidString: text),
              let state = model.states[id] else { return }
        state.isMonitoring || state.connecting ? model.stop(id) : model.start(id)
    }

    @objc func togglePanels() { model?.toggleAllPanels() }
    @objc func toggleWorkspaceShortcut() { model?.toggleWorkspaceVisibility() }
    @objc func exportConfiguration() { model?.exportConfigurationInteractive() }
    @objc func importConfiguration() { model?.importConfigurationInteractive() }
    @objc func collectPanels() { model?.collectPanels() }
    @objc func restoreInteraction() { model?.restoreInteraction() }
    @objc func resetPanels() { model?.resetAllPositions() }
    @objc func toggleStrip() { model?.toggleStrip() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func addServer() { model?.selectServer(nil); openSettings() }

    @objc func openFleetConsole() {
        guard let model else { return }
        model.selectServer(model.selectedID ?? model.servers.first?.id)
        openSettings()
    }

    @objc func openGlobalSettings() {
        guard let model else { return }
        model.showGlobalSettings()
        openSettings()
    }
}
