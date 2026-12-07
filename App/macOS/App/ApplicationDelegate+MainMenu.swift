import AppKit
import Foundation

extension ApplicationDelegate {
    private func tr(_ key: String) -> String {
        AppLanguageStore.shared.tr(key)
    }

    var effectiveKeyWindow: NSWindow? {
        testingKeyWindow ?? NSApp.keyWindow
    }

    func keyWorkspaceController() -> WorkspaceWindowController? {
        guard let model else { return nil }
        return model.workspaceWindow(for: effectiveKeyWindow)
    }

    func fallbackMenuHostID() -> UUID? {
        guard let model else { return nil }
        if let ws = model.primaryWorkspaceWindow {
            return ws.terminalSession?.server.id ?? ws.currentHostID
        }
        return model.selectedID ?? model.orderedDockServers.first?.id ?? model.servers.first?.id
    }

    @objc func newTerminalTab(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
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
        keyWindow.performClose(sender)
    }

    @objc func toggleWorkspaceSFTPColumn(_ sender: Any?) {
        keyWorkspaceController()?.toggleSFTP()
    }

    @objc func toggleWorkspaceMonitorColumn(_ sender: Any?) {
        keyWorkspaceController()?.toggleMonitorCollapsed()
    }

    @objc func toggleWorkbenchSidebar(_ sender: Any?) {
        model?.workbenchState.sidebarVisible.toggle()
    }

    @objc func toggleWorkbenchCompanionDrawer(_ sender: Any?) {
        model?.workbenchState.companionVisible.toggle()
    }

    @objc func toggleWorkbenchAutopilot(_ sender: Any?) {
        guard let model else { return }
        _ = model.openPrimaryWorkbenchWindow(focus: true)
        model.workbenchState.autopilotVisible.toggle()
    }

    @objc func openWorkbenchWorktrees(_ sender: Any?) {
        guard let model else { return }
        _ = model.openPrimaryWorkbenchWindow(focus: true)
        model.workbenchState.worktreeSheetPresented = true
    }

    @objc func openWorkbenchOrchestration(_ sender: Any?) {
        model?.openWorkbenchOrchestration(.dagCanvas)
    }

    @objc func openWorkbenchTranscriptTimeline(_ sender: Any?) {
        model?.openWorkbenchTranscriptTimeline()
    }

    @objc func openWorkbenchSandboxPlanner(_ sender: Any?) {
        model?.openWorkbenchSandboxPlanner()
    }

    @objc func openWorkbenchTeamGovernance(_ sender: Any?) {
        model?.openWorkbenchTeamGovernance(.members)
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

    @objc func openCommandPalette(_ sender: Any?) {
        guard let model else { return }
        let workspace = keyWorkspaceController()
        model.presentCommandPalette(
            preferredSession: workspace?.terminalSession?.splitContainer.displaySession ?? workspace?.terminalSession,
            activeWorkspace: workspace
        )
    }

    @objc func quitAndStopBackgroundDaemon(_ sender: Any?) {
        model?.stopBackgroundDaemonOnNextShutdown = true
        NSApp.terminate(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(quit), #selector(quitAndStopBackgroundDaemon(_:)):
            return true
        case #selector(openHostTerminal(_:)),
             #selector(openHostTerminalInNewWindow(_:)),
             #selector(openHostSFTP(_:)):
            return model.map { !$0.isUpdatingServers } ?? false
        case #selector(toggleHost(_:)):
            return model.map { !$0.isDemo && !$0.isUpdatingServers } ?? false
        case #selector(newTerminalTab(_:)):
            return (model.map { !$0.isUpdatingServers } ?? false) && (keyWorkspaceController() != nil || fallbackMenuHostID() != nil)
        case #selector(newTerminalTabInCurrentDirectory(_:)):
            return keyWorkspaceController()?.terminalSession != nil
        case #selector(smartCloseTabOrWindow(_:)):
            if let workspace = keyWorkspaceController() {
                let isShellResponder = (workspace.window.firstResponder is SSHShellView)
                    || (workspace.terminalSession?.terminal.ownsInputResponder == true)
                if workspace.openTabs.count > 1 {
                    menuItem.title = tr("关闭标签页")
                } else if !isShellResponder && workspace.sftpSession != nil && !workspace.openTabs.isEmpty {
                    menuItem.title = tr("关闭 SFTP 分栏")
                } else {
                    menuItem.title = tr("关闭窗口")
                }
                return true
            }
            if let keyWindow = effectiveKeyWindow {
                menuItem.title = tr("关闭窗口")
                return keyWindow.styleMask.contains(.closable)
            }
            menuItem.title = tr("关闭标签页 / 窗口")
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
        case #selector(openCommandPalette(_:)):
            return model.map { !$0.isUpdatingServers } ?? false
        default:
            return model != nil
        }
    }

    @objc func navigateSidebar(_ sender: NSMenuItem) {
        guard let model else { return }
        switch sender.tag {
        case 1: model.selectServer(model.selectedID ?? model.servers.first?.id)
        case 2: model.settingsRoute = .mesh
        case 3: model.settingsRoute = .channels
        case 4: model.showGlobalSettings(page: .panels)
        case 5: model.showGlobalSettings(page: .monitoring)
        case 6: model.showGlobalSettings(page: .system)
        default: break
        }
        if model.settingsRoute != .mesh {
            model.meshController.setSettingsVisible(false)
        }
        openSettings()
    }

    func installMainMenu() {
        let main = NSMenu()
        main.identifier = Self.mainMenuIdentifier
        let application = NSMenuItem(title: "SSH Mon", action: nil, keyEquivalent: "")
        let applicationMenu = NSMenu(title: "SSH Mon")
        let consoleItem = NSMenuItem(title: tr("打开管理控制台…"), action: #selector(openFleetConsole), keyEquivalent: "o")
        consoleItem.keyEquivalentModifierMask = [.command, .shift]
        consoleItem.target = self
        applicationMenu.addItem(consoleItem)
        let preferences = NSMenuItem(title: tr("偏好设置…"), action: #selector(openGlobalSettings), keyEquivalent: ",")
        preferences.target = self
        applicationMenu.addItem(preferences)
        applicationMenu.addItem(.separator())
        let quit = NSMenuItem(title: tr("退出 SSH Mon"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        applicationMenu.addItem(quit)
        let quitAndStop = NSMenuItem(
            title: tr("退出并停止后台会话"),
            action: #selector(quitAndStopBackgroundDaemon(_:)),
            keyEquivalent: "q"
        )
        quitAndStop.keyEquivalentModifierMask = [.command, .option]
        quitAndStop.target = self
        applicationMenu.addItem(quitAndStop)
        application.submenu = applicationMenu
        main.addItem(application)

        let shellTitle = tr("终端")
        let shellItem = NSMenuItem(title: shellTitle, action: nil, keyEquivalent: "")
        let shellMenu = NSMenu(title: shellTitle)
        let commandPalette = NSMenuItem(title: tr("命令面板与代码片段库…"), action: #selector(openCommandPalette(_:)), keyEquivalent: "p")
        commandPalette.keyEquivalentModifierMask = [.command, .shift]
        commandPalette.target = self
        shellMenu.addItem(commandPalette)
        let quickOpen = NSMenuItem(title: tr("快速跳转服务器 / 会话…"), action: #selector(openCommandPalette(_:)), keyEquivalent: "o")
        quickOpen.keyEquivalentModifierMask = [.command]
        quickOpen.target = self
        shellMenu.addItem(quickOpen)
        shellMenu.addItem(.separator())
        let newTab = NSMenuItem(title: tr("新建标签页"), action: #selector(newTerminalTab(_:)), keyEquivalent: "t")
        newTab.target = self
        shellMenu.addItem(newTab)
        let newTabCwd = NSMenuItem(title: tr("在当前路径新建标签页"), action: #selector(newTerminalTabInCurrentDirectory(_:)), keyEquivalent: "t")
        newTabCwd.keyEquivalentModifierMask = [.command, .shift]
        newTabCwd.target = self
        shellMenu.addItem(newTabCwd)
        let splitRight = NSMenuItem(title: tr("向右分屏"), action: #selector(SSHShellView.sshmonSplitRight(_:)), keyEquivalent: "d")
        splitRight.target = nil
        shellMenu.addItem(splitRight)
        let splitDown = NSMenuItem(title: tr("向下分屏"), action: #selector(SSHShellView.sshmonSplitDown(_:)), keyEquivalent: "d")
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        splitDown.target = nil
        shellMenu.addItem(splitDown)
        let broadcastInput = NSMenuItem(title: tr("广播输入到所有分屏"), action: #selector(SSHShellView.sshmonToggleBroadcastInput(_:)), keyEquivalent: "i")
        broadcastInput.keyEquivalentModifierMask = [.command, .option]
        broadcastInput.target = nil
        shellMenu.addItem(broadcastInput)
        shellMenu.addItem(.separator())
        let upArrowKey = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let downArrowKey = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let jumpPrevPrompt = NSMenuItem(title: tr("跳转到上一条命令提示符"), action: #selector(SSHShellView.sshmonJumpPreviousPrompt(_:)), keyEquivalent: upArrowKey)
        jumpPrevPrompt.keyEquivalentModifierMask = [.command, .shift]
        jumpPrevPrompt.target = nil
        shellMenu.addItem(jumpPrevPrompt)
        let jumpNextPrompt = NSMenuItem(title: tr("跳转到下一条命令提示符"), action: #selector(SSHShellView.sshmonJumpNextPrompt(_:)), keyEquivalent: downArrowKey)
        jumpNextPrompt.keyEquivalentModifierMask = [.command, .shift]
        jumpNextPrompt.target = nil
        shellMenu.addItem(jumpNextPrompt)
        let copyLastOutput = NSMenuItem(title: tr("复制上一条命令输出"), action: #selector(SSHShellView.sshmonCopyLastCommandOutput(_:)), keyEquivalent: "c")
        copyLastOutput.keyEquivalentModifierMask = [.command, .option, .shift]
        copyLastOutput.target = nil
        shellMenu.addItem(copyLastOutput)
        let copyLastCmdAndOutput = NSMenuItem(title: tr("复制上一条命令及输出"), action: #selector(SSHShellView.sshmonCopyLastCommandAndOutput(_:)), keyEquivalent: "")
        copyLastCmdAndOutput.target = nil
        shellMenu.addItem(copyLastCmdAndOutput)
        let injectHook = NSMenuItem(title: tr("注入零侵入 Shell 语义集成 (OSC 133)"), action: #selector(SSHShellView.sshmonInjectShellIntegration(_:)), keyEquivalent: "")
        injectHook.target = nil
        shellMenu.addItem(injectHook)
        shellMenu.addItem(.separator())
        let clearScrollback = NSMenuItem(title: tr("清屏"), action: #selector(SSHShellView.sshmonClearScrollback(_:)), keyEquivalent: "k")
        clearScrollback.target = nil
        shellMenu.addItem(clearScrollback)
        let reconnectTerminal = NSMenuItem(title: tr("重新连接终端"), action: #selector(SSHShellView.sshmonReconnectSession(_:)), keyEquivalent: "r")
        reconnectTerminal.keyEquivalentModifierMask = [.command, .shift]
        reconnectTerminal.target = nil
        shellMenu.addItem(reconnectTerminal)
        shellMenu.addItem(.separator())
        let smartClose = NSMenuItem(title: tr("关闭标签页 / 窗口"), action: #selector(smartCloseTabOrWindow(_:)), keyEquivalent: "w")
        smartClose.target = self
        shellMenu.addItem(smartClose)
        shellItem.submenu = shellMenu
        main.addItem(shellItem)

        let editTitle = tr("编辑")
        let edit = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let editing = NSMenu(title: editTitle)
        for (title, action, key) in [(tr("撤销"), Selector(("undo:")), "z"),
                                     (tr("剪切"), #selector(NSText.cut(_:)), "x"),
                                     (tr("拷贝"), #selector(NSText.copy(_:)), "c"),
                                     (tr("粘贴"), #selector(NSText.paste(_:)), "v"),
                                     (tr("全选"), #selector(NSText.selectAll(_:)), "a")] {
            editing.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))
        }
        editing.addItem(.separator())
        let find = NSMenuItem(title: tr("查找…"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        editing.addItem(find)
        let findNext = NSMenuItem(title: tr("查找下一个"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findNext.tag = Int(NSTextFinder.Action.nextMatch.rawValue)
        editing.addItem(findNext)
        let findPrevious = NSMenuItem(title: tr("查找上一个"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        findPrevious.tag = Int(NSTextFinder.Action.previousMatch.rawValue)
        editing.addItem(findPrevious)
        edit.submenu = editing
        main.addItem(edit)

        let viewTitle = tr("视图")
        let viewItem = NSMenuItem(title: viewTitle, action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: viewTitle)
        let toggleSFTPItem = NSMenuItem(title: tr("显示 / 隐藏 SFTP 文件栏"), action: #selector(toggleWorkspaceSFTPColumn(_:)), keyEquivalent: "e")
        toggleSFTPItem.keyEquivalentModifierMask = [.command, .shift]
        toggleSFTPItem.target = self
        viewMenu.addItem(toggleSFTPItem)
        let toggleMonitorItem = NSMenuItem(title: tr("显示 / 隐藏左侧监控栏"), action: #selector(toggleWorkspaceMonitorColumn(_:)), keyEquivalent: "s")
        toggleMonitorItem.keyEquivalentModifierMask = [.command, .control]
        toggleMonitorItem.target = self
        viewMenu.addItem(toggleMonitorItem)
        viewMenu.addItem(.separator())
        let wbSidebar = NSMenuItem(title: "显示 / 隐藏工作台侧边栏", action: #selector(toggleWorkbenchSidebar(_:)), keyEquivalent: "\\")
        wbSidebar.keyEquivalentModifierMask = [.command]
        wbSidebar.target = self
        viewMenu.addItem(wbSidebar)
        let wbDrawer = NSMenuItem(title: "显示 / 隐藏右侧伴侣抽屉", action: #selector(toggleWorkbenchCompanionDrawer(_:)), keyEquivalent: "]")
        wbDrawer.keyEquivalentModifierMask = [.command, .option]
        wbDrawer.target = self
        viewMenu.addItem(wbDrawer)
        let wbAutopilot = NSMenuItem(title: "显示 / 隐藏 Autopilot 目标栏", action: #selector(toggleWorkbenchAutopilot(_:)), keyEquivalent: "a")
        wbAutopilot.keyEquivalentModifierMask = [.command, .shift]
        wbAutopilot.target = self
        viewMenu.addItem(wbAutopilot)
        let wbWorktrees = NSMenuItem(title: "管理 Git Worktrees…", action: #selector(openWorkbenchWorktrees(_:)), keyEquivalent: "w")
        wbWorktrees.keyEquivalentModifierMask = [.command, .option]
        wbWorktrees.target = self
        viewMenu.addItem(wbWorktrees)
        let wbOrch = NSMenuItem(title: "打开编排与触发 / DAG 画布…", action: #selector(openWorkbenchOrchestration(_:)), keyEquivalent: "g")
        wbOrch.keyEquivalentModifierMask = [.command, .option]
        wbOrch.target = self
        viewMenu.addItem(wbOrch)
        let wbTimeline = NSMenuItem(title: "打开只读结构化时间线", action: #selector(openWorkbenchTranscriptTimeline(_:)), keyEquivalent: "")
        wbTimeline.target = self
        viewMenu.addItem(wbTimeline)
        let wbSandbox = NSMenuItem(title: "沙盒隔离计划与审计…", action: #selector(openWorkbenchSandboxPlanner(_:)), keyEquivalent: "")
        wbSandbox.target = self
        viewMenu.addItem(wbSandbox)
        let wbTeam = NSMenuItem(title: "团队治理与审计哈希链…", action: #selector(openWorkbenchTeamGovernance(_:)), keyEquivalent: "")
        wbTeam.target = self
        viewMenu.addItem(wbTeam)
        viewMenu.addItem(.separator())
        let zoomIn = NSMenuItem(title: tr("放大终端字体"), action: #selector(SSHShellView.sshmonZoomIn(_:)), keyEquivalent: "=")
        zoomIn.target = nil
        viewMenu.addItem(zoomIn)
        let zoomOut = NSMenuItem(title: tr("缩小终端字体"), action: #selector(SSHShellView.sshmonZoomOut(_:)), keyEquivalent: "-")
        zoomOut.target = nil
        viewMenu.addItem(zoomOut)
        let zoomReset = NSMenuItem(title: tr("实际字体大小"), action: #selector(SSHShellView.sshmonZoomReset(_:)), keyEquivalent: "0")
        zoomReset.target = nil
        viewMenu.addItem(zoomReset)
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let windowTitle = tr("窗口")
        let windowItem = NSMenuItem(title: windowTitle, action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: windowTitle)
        let closeWindowDirectly = NSMenuItem(title: tr("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeWindowDirectly.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(closeWindowDirectly)
        windowMenu.addItem(NSMenuItem(title: tr("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(.separator())
        let prevTab = NSMenuItem(title: tr("上一个标签页"), action: #selector(selectPreviousWorkspaceTab(_:)), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        prevTab.target = self
        windowMenu.addItem(prevTab)
        let nextTab = NSMenuItem(title: tr("下一个标签页"), action: #selector(selectNextWorkspaceTab(_:)), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        nextTab.target = self
        windowMenu.addItem(nextTab)
        for idx in 1...9 {
            let tabTitle = idx == 9
                ? tr("切换至最后一个标签页")
                : AppLanguageStore.shared.trFormat("切换标签页 %lld", idx)
            let selectTabItem = NSMenuItem(title: tabTitle, action: #selector(selectWorkspaceTabByNumber(_:)), keyEquivalent: "\(idx)")
            selectTabItem.keyEquivalentModifierMask = [.command]
            selectTabItem.tag = idx
            selectTabItem.target = self
            windowMenu.addItem(selectTabItem)
        }
        windowMenu.addItem(.separator())
        for (idx, label) in [(1, "服务器"), (2, "组网与协作"), (3, "跳板通道"), (4, "悬浮外观"), (5, "告警与历史"), (6, "通用与跨端")] {
            let nav = NSMenuItem(title: tr(label), action: #selector(navigateSidebar(_:)), keyEquivalent: "\(idx)")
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
}
