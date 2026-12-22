import AppKit
import Foundation
import SSHMonShared

extension ApplicationDelegate {
    private func tr(_ key: String) -> String {
        AppLanguageStore.shared.tr(key)
    }

    var effectiveKeyWindow: NSWindow? {
        testingKeyWindow ?? NSApp.keyWindow
    }

    func keyWorkbenchController() -> WorkbenchWindowController? {
        guard let model else { return nil }
        return model.workbenchWindow(for: effectiveKeyWindow)
    }

    func keyWorkspaceController() -> WorkspaceWindowController? {
        guard let model else { return nil }
        return model.workspaceWindow(for: effectiveKeyWindow)
    }

    func fallbackMenuHostID() -> UUID? {
        guard let model else { return nil }
        if let wb = model.workbenchWindowController {
            return wb.state.selectedNodeID
        }
        if let ws = model.primaryWorkspaceWindow {
            return ws.terminalSession?.server.id ?? ws.currentHostID
        }
        return model.selectedID ?? model.orderedDockServers.first?.id ?? WorkbenchNodeItem.localMacNodeID
    }

    // MARK: - Actions

    @objc func newWorkbenchWindow(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        let preferredNode = keyWorkbenchController()?.state.selectedNodeID ?? model.workbenchState.selectedNodeID
        _ = model.workbenchRouter.openNewWorkbenchWindow(selecting: preferredNode, focus: true)
    }

    @objc func newTerminalTab(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        if let workspace = keyWorkspaceController() {
            workspace.addSameServerTab()
            return
        }
        if let workbench = keyWorkbenchController() {
            model.workbenchRouter.openInstantShell(on: workbench.state.selectedNodeID, in: workbench)
            return
        }
        let targetNode = fallbackMenuHostID() ?? WorkbenchNodeItem.localMacNodeID
        model.workbenchRouter.openInstantShell(on: targetNode)
    }

    @objc func openWorkbenchQuickLauncher(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        model.workbenchRouter.openQuickLauncher(in: keyWorkbenchController())
    }

    @objc func createNewWorkbenchBot(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        let target = keyWorkbenchController() ?? model.openPrimaryWorkbenchWindow(focus: true)
        model.workbenchRouter.openCreateBotSheet(for: target.state.selectedNodeID, in: target)
    }

    @objc func toggleWorkbenchCommandBar(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        let target = keyWorkbenchController() ?? model.openPrimaryWorkbenchWindow(focus: true)
        model.toggleWorkbenchCommandBar(in: target)
    }

    @objc func newTerminalTabInCurrentDirectory(_ sender: Any?) {
        guard let model, !model.isUpdatingServers else { return }
        if let workspace = keyWorkspaceController() {
            if let activeTab = workspace.terminalSession {
                workspace.openTabInCurrentDirectory(from: activeTab.id)
            } else {
                workspace.addSameServerTab()
            }
            return
        }
        model.workbenchRouter.openTabInCurrentDirectory(in: keyWorkbenchController())
    }

    @objc func smartCloseTabOrWindow(_ sender: Any?) {
        if let workbench = keyWorkbenchController(), let model {
            _ = model.workbenchRouter.closeActiveTabOrWindow(in: workbench, sender: sender)
            return
        }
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
        effectiveKeyWindow?.performClose(sender)
    }

    @objc func focusPreviousSplitPane(_ sender: Any?) {
        model?.workbenchRouter.focusAdjacentPane(delta: -1, in: keyWorkbenchController())
    }

    @objc func focusNextSplitPane(_ sender: Any?) {
        model?.workbenchRouter.focusAdjacentPane(delta: 1, in: keyWorkbenchController())
    }

    @objc func toggleWorkspaceSFTPColumn(_ sender: Any?) {
        if let workspace = keyWorkspaceController() {
            workspace.toggleSFTP()
            return
        }
        model?.workbenchRouter.toggleInspectorTab(.files, in: keyWorkbenchController())
    }

    @objc func toggleWorkspaceMonitorColumn(_ sender: Any?) {
        if let workspace = keyWorkspaceController() {
            workspace.toggleMonitorCollapsed()
            return
        }
        model?.workbenchRouter.toggleInspectorTab(.telemetry, in: keyWorkbenchController())
    }

    @objc func toggleWorkbenchSidebar(_ sender: Any?) {
        model?.workbenchRouter.toggleSidebar(in: keyWorkbenchController())
    }

    @objc func toggleWorkbenchCompanionDrawer(_ sender: Any?) {
        model?.workbenchRouter.toggleInspector(in: keyWorkbenchController())
    }

    @objc func selectWorkbenchInspectorTabByNumber(_ sender: NSMenuItem) {
        model?.workbenchRouter.selectInspectorTab(atShortcutDigit: sender.tag, in: keyWorkbenchController())
    }

    @objc func toggleWorkbenchAutopilot(_ sender: Any?) {
        guard let model else { return }
        let target = keyWorkbenchController() ?? model.openPrimaryWorkbenchWindow(focus: true)
        target.state.autopilotVisible.toggle()
    }

    @objc func openWorkbenchWorktrees(_ sender: Any?) {
        guard let model else { return }
        let target = keyWorkbenchController() ?? model.openPrimaryWorkbenchWindow(focus: true)
        target.state.worktreeSheetPresented = true
    }

    @objc func openWorkbenchOrchestration(_ sender: Any?) {
        model?.openWorkbenchOrchestration(.dagCanvas, in: keyWorkbenchController())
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

    @objc func openWorkbenchAuditLog(_ sender: Any?) {
        model?.presentWorkbenchAuditSheet(in: keyWorkbenchController())
    }

    @objc func selectPreviousWorkspaceTab(_ sender: Any?) {
        if let workspace = keyWorkspaceController() {
            workspace.stepTab(by: -1)
            return
        }
        model?.workbenchRouter.stepActiveSession(by: -1, in: keyWorkbenchController())
    }

    @objc func selectNextWorkspaceTab(_ sender: Any?) {
        if let workspace = keyWorkspaceController() {
            workspace.stepTab(by: 1)
            return
        }
        model?.workbenchRouter.stepActiveSession(by: 1, in: keyWorkbenchController())
    }

    @objc func selectWorkspaceTabByNumber(_ sender: NSMenuItem) {
        if let workspace = keyWorkspaceController() {
            workspace.selectTabAtShortcutIndex(sender.tag)
            return
        }
        model?.workbenchRouter.selectSession(atShortcutIndex: sender.tag, in: keyWorkbenchController())
    }

    @objc func openCommandPalette(_ sender: Any?) {
        guard let model else { return }
        if let workspace = keyWorkspaceController() {
            model.presentCommandPalette(
                preferredSession: workspace.terminalSession?.splitContainer.displaySession ?? workspace.terminalSession,
                activeWorkspace: workspace
            )
            return
        }
        let wb = keyWorkbenchController() ?? model.workbenchWindowController
        let preferredPane: SSHTerminalSession? = wb.flatMap { controller in
            guard case .remote(let tabID, let paneID) = model.resolveWorkbenchStage(in: controller.state).terminal,
                  let remote = model.session(byTabID: tabID) else {
                return nil
            }
            return remote.splitContainer.session(for: paneID) ?? remote
        }
        model.presentCommandPalette(
            preferredSession: preferredPane,
            activeWorkspace: nil
        )
    }

    @objc func quitAndStopBackgroundDaemon(_ sender: Any?) {
        model?.stopBackgroundDaemonOnNextShutdown = true
        NSApp.terminate(sender)
    }

    // MARK: - Menu Item Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(quit), #selector(quitAndStopBackgroundDaemon(_:)):
            return true
        case #selector(openHostTerminal(_:)),
             #selector(openHostTerminalInNewWindow(_:)),
             #selector(openHostSFTP(_:)),
             #selector(newWorkbenchWindow(_:)),
             #selector(openWorkbenchQuickLauncher(_:)),
             #selector(createNewWorkbenchBot(_:)),
             #selector(toggleWorkbenchCommandBar(_:)),
             #selector(openCommandPalette(_:)):
            return model.map { !$0.isUpdatingServers } ?? false
        case #selector(toggleHost(_:)):
            return model.map { !$0.isDemo && !$0.isUpdatingServers } ?? false
        case #selector(newTerminalTab(_:)):
            return model.map { !$0.isUpdatingServers } ?? false
        case #selector(newTerminalTabInCurrentDirectory(_:)):
            if let workspace = keyWorkspaceController() { return workspace.terminalSession != nil }
            guard let model, let wb = keyWorkbenchController() ?? model.workbenchWindowController else { return false }
            return model.workbenchRouter.hasActiveSessionToClose(in: wb.state)
        case #selector(smartCloseTabOrWindow(_:)):
            return validateSmartCloseMenuItem(menuItem)
        case #selector(toggleWorkspaceSFTPColumn(_:)):
            if keyWorkspaceController() != nil { return true }
            guard let wb = keyWorkbenchController() ?? model?.workbenchWindowController else { return false }
            return wb.state.selectedNodeID != WorkbenchNodeItem.localMacNodeID
        case #selector(toggleWorkspaceMonitorColumn(_:)):
            if let workspace = keyWorkspaceController() {
                return workspace.terminalSession != nil || workspace.sftpSession != nil
            }
            guard let wb = keyWorkbenchController() ?? model?.workbenchWindowController else { return false }
            return wb.state.selectedNodeID != WorkbenchNodeItem.localMacNodeID
        case #selector(toggleWorkbenchSidebar(_:)):
            let shown = (keyWorkbenchController()?.state ?? model?.workbenchState)?.sidebarVisible ?? true
            menuItem.title = shown ? "隐藏侧边栏" : "显示侧边栏"
            return model != nil
        case #selector(toggleWorkbenchCompanionDrawer(_:)):
            let shown = (keyWorkbenchController()?.state ?? model?.workbenchState)?.companionVisible ?? false
            menuItem.title = shown ? "隐藏右侧检查器" : "显示右侧检查器"
            return model != nil
        case #selector(selectWorkbenchInspectorTabByNumber(_:)):
            let state = keyWorkbenchController()?.state ?? model?.workbenchState
            let isLocal = (state?.selectedNodeID ?? WorkbenchNodeItem.localMacNodeID) == WorkbenchNodeItem.localMacNodeID
            if let tab = WorkbenchCompanionTab.tab(forShortcutDigit: menuItem.tag, isLocal: isLocal) {
                menuItem.title = "检查器：\(tab.title)"
                return true
            }
            menuItem.title = "检查器标签 \(menuItem.tag)"
            return false
        case #selector(focusPreviousSplitPane(_:)), #selector(focusNextSplitPane(_:)):
            guard let model, let wb = keyWorkbenchController() ?? model.workbenchWindowController,
                  let remoteID = model.resolveWorkbenchStage(in: wb.state).remoteTabID,
                  let remote = model.session(byTabID: remoteID) else { return false }
            return remote.splitContainer.hasSplits
        case #selector(selectPreviousWorkspaceTab(_:)), #selector(selectNextWorkspaceTab(_:)):
            if let workspace = keyWorkspaceController() { return workspace.openTabs.count > 1 }
            guard let model else { return false }
            let state = keyWorkbenchController()?.state ?? model.workbenchState
            return model.workbenchRouter.orderedSessions(for: state).count > 1
        case #selector(selectWorkspaceTabByNumber(_:)):
            if let workspace = keyWorkspaceController() { return !workspace.openTabs.isEmpty }
            guard let model else { return false }
            let state = keyWorkbenchController()?.state ?? model.workbenchState
            return !model.workbenchRouter.orderedSessions(for: state).isEmpty
        default:
            return model != nil
        }
    }

    private func validateSmartCloseMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let workbench = keyWorkbenchController(), let model {
            let stage = model.resolveWorkbenchStage(in: workbench.state)
            if let remoteID = stage.remoteTabID,
               let remote = model.session(byTabID: remoteID),
               remote.splitContainer.hasSplits {
                menuItem.title = tr("关闭当前分屏")
            } else if stage.terminal != nil {
                menuItem.title = tr("关闭标签页")
            } else {
                menuItem.title = tr("关闭窗口")
            }
            return true
        }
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
}
