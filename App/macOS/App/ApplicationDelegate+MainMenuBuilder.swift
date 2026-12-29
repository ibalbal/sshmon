import AppKit
import Foundation
import SSHMonShared
import SSHMonCore

extension ApplicationDelegate {
    private func menuTr(_ key: String) -> String {
        AppLanguageStore.shared.tr(key)
    }

    func installMainMenu() {
        let brand = BrandConstants.displayName
        let main = NSMenu()
        main.identifier = Self.mainMenuIdentifier

        let appItem = NSMenuItem(title: brand, action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: brand)
        appMenu.addItem(makeMenuItem(menuTr("打开管理控制台…"), #selector(openFleetConsole), "o", [.command, .shift]))
        appMenu.addItem(makeMenuItem(menuTr("偏好设置…"), #selector(openGlobalSettings), ","))
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem("退出 \(brand)", #selector(quit), "q"))
        appMenu.addItem(makeMenuItem(menuTr("退出并停止后台会话"), #selector(quitAndStopBackgroundDaemon(_:)), "q", [.command, .option]))
        appItem.submenu = appMenu
        main.addItem(appItem)

        main.addItem(buildShellMenu())
        main.addItem(buildEditMenu())
        main.addItem(buildViewMenu())

        let windowItem = buildWindowMenu()
        main.addItem(windowItem)
        NSApp.windowsMenu = windowItem.submenu
        NSApp.mainMenu = main
    }

    private func buildShellMenu() -> NSMenuItem {
        let title = menuTr("终端")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.addItem(makeMenuItem("新建工作台窗口", #selector(newWorkbenchWindow(_:)), "n"))
        menu.addItem(makeMenuItem(menuTr("新建标签页"), #selector(newTerminalTab(_:)), "t"))
        menu.addItem(makeMenuItem("新建 Bot", #selector(createNewWorkbenchBot(_:)), "b", [.command, .shift]))
        menu.addItem(makeMenuItem("快速启动器（预设 / 目录）…", #selector(openWorkbenchQuickLauncher(_:)), "t", [.command, .option]))
        menu.addItem(makeMenuItem(menuTr("在当前路径新建标签页"), #selector(newTerminalTabInCurrentDirectory(_:)), "t", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem("召唤 / 聚焦 Bot 指令栏", #selector(toggleWorkbenchCommandBar(_:)), "k"))
        menu.addItem(makeMenuItem("召唤 / 收起灵魂副驾指令栏", #selector(toggleWorkbenchCopilotBar(_:)), "l", [.command, .shift]))
        menu.addItem(makeMenuItem(menuTr("命令面板与代码片段库…"), #selector(openCommandPalette(_:)), "p", [.command, .shift]))
        menu.addItem(makeMenuItem(menuTr("快速跳转服务器 / 会话…"), #selector(openCommandPalette(_:)), "o"))
        menu.addItem(.separator())
        menu.addItem(makeResponderMenuItem(menuTr("向右分屏"), #selector(SSHShellView.sshmonSplitRight(_:)), "d"))
        menu.addItem(makeResponderMenuItem(menuTr("向下分屏"), #selector(SSHShellView.sshmonSplitDown(_:)), "d", [.command, .shift]))
        menu.addItem(makeResponderMenuItem(menuTr("广播输入到所有分屏"), #selector(SSHShellView.sshmonToggleBroadcastInput(_:)), "i", [.command, .option]))
        let leftKey = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let rightKey = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        menu.addItem(makeMenuItem("聚焦上一分屏", #selector(focusPreviousSplitPane(_:)), leftKey, [.command, .option]))
        menu.addItem(makeMenuItem("聚焦下一分屏", #selector(focusNextSplitPane(_:)), rightKey, [.command, .option]))
        menu.addItem(.separator())
        let upKey = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let downKey = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        menu.addItem(makeResponderMenuItem(menuTr("跳转到上一条命令提示符"), #selector(SSHShellView.sshmonJumpPreviousPrompt(_:)), upKey, [.command, .shift]))
        menu.addItem(makeResponderMenuItem(menuTr("跳转到下一条命令提示符"), #selector(SSHShellView.sshmonJumpNextPrompt(_:)), downKey, [.command, .shift]))
        menu.addItem(makeResponderMenuItem(menuTr("复制上一条命令输出"), #selector(SSHShellView.sshmonCopyLastCommandOutput(_:)), "c", [.command, .option, .shift]))
        menu.addItem(makeResponderMenuItem(menuTr("复制上一条命令及输出"), #selector(SSHShellView.sshmonCopyLastCommandAndOutput(_:)), ""))
        menu.addItem(makeResponderMenuItem(menuTr("注入零侵入 Shell 语义集成 (OSC 133)"), #selector(SSHShellView.sshmonInjectShellIntegration(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(makeResponderMenuItem(menuTr("清屏"), #selector(SSHShellView.sshmonClearScrollback(_:)), "k", [.command, .option]))
        menu.addItem(makeResponderMenuItem(menuTr("重置终端状态"), #selector(SSHShellView.contextResetTerminalState(_:)), ""))
        menu.addItem(makeResponderMenuItem(menuTr("接回"), #selector(SSHShellView.sshmonReconnectSession(_:)), "r", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(makeResponderMenuItem(menuTr("申请控制权"), #selector(SSHShellView.sshmonRequestControl(_:)), ""))
        let sessions = menu.addItem(withTitle: menuTr("管理会话"), action: nil, keyEquivalent: "")
        sessions.submenu = MacSessionMenuBar(model: model)
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(menuTr("关闭标签页 / 窗口"), #selector(smartCloseTabOrWindow(_:)), "w"))
        item.submenu = menu
        return item
    }

    private func buildEditMenu() -> NSMenuItem {
        let title = menuTr("编辑")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        for (label, action, key) in [
            (menuTr("撤销"), Selector(("undo:")), "z"),
            (menuTr("剪切"), #selector(NSText.cut(_:)), "x"),
            (menuTr("拷贝"), #selector(NSText.copy(_:)), "c"),
            (menuTr("粘贴"), #selector(NSText.paste(_:)), "v"),
            (menuTr("全选"), #selector(NSText.selectAll(_:)), "a")
        ] {
            menu.addItem(NSMenuItem(title: label, action: action, keyEquivalent: key))
        }
        menu.addItem(.separator())
        let find = NSMenuItem(title: menuTr("查找…"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "f")
        find.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        menu.addItem(find)
        let findNext = NSMenuItem(title: menuTr("查找下一个"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findNext.tag = Int(NSTextFinder.Action.nextMatch.rawValue)
        menu.addItem(findNext)
        let findPrev = NSMenuItem(title: menuTr("查找上一个"), action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
        findPrev.keyEquivalentModifierMask = [.command, .shift]
        findPrev.tag = Int(NSTextFinder.Action.previousMatch.rawValue)
        menu.addItem(findPrev)
        item.submenu = menu
        return item
    }

    private func buildViewMenu() -> NSMenuItem {
        let title = menuTr("视图")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.addItem(makeMenuItem(AirTTYConnectionText.string("attention.reviewWaitingHosts"), #selector(reviewConnectionRequests), ""))
        menu.addItem(makeMenuItem("显示 / 隐藏侧边栏", #selector(toggleWorkbenchSidebar(_:)), "\\"))
        menu.addItem(makeMenuItem("显示 / 隐藏右侧检查器", #selector(toggleWorkbenchCompanionDrawer(_:)), "]", [.command, .option]))
        menu.addItem(makeMenuItem(menuTr("显示 / 隐藏 SFTP 文件栏"), #selector(toggleWorkspaceSFTPColumn(_:)), "e", [.command, .shift]))
        menu.addItem(makeMenuItem("显示 / 隐藏遥测检查器", #selector(toggleWorkspaceMonitorColumn(_:)), "s", [.command, .control]))
        for idx in 1...4 {
            let tabItem = makeMenuItem("检查器标签 \(idx)", #selector(selectWorkbenchInspectorTabByNumber(_:)), "\(idx)", [.command, .option])
            tabItem.tag = idx
            menu.addItem(tabItem)
        }
        menu.addItem(.separator())
        menu.addItem(makeMenuItem("显示 / 隐藏 Autopilot 目标栏", #selector(toggleWorkbenchAutopilot(_:)), "a", [.command, .shift]))
        menu.addItem(makeMenuItem("管理 Git Worktrees…", #selector(openWorkbenchWorktrees(_:)), "w", [.command, .option]))
        menu.addItem(makeMenuItem("打开 DAG 编排与触发…", #selector(openWorkbenchOrchestration(_:)), "g", [.command, .option]))
        menu.addItem(makeMenuItem("打开只读结构化时间线", #selector(openWorkbenchTranscriptTimeline(_:)), ""))
        menu.addItem(makeMenuItem("沙盒隔离计划与审计…", #selector(openWorkbenchSandboxPlanner(_:)), ""))
        menu.addItem(makeMenuItem("团队治理与审计哈希链…", #selector(openWorkbenchTeamGovernance(_:)), ""))
        menu.addItem(makeMenuItem("审批审计日志…", #selector(openWorkbenchAuditLog(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(makeResponderMenuItem(
            menuTr("回到最新"), #selector(SSHShellView.airttyJumpToLatest(_:)), String(UnicodeScalar(NSEndFunctionKey)!)
        ))
        menu.addItem(.separator())
        menu.addItem(makeResponderMenuItem(menuTr("放大终端字体"), #selector(SSHShellView.sshmonZoomIn(_:)), "="))
        menu.addItem(makeResponderMenuItem(menuTr("缩小终端字体"), #selector(SSHShellView.sshmonZoomOut(_:)), "-"))
        menu.addItem(makeResponderMenuItem(menuTr("实际字体大小"), #selector(SSHShellView.sshmonZoomReset(_:)), "0"))
        menu.addItem(.separator())
        let fullScreen = NSMenuItem(title: "进入全屏幕", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        menu.addItem(fullScreen)
        item.submenu = menu
        return item
    }

    @objc private func reviewConnectionRequests() {
        if NSApp.keyWindow == nil { _ = model?.workbenchRouter.ensureWindow() }
        AirTTYConnectionPresentation.shared.openRequests()
    }

    private func buildWindowMenu() -> NSMenuItem {
        let title = menuTr("窗口")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        let closeWindow = NSMenuItem(title: menuTr("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeWindow.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(closeWindow)
        menu.addItem(NSMenuItem(title: menuTr("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(makeMenuItem(menuTr("上一个标签页"), #selector(selectPreviousWorkspaceTab(_:)), "[", [.command, .shift]))
        menu.addItem(makeMenuItem(menuTr("下一个标签页"), #selector(selectNextWorkspaceTab(_:)), "]", [.command, .shift]))
        for idx in 1...9 {
            let tabTitle = idx == 9
                ? menuTr("切换至最后一个标签页")
                : AppLanguageStore.shared.trFormat("切换标签页 %lld", idx)
            let selectItem = makeMenuItem(tabTitle, #selector(selectWorkspaceTabByNumber(_:)), "\(idx)")
            selectItem.tag = idx
            menu.addItem(selectItem)
        }
        menu.addItem(.separator())
        for (idx, label) in [(1, "服务器"), (2, "组网与协作"), (3, "跳板通道"), (4, "工作区与外观"), (5, "告警与历史"), (6, "通用与跨端")] {
            let nav = makeMenuItem(menuTr(label), #selector(navigateSidebar(_:)), "\(idx)", [.command, .control])
            nav.tag = idx
            menu.addItem(nav)
        }
        item.submenu = menu
        return item
    }

    private func makeMenuItem(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        item.target = self
        return item
    }

    private func makeResponderMenuItem(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = [.command]
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        item.target = nil
        return item
    }
}
