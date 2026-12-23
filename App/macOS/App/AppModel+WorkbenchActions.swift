import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Window Lifecycle & Multi-Window Registry

    func makeWorkbenchWindow() -> WorkbenchWindowController {
        let offset = CGFloat(workbenchWindows.count % 6) * 26
        let controller = WorkbenchWindowController(model: self, cascadeOffset: offset)
        workbenchWindows.append(controller)
        return controller
    }

    func unregisterWorkbenchWindow(_ controller: WorkbenchWindowController) {
        workbenchWindows.removeAll { $0 === controller }
    }

    @discardableResult
    func createAdditionalWorkbenchWindow(selecting hostID: UUID? = nil, focus: Bool = true) -> WorkbenchWindowController {
        let source = workbenchWindow(for: NSApp.keyWindow)
        let controller = makeWorkbenchWindow()
        let wb = controller.state
        if let source { wb.sessionSortMode = source.state.sessionSortMode }
        let node = hostID ?? source?.state.selectedNodeID ?? WorkbenchNodeItem.localMacNodeID
        workbenchRouter.applyNodeSelection(node, in: wb)
        controller.present(focus: focus)
        return controller
    }

    // MARK: - Session Presentation Tracking

    func isSessionPresentedOutsideWorkbench(
        _ sessionID: UUID,
        excluding excludedController: WorkbenchWindowController? = nil
    ) -> Bool {
        isSessionPresentedElsewhere(sessionID, excludingWorkbench: excludedController)
    }

    func isSessionPresentedElsewhere(
        _ sessionID: UUID,
        excludingWorkbench excludedWorkbench: WorkbenchWindowController? = nil,
        excludingWorkspace excludedWorkspace: WorkspaceWindowController? = nil
    ) -> Bool {
        if workbenchWindows.contains(where: { controller in
            guard controller !== excludedWorkbench && controller.isOpenInDock else { return false }
            if controller.state.presentedRemoteSessionID == sessionID
                || resolveWorkbenchStage(in: controller.state).displayedTabID == sessionID {
                return true
            }
            if let remote = session(byTabID: sessionID),
               remote.splitContainer.panes.contains(where: { $0.terminal.window === controller.window }) {
                return true
            }
            if let tab = workbenchApp.localTab(containing: sessionID),
               tab.panes.contains(where: { $0.terminal.window === controller.window }) {
                return true
            }
            return false
        }) {
            return true
        }
        if workspaceWindows.contains(where: {
            $0 !== excludedWorkspace && $0.isOpenInDock && $0.terminalSession?.id == sessionID
        }) {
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
        if workbenchWindows.contains(where: {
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
        in state: WorkbenchState,
        activateIn window: NSWindow? = nil,
        focus: Bool = false
    ) {
        let owner = workbenchWindow(for: state)
        let previousID = state.presentedRemoteSessionID
        var changed = (previousID != nextSessionID)
        if let previousID, previousID != nextSessionID,
           let previous = session(byTabID: previousID),
           !isSessionPresentedOutsideWorkbench(previousID, excluding: owner) {
            previous.isPresented = false
            previous.inputFocused = false
            previous.splitContainer.syncInputFocus(windowIsKey: false)
        }
        state.presentedRemoteSessionID = nextSessionID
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

    func syncWorkbenchPresentedSFTP(for nextHostID: UUID?, in state: WorkbenchState) {
        let owner = workbenchWindow(for: state)
        let previousHostID = state.presentedSFTPHostID
        if let previousHostID, previousHostID != nextHostID,
           let previous = existingSFTPSession(for: previousHostID),
           !isSFTPPresentedOutsideWorkbench(hostID: previousHostID, excluding: owner) {
            previous.isPresented = false
        }
        state.presentedSFTPHostID = nextHostID
        if let nextHostID, let next = existingSFTPSession(for: nextHostID) {
            next.isPresented = true
        }
    }

    /// Safe post-render entry point (invoked from `.task`) to lazily create & activate SFTP in the inspector.
    func ensureWorkbenchSFTPSessionPresented(for hostID: UUID, in state: WorkbenchState) {
        guard states[hostID] != nil, let sftp = sftpSession(for: hostID) else {
            syncWorkbenchPresentedSFTP(for: nil, in: state)
            return
        }
        syncWorkbenchPresentedSFTP(for: hostID, in: state)
        sftp.activate()
    }

    // MARK: - Node & Session Selection

    /// Single-click Node behavior (ZERO "choose terminal vs AI" gate):
    /// switches directly to the node's latest standalone terminal, OR immediately creates & connects
    /// a pure terminal `Session` when `connectIfEmpty == true`.
    func selectWorkbenchNode(
        _ nodeID: UUID,
        in controller: WorkbenchWindowController? = nil,
        connectIfEmpty: Bool = true
    ) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let visibleWin = resolvedController.window.isVisible ? resolvedController.window : nil

        wb.selectedBotID = nil
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.reconcileCompanionTab(isLocal: true)
            if let latestLocalID = latestStandaloneSessionID(for: nodeID) {
                wb.selectedSessionID = latestLocalID
                syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
                syncWorkbenchPresentedSFTP(for: nil, in: wb)
                workbenchApp.localTabs[latestLocalID]?.displaySession.focus(in: visibleWin)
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
        resolvedController.updateWindowTitle()
        refreshDetailVisibility()
    }

    func selectWorkbenchSession(nodeID: UUID, sessionID: UUID, in controller: WorkbenchWindowController? = nil) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let visibleWin = resolvedController.window.isVisible ? resolvedController.window : nil

        // Selecting a Bot-owned session focuses that Bot; selecting a standalone session enters pure terminal mode.
        if let owningBot = workbenchBotStore.bot(owningSession: sessionID) {
            wb.selectedSessionID = sessionID
            selectWorkbenchBot(owningBot.id, in: resolvedController)
            return
        }
        wb.selectedBotID = nil
        wb.selectedNodeID = nodeID
        wb.expandedNodeIDs.insert(nodeID)
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            wb.reconcileCompanionTab(isLocal: true)
            let tab = workbenchApp.localTab(containing: sessionID)
            let tabID = tab?.primarySessionID ?? sessionID
            wb.selectedSessionID = tabID
            syncWorkbenchPresentedRemoteSession(to: nil, in: wb)
            syncWorkbenchPresentedSFTP(for: nil, in: wb)
            if let idx = workbenchApp.localSessions.firstIndex(where: { $0.id == tabID }) {
                workbenchApp.localSessions[idx].hasCompletedUnreadTask = false
            }
            if sessionID != tabID { tab?.focus(sessionID, makeFirstResponder: false) }
            tab?.displaySession.focus(in: visibleWin)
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
        resolvedController.updateWindowTitle()
        refreshDetailVisibility()
    }

    // MARK: - Closing Sessions

    func requestCloseWorkbenchRemoteTab(_ tabID: UUID, in controller: WorkbenchWindowController? = nil) {
        let window = controller?.window ?? session(byTabID: tabID)?.terminal.window ?? NSApp.keyWindow
        requestCloseRemoteTab(tabID, in: window)
    }

    func presentWorkbenchQuickLauncher(for nodeID: UUID? = nil, in controller: WorkbenchWindowController? = nil) {
        let wb = (controller ?? workbenchRouter.ensureWindow()).state
        wb.quickLauncherNodeID = nodeID ?? wb.selectedNodeID
        wb.quickLauncherPresented = true
    }

    func presentWorkbenchAuditSheet(in controller: WorkbenchWindowController? = nil) {
        let wb = (controller ?? workbenchRouter.ensureWindow()).state
        wb.auditSheetPresented = true
        guard !isDemo else { return }
        Task { @MainActor [weak self] in
            await self?.workbenchBrokerCoordinator.refreshAudit()
        }
    }
}
