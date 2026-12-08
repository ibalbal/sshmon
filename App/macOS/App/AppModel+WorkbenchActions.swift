import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Window Lifecycle & Multi-Window Registry

    func registerWorkbenchWindow(_ controller: WorkbenchWindowController) {
        let wb = workbenchState
        if !wb.windowControllers.contains(where: { $0 === controller }) {
            wb.windowControllers.append(controller)
        }
        if controller.isPrimaryWindow || wb.windowController == nil {
            wb.windowController = controller
        }
    }

    func unregisterWorkbenchWindow(_ controller: WorkbenchWindowController) {
        let wb = workbenchState
        wb.windowControllers.removeAll { $0 === controller }
        if wb.windowController === controller {
            wb.windowController = wb.windowControllers.first(where: \.isPrimaryWindow)
                ?? wb.windowControllers.last
        }
    }

    @discardableResult
    func openPrimaryWorkbenchWindow(selecting hostID: UUID? = nil, focus: Bool = true) -> WorkbenchWindowController {
        let wb = workbenchState
        wb.loadPersistedLayoutIfNeeded(from: defaults, isDemo: isDemo)
        if let hostID, states[hostID] != nil {
            let switchedNode = (wb.selectedNodeID != hostID)
            wb.selectedNodeID = hostID
            wb.expandedNodeIDs.insert(hostID)
            wb.reconcileCompanionTab(isLocal: false)
            selectedID = hostID
            if switchedNode {
                wb.selectedSessionID = activeWorkbenchRemoteSessionID(in: wb)
            }
        } else if hostID == WorkbenchNodeItem.localMacNodeID {
            let switchedNode = (wb.selectedNodeID != WorkbenchNodeItem.localMacNodeID)
            wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
            wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
            wb.reconcileCompanionTab(isLocal: true)
            if switchedNode {
                wb.selectedSessionID = wb.localSessions.last?.id
            }
        }
        let controller: WorkbenchWindowController
        if let existing = wb.windowControllers.first(where: \.isPrimaryWindow) ?? wb.windowController {
            controller = existing
        } else {
            let created = WorkbenchWindowController(model: self, state: wb)
            registerWorkbenchWindow(created)
            controller = created
        }
        controller.present(focus: focus)
        return controller
    }

    /// Creates a secondary independent `WorkbenchWindow` (`⌘N` / "在新窗口打开").
    @discardableResult
    func createAdditionalWorkbenchWindow(selecting hostID: UUID? = nil, focus: Bool = true) -> WorkbenchWindowController {
        let wb = workbenchState
        if wb.windowControllers.isEmpty && wb.windowController == nil {
            return openPrimaryWorkbenchWindow(selecting: hostID, focus: focus)
        }
        let windowState = WorkbenchState()
        windowState.loadPersistedLayoutIfNeeded(from: defaults, isDemo: isDemo)
        windowState.sessionSortMode = wb.sessionSortMode
        let resolvedNode = hostID ?? wb.selectedNodeID
        if resolvedNode != WorkbenchNodeItem.localMacNodeID, states[resolvedNode] != nil {
            windowState.selectedNodeID = resolvedNode
            windowState.selectedSessionID = existingTerminalSession(for: resolvedNode)?.id
            windowState.reconcileCompanionTab(isLocal: false)
        } else {
            windowState.selectedNodeID = WorkbenchNodeItem.localMacNodeID
            windowState.selectedSessionID = wb.localSessions.last?.id
            windowState.reconcileCompanionTab(isLocal: true)
        }
        let offset = CGFloat((wb.windowControllers.count) % 6) * 26
        let created = WorkbenchWindowController(model: self, state: windowState, cascadeOffset: offset)
        registerWorkbenchWindow(created)
        created.present(focus: focus)
        return created
    }

    // MARK: - Session Presentation Tracking

    func isSessionPresentedOutsideWorkbench(
        _ sessionID: UUID,
        excluding excludedController: WorkbenchWindowController? = nil
    ) -> Bool {
        if workbenchState.windowControllers.contains(where: {
            $0 !== excludedController && $0.isOpenInDock && $0.state.presentedRemoteSessionID == sessionID
        }) {
            return true
        }
        if workspaceWindows.contains(where: { $0.isOpenInDock && $0.terminalSession?.id == sessionID }) {
            return true
        }
        if let strip, strip.session.terminalExpanded, strip.session.activeTerminalTabID == sessionID {
            return true
        }
        return false
    }

    func isSFTPPresentedOutsideWorkbench(
        hostID: UUID,
        excluding excludedController: WorkbenchWindowController? = nil
    ) -> Bool {
        if workbenchState.windowControllers.contains(where: {
            $0 !== excludedController && $0.isOpenInDock && $0.state.presentedSFTPHostID == hostID
        }) {
            return true
        }
        if workspaceWindows.contains(where: { $0.isOpenInDock && $0.sftpSession?.server.id == hostID }) {
            return true
        }
        if let strip, strip.session.sftpExpanded, strip.session.previewID == hostID {
            return true
        }
        return false
    }

    /// Atomically updates `SSHTerminalSession.isPresented` for the session hosted in a `WorkbenchWindow`
    /// without clearing `isPresented` on sessions simultaneously hosted in another window or strip.
    func syncWorkbenchPresentedRemoteSession(
        to nextSessionID: UUID?,
        in targetState: WorkbenchState? = nil,
        activateIn window: NSWindow? = nil,
        focus: Bool = false
    ) {
        let wb = targetState ?? workbenchState
        let owner = workbenchState.windowControllers.first(where: { $0.state === wb })
        let previousID = wb.presentedRemoteSessionID
        var changed = (previousID != nextSessionID)
        if let previousID, previousID != nextSessionID,
           let previous = session(byTabID: previousID),
           !isSessionPresentedOutsideWorkbench(previousID, excluding: owner) {
            previous.isPresented = false
            previous.inputFocused = false
            previous.splitContainer.syncInputFocus(windowIsKey: false)
        }
        wb.presentedRemoteSessionID = nextSessionID
        if let nextSessionID, let next = session(byTabID: nextSessionID) {
            if !next.isPresented {
                next.isPresented = true
                changed = true
            }
            if let window {
                next.activate(in: window, focus: focus)
            }
        }
        if changed {
            notifyWorkspaceSessionsChanged()
        }
    }

    func syncWorkbenchPresentedSFTP(for nextHostID: UUID?, in targetState: WorkbenchState? = nil) {
        let wb = targetState ?? workbenchState
        let owner = workbenchState.windowControllers.first(where: { $0.state === wb })
        let previousHostID = wb.presentedSFTPHostID
        if let previousHostID, previousHostID != nextHostID,
           let previous = existingSFTPSession(for: previousHostID),
           !isSFTPPresentedOutsideWorkbench(hostID: previousHostID, excluding: owner) {
            previous.isPresented = false
        }
        wb.presentedSFTPHostID = nextHostID
        if let nextHostID, let next = existingSFTPSession(for: nextHostID) {
            next.isPresented = true
        }
    }

    /// Safe post-render entry point (invoked from `.task`) to lazily create & activate SFTP in the inspector.
    func ensureWorkbenchSFTPSessionPresented(for hostID: UUID, in targetState: WorkbenchState? = nil) {
        guard states[hostID] != nil, let sftp = sftpSession(for: hostID) else {
            syncWorkbenchPresentedSFTP(for: nil, in: targetState)
            return
        }
        syncWorkbenchPresentedSFTP(for: hostID, in: targetState)
        sftp.activate()
    }

    // MARK: - Node & Session Selection

    func selectLocalWorkbenchNode(openWindow: Bool = false) {
        let wb = workbenchState
        wb.selectedBotID = nil
        wb.selectedNodeID = WorkbenchNodeItem.localMacNodeID
        wb.expandedNodeIDs.insert(WorkbenchNodeItem.localMacNodeID)
        wb.reconcileCompanionTab(isLocal: true)
        wb.selectedSessionID = latestStandaloneSessionID(for: WorkbenchNodeItem.localMacNodeID)
        syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
        syncWorkbenchPresentedSFTP(for: nil, in: wb)
        if openWindow {
            _ = openPrimaryWorkbenchWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: true)
        }
    }

    /// Single-click Node behavior (ZERO "choose terminal vs AI" gate):
    /// switches directly to the node's latest standalone terminal, OR immediately creates & connects
    /// a pure terminal `Session` when `connectIfEmpty == true`.
    func selectWorkbenchNode(
        _ nodeID: UUID,
        in controller: WorkbenchWindowController? = nil,
        connectIfEmpty: Bool = true
    ) {
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        let visibleWin = (resolvedController?.window.isVisible == true) ? resolvedController?.window : nil

        wb.selectedBotID = nil
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.reconcileCompanionTab(isLocal: true)
            if let latestLocalID = latestStandaloneSessionID(for: nodeID) {
                wb.selectedSessionID = latestLocalID
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
                syncWorkbenchPresentedSFTP(for: nil, in: wb)
                localPTYSession(for: latestLocalID)?.focus(in: visibleWin)
            } else if connectIfEmpty {
                launchWorkbenchSession(
                    WorkbenchLaunchRequest(nodeID: nodeID, directory: "~", preset: .loginShell, customCommand: ""),
                    in: resolvedController
                )
                return
            } else {
                wb.selectedSessionID = nil
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
                syncWorkbenchPresentedSFTP(for: nil, in: wb)
            }
        } else if states[nodeID] != nil {
            wb.reconcileCompanionTab(isLocal: false)
            selectedID = nodeID
            if let nextID = latestStandaloneSessionID(for: nodeID) {
                wb.selectedSessionID = nextID
                if let term = session(byTabID: nextID) {
                    term.splitContainer.markAllRead()
                }
                syncWorkbenchPresentedRemoteSession(
                    to: visibleWin != nil ? nextID : nil,
                    in: wb,
                    activateIn: visibleWin,
                    focus: true
                )
            } else if connectIfEmpty {
                launchWorkbenchSession(
                    WorkbenchLaunchRequest(nodeID: nodeID, directory: "~", preset: .loginShell, customCommand: ""),
                    in: resolvedController
                )
                return
            } else {
                wb.selectedSessionID = nil
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
            }
        }
        resolvedController?.updateWindowTitle()
        refreshDetailVisibility()
    }

    func selectWorkbenchSession(nodeID: UUID, sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchWindowController
        let wb = resolvedController?.state ?? workbenchState
        let visibleWin = (resolvedController?.window.isVisible == true) ? resolvedController?.window : nil

        // Selecting a Bot-owned session focuses that Bot; selecting a standalone session enters pure terminal mode.
        if let owningBot = workbenchBotStore.bot(owningSession: sessionID) {
            workbenchBotStore.selectBotSession(sessionID, in: owningBot.id)
            selectWorkbenchBot(owningBot.id, in: resolvedController)
            return
        }
        wb.selectedBotID = nil
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.reconcileCompanionTab(isLocal: true)
            wb.selectedSessionID = sessionID
            syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
            syncWorkbenchPresentedSFTP(for: nil, in: wb)
            if let idx = workbenchState.localSessions.firstIndex(where: { $0.id == sessionID }) {
                workbenchState.localSessions[idx].hasCompletedUnreadTask = false
            }
            localPTYSession(for: sessionID)?.focus(in: visibleWin)
        } else if states[nodeID] != nil {
            wb.reconcileCompanionTab(isLocal: false)
            selectedID = nodeID
            let resolvedRoot = terminalSessions.first(where: { $0.id == sessionID || $0.splitContainer.contains(sessionID) })
            let rootTabID = resolvedRoot?.id ?? sessionID
            wb.selectedSessionID = rootTabID
            setActiveTerminalTab(rootTabID)
            if let resolvedRoot {
                resolvedRoot.splitContainer.markAllRead()
                if resolvedRoot.id != sessionID {
                    resolvedRoot.splitContainer.focus(sessionID, makeFirstResponder: false)
                }
            }
            syncWorkbenchPresentedRemoteSession(
                to: visibleWin != nil ? rootTabID : nil,
                in: wb,
                activateIn: visibleWin,
                focus: true
            )
        }
        resolvedController?.updateWindowTitle()
        refreshDetailVisibility()
    }

    // MARK: - Closing Sessions

    func requestCloseWorkbenchRemoteTab(_ tabID: UUID, in controller: WorkbenchWindowController? = nil) {
        guard let target = session(byTabID: tabID) else { return }
        let activeCount = target.splitContainer.activeConnectionCount
        guard activeCount > 0,
              let window = (controller ?? workbenchWindowController)?.window,
              window.isVisible else {
            closeWorkbenchRemoteTab(tabID)
            return
        }
        let lang = AppLanguageStore.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.trFormat("停止并关闭「%@」？", target.tabServerTitle)
        alert.informativeText = activeCount > 1
            ? lang.trFormat("该标签包含 %lld 个活跃终端分屏。关闭标签会终止这些会话；直接关闭窗口则仅分离界面并保持后台运行。", activeCount)
            : lang.tr("关闭此标签会终止当前终端会话；直接关闭窗口则仅分离界面并保持后台运行。")
        let stopButton = alert.addButton(withTitle: lang.tr("停止并关闭"))
        stopButton.hasDestructiveAction = true
        alert.addButton(withTitle: lang.tr("取消"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.closeWorkbenchRemoteTab(tabID)
        }
    }

    func closeWorkbenchRemoteTab(_ tabID: UUID) {
        let hostID = session(byTabID: tabID)?.server.id
        let allStates = ([workbenchState] + workbenchState.windowControllers.map(\.state))
        var visited = Set<ObjectIdentifier>()
        for state in allStates where visited.insert(ObjectIdentifier(state)).inserted {
            if state.presentedRemoteSessionID == tabID {
                syncWorkbenchPresentedRemoteSession(to: nil, in: state)
            }
        }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(tabID) }) {
            ownerWorkspace.closeTab(tabID)
        } else {
            removeIdleDuplicateSessionIfUnused(tabID)
        }
        workbenchState.botStore?.removeClosedSession(tabID)
        visited.removeAll()
        for state in allStates where visited.insert(ObjectIdentifier(state)).inserted {
            if state.selectedSessionID == tabID {
                let fallbackID = hostID.flatMap { sessions(for: $0).last?.id }
                state.selectedSessionID = fallbackID
                let owner = workbenchState.windowControllers.first(where: { $0.state === state })
                let visibleWin = (owner?.window.isVisible == true) ? owner?.window : nil
                syncWorkbenchPresentedRemoteSession(
                    to: visibleWin != nil ? fallbackID : nil,
                    in: state,
                    activateIn: visibleWin,
                    focus: fallbackID != nil
                )
            }
        }
        notifyWorkspaceSessionsChanged()
    }

    func presentWorkbenchQuickLauncher(for nodeID: UUID? = nil, in controller: WorkbenchWindowController? = nil) {
        let wb = (controller ?? workbenchWindowController)?.state ?? workbenchState
        wb.quickLauncherNodeID = nodeID ?? wb.selectedNodeID
        wb.quickLauncherPresented = true
    }

    func presentWorkbenchAuditSheet(in controller: WorkbenchWindowController? = nil) {
        let wb = (controller ?? workbenchWindowController)?.state ?? workbenchState
        wb.auditSheetPresented = true
        guard !isDemo else { return }
        Task { @MainActor [weak self] in
            await self?.workbenchBrokerCoordinator.refreshAudit()
        }
    }
}
