import AppKit
import Foundation
import SSHMonCore

/// Result of pressing `⌘W` inside a `WorkbenchWindow`.
enum WorkbenchCloseOutcome: Equatable, Sendable {
    case closedSplitPane
    case closedSessionTab(UUID)
    case closedWindow
    case ignored
}

/// Single unified command router directing Menu Bar, `⌘O` Command Palette, Status Bar,
/// Jump Channels, MonitorDock, SFTP drawer, and Telemetry drawer into `WorkbenchWindow`
/// without spawning duplicate legacy `WorkspaceWindowController` windows.
@MainActor
struct WorkbenchCommandRouter {
    unowned let model: AppModel

    // MARK: - Window Resolution

    func resolveTargetWindow(
        preferred: WorkbenchWindowController? = nil,
        keyWindow: NSWindow? = nil
    ) -> WorkbenchWindowController? {
        if let preferred { return preferred }
        if let key = keyWindow ?? NSApp.keyWindow,
           let matched = model.workbenchWindow(for: key) {
            return matched
        }
        return model.workbenchWindowController
    }

    @discardableResult
    func ensureWindow(
        selecting nodeID: UUID? = nil,
        preferred: WorkbenchWindowController? = nil,
        inNewWindow: Bool = false,
        focus: Bool = true
    ) -> WorkbenchWindowController {
        if inNewWindow {
            return openNewWorkbenchWindow(selecting: nodeID, focus: focus)
        }
        if let target = resolveTargetWindow(preferred: preferred) {
            if let nodeID {
                applyNodeSelection(nodeID, in: target.state)
            }
            target.present(focus: focus)
            return target
        }
        return model.openPrimaryWorkbenchWindow(selecting: nodeID, focus: focus)
    }

    @discardableResult
    func openNewWorkbenchWindow(
        selecting nodeID: UUID? = nil,
        openShell: Bool = false,
        focus: Bool = true
    ) -> WorkbenchWindowController {
        let controller = model.createAdditionalWorkbenchWindow(selecting: nodeID, focus: focus)
        if openShell {
            openInstantShell(on: controller.state.selectedNodeID, in: controller)
        }
        return controller
    }

    // MARK: - Terminal & SFTP Routing

    @discardableResult
    func openTerminal(
        for hostID: UUID,
        in preferred: WorkbenchWindowController? = nil,
        inNewWindow: Bool = false,
        createNewTab: Bool = false,
        initialDirectory: String? = nil,
        focus: Bool = true
    ) -> WorkbenchWindowController? {
        guard !model.isUpdatingServers, !model.isShuttingDown else { return nil }
        if hostID == WorkbenchNodeItem.localMacNodeID {
            let controller = ensureWindow(selecting: hostID, preferred: preferred, inNewWindow: inNewWindow, focus: focus)
            let owned = model.workbenchState.botStore?.ownedSessionIDs ?? []
            let selectedStandaloneLocal: UUID? = {
                guard let selected = controller.state.selectedSessionID,
                      WorkbenchStageResolution.isStandaloneSession(selected, botOwnedSessionIDs: owned),
                      model.workbenchState.localSessions.contains(where: { $0.id == selected }) else {
                    return nil
                }
                return selected
            }()
            if createNewTab || model.latestStandaloneSessionID(for: hostID) == nil {
                openInstantShell(on: hostID, in: controller, directory: initialDirectory ?? "~")
            } else if let localID = selectedStandaloneLocal ?? model.latestStandaloneSessionID(for: hostID) {
                model.selectWorkbenchSession(nodeID: hostID, sessionID: localID, in: controller)
            }
            return controller
        }
        guard model.states[hostID] != nil else { return nil }
        model.strip?.closePreview()

        let session: SSHTerminalSession?
        if createNewTab {
            session = model.createAdditionalTerminalSession(for: hostID)
        } else {
            session = model.terminalSession(for: hostID)
        }
        guard let session else { return nil }
        if let dir = initialDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !dir.isEmpty, dir != "~" {
            session.queueInitialDirectory(dir)
        }

        let controller = ensureWindow(selecting: hostID, preferred: preferred, inNewWindow: inNewWindow, focus: false)
        controller.state.selectedBotID = nil
        controller.state.selectedNodeID = hostID
        controller.state.selectedSessionID = session.id
        controller.state.reconcileCompanionTab(isLocal: false)
        model.selectedID = hostID
        model.setActiveTerminalTab(session.id)
        controller.present(focus: focus)
        model.notifyWorkspaceSessionsChanged()
        return controller
    }

    @discardableResult
    func openSFTP(
        for hostID: UUID,
        in preferred: WorkbenchWindowController? = nil,
        inNewWindow: Bool = false,
        toggleIfAlreadyShowing: Bool = false,
        focus: Bool = true
    ) -> WorkbenchWindowController? {
        guard !model.isUpdatingServers, !model.isShuttingDown, model.states[hostID] != nil else { return nil }
        model.strip?.closePreview()

        if toggleIfAlreadyShowing, !inNewWindow,
           let existing = resolveTargetWindow(preferred: preferred),
           existing.window.isVisible,
           existing.state.selectedNodeID == hostID,
           existing.state.companionVisible,
           existing.state.companionTab == .files {
            existing.state.setCompanionVisible(false, windowWidth: existing.window.frame.width)
            model.syncWorkbenchPresentedSFTP(for: nil, in: existing.state)
            model.notifyWorkspaceSessionsChanged()
            return existing
        }

        let controller = ensureWindow(selecting: hostID, preferred: preferred, inNewWindow: inNewWindow, focus: false)
        controller.state.selectedBotID = nil
        controller.state.selectedNodeID = hostID
        controller.state.companionTab = .files
        controller.state.setCompanionVisible(true, windowWidth: controller.window.frame.width)
        model.selectedID = hostID
        controller.present(focus: focus)
        model.ensureWorkbenchSFTPSessionPresented(for: hostID, in: controller.state)
        model.notifyWorkspaceSessionsChanged()
        return controller
    }

    func runTerminalCommand(for hostID: UUID, command: String, execute: Bool = true) {
        guard let controller = openTerminal(for: hostID, focus: true),
              case .remote(let tabID, let paneID) = model.resolveWorkbenchStage(in: controller.state).terminal,
              let session = model.session(byTabID: tabID) else {
            return
        }
        let targetPane = session.splitContainer.session(for: paneID) ?? session.splitContainer.displaySession
        targetPane.sendShellCommand(command, execute: execute)
    }

    // MARK: - Instant Shell (`⌘T`), Quick Launcher (`⌥⌘T`), Same-CWD Tab (`⇧⌘T`)

    func openInstantShell(
        on nodeID: UUID? = nil,
        in preferred: WorkbenchWindowController? = nil,
        directory: String = "~"
    ) {
        let controller = resolveTargetWindow(preferred: preferred)
        let targetNodeID = nodeID
            ?? controller?.state.selectedNodeID
            ?? model.workbenchState.selectedNodeID
        let request = WorkbenchLaunchRequest(
            nodeID: targetNodeID,
            directory: directory,
            preset: .loginShell,
            customCommand: ""
        )
        model.launchWorkbenchSession(request, in: controller)
    }

    func openQuickLauncher(
        for nodeID: UUID? = nil,
        in preferred: WorkbenchWindowController? = nil
    ) {
        let controller = ensureWindow(preferred: preferred, focus: true)
        let resolvedNode = nodeID ?? controller.state.selectedNodeID
        model.presentWorkbenchQuickLauncher(for: resolvedNode, in: controller)
    }

    func openCreateBotSheet(
        for nodeID: UUID? = nil,
        directory: String? = nil,
        in preferred: WorkbenchWindowController? = nil
    ) {
        let controller = ensureWindow(preferred: preferred, focus: true)
        let resolvedNode = nodeID ?? controller.state.selectedNodeID
        model.presentCreateBotSheet(for: resolvedNode, directory: directory, in: controller)
    }

    func openTabInCurrentDirectory(
        in preferred: WorkbenchWindowController? = nil,
        fromSessionID: UUID? = nil
    ) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState

        if let sourceID = fromSessionID, let sourceRemote = model.session(byTabID: sourceID) {
            let dir = sourceRemote.currentWorkingDirectoryForNewTab ?? "~"
            _ = openTerminal(
                for: sourceRemote.server.id,
                in: controller,
                createNewTab: true,
                initialDirectory: dir,
                focus: true
            )
            return
        }

        switch model.resolveWorkbenchStage(in: state).terminal {
        case .local(let localID):
            let localDir = model.localPTYSession(for: localID)?.directory
                ?? model.workbenchState.localSessions.first(where: { $0.id == localID })?.directory
                ?? "~"
            openInstantShell(on: WorkbenchNodeItem.localMacNodeID, in: controller, directory: localDir)

        case .remote(let activeRemoteID, _):
            if let sourceRemote = model.session(byTabID: activeRemoteID) {
                let dir = sourceRemote.currentWorkingDirectoryForNewTab ?? "~"
                _ = openTerminal(
                    for: sourceRemote.server.id,
                    in: controller,
                    createNewTab: true,
                    initialDirectory: dir,
                    focus: true
                )
            } else {
                openInstantShell(on: state.selectedNodeID, in: controller)
            }

        case nil:
            openInstantShell(on: state.selectedNodeID, in: controller)
        }
    }

    // MARK: - Sidebar, Inspector & Contextual Tabs (`⌘\`, `⌥⌘]`, `⇧⌘E`, `⌃⌘S`, `⌥⌘1..4`)

    func toggleSidebar(in preferred: WorkbenchWindowController? = nil) {
        guard let controller = resolveTargetWindow(preferred: preferred) else {
            model.workbenchState.setSidebarVisible(!model.workbenchState.sidebarVisible)
            return
        }
        controller.state.setSidebarVisible(
            !controller.state.sidebarVisible,
            windowWidth: controller.window.frame.width
        )
    }

    func toggleInspector(in preferred: WorkbenchWindowController? = nil) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        let isLocal = (state.selectedNodeID == WorkbenchNodeItem.localMacNodeID)
        state.reconcileCompanionTab(isLocal: isLocal)
        state.setCompanionVisible(!state.companionVisible, windowWidth: controller?.window.frame.width)
    }

    /// Fixes `toggleMonitorCollapsed` bug: if inspector is open on a different tab (e.g. `.files`),
    /// switching to `.telemetry` keeps the drawer OPEN and activates `.telemetry`.
    func toggleInspectorTab(
        _ tab: WorkbenchCompanionTab,
        in preferred: WorkbenchWindowController? = nil
    ) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        let isLocal = (state.selectedNodeID == WorkbenchNodeItem.localMacNodeID)
        let allowed = WorkbenchCompanionTab.visibleTabs(isLocal: isLocal)
        guard allowed.contains(tab) else { return }
        if state.companionVisible && state.companionTab == tab {
            state.setCompanionVisible(false, windowWidth: controller?.window.frame.width)
            if tab == .files {
                model.syncWorkbenchPresentedSFTP(for: nil, in: state)
            }
        } else {
            state.companionTab = tab
            state.setCompanionVisible(true, windowWidth: controller?.window.frame.width)
            if tab == .files, !isLocal, model.states[state.selectedNodeID] != nil {
                model.ensureWorkbenchSFTPSessionPresented(for: state.selectedNodeID, in: state)
            } else if tab != .files {
                model.syncWorkbenchPresentedSFTP(for: nil, in: state)
            }
        }
        model.notifyWorkspaceSessionsChanged()
    }

    func selectInspectorTab(
        atShortcutDigit digit: Int,
        in preferred: WorkbenchWindowController? = nil
    ) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        let isLocal = (state.selectedNodeID == WorkbenchNodeItem.localMacNodeID)
        guard let target = WorkbenchCompanionTab.tab(forShortcutDigit: digit, isLocal: isLocal) else { return }
        state.companionTab = target
        state.setCompanionVisible(true, windowWidth: controller?.window.frame.width)
        if target == .files, !isLocal, model.states[state.selectedNodeID] != nil {
            model.ensureWorkbenchSFTPSessionPresented(for: state.selectedNodeID, in: state)
        } else {
            model.syncWorkbenchPresentedSFTP(for: nil, in: state)
        }
        model.notifyWorkspaceSessionsChanged()
    }

    // MARK: - Session Switching (`⇧⌘[`, `⇧⌘]`, `⌘1..9`) & Smart `⌘W`

    func orderedSessions(for state: WorkbenchState) -> [WorkbenchSidebarSessionEntry] {
        WorkbenchSidebarOrdering.sortedSessions(
            from: model.workbenchNodes,
            excludingSessionIDs: model.workbenchBotStore.ownedSessionIDs,
            mode: state.sessionSortMode
        )
    }

    func stepActiveSession(by delta: Int, in preferred: WorkbenchWindowController? = nil) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        let entries = orderedSessions(for: state)
        guard entries.count > 1 else { return }
        let currentID = currentActiveSessionID(in: state)
        let currentIdx = currentID.flatMap { id in entries.firstIndex(where: { $0.id == id }) } ?? 0
        let nextIdx = (currentIdx + delta % entries.count + entries.count) % entries.count
        let target = entries[nextIdx]
        model.selectWorkbenchSession(nodeID: target.node.id, sessionID: target.id, in: controller)
    }

    func selectSession(atShortcutIndex oneBased: Int, in preferred: WorkbenchWindowController? = nil) {
        guard (1...9).contains(oneBased) else { return }
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        let entries = orderedSessions(for: state)
        guard !entries.isEmpty else { return }
        let targetIdx = oneBased == 9 ? (entries.count - 1) : (oneBased - 1)
        guard entries.indices.contains(targetIdx) else { return }
        let target = entries[targetIdx]
        model.selectWorkbenchSession(nodeID: target.node.id, sessionID: target.id, in: controller)
    }

    func currentActiveSessionID(in state: WorkbenchState) -> UUID? {
        model.resolveWorkbenchStage(in: state).displayedTabID
    }

    func hasActiveSessionToClose(in state: WorkbenchState) -> Bool {
        model.resolveWorkbenchStage(in: state).terminal != nil
    }

    /// Closes the focused split pane (if split), else the active terminal tab **first** — even when
    /// the sidebar or topbar owns first responder — and closes the window ONLY when 0 active tabs remain.
    @discardableResult
    func closeActiveTabOrWindow(
        in controller: WorkbenchWindowController,
        sender: Any? = nil
    ) -> WorkbenchCloseOutcome {
        switch model.resolveWorkbenchStage(in: controller.state).terminal {
        case .local(let localID):
            model.requestCloseLocalPTYSession(localID, in: controller)
            return .closedSessionTab(localID)

        case .remote(let remoteID, let paneID):
            if let remote = model.session(byTabID: remoteID) {
                if remote.splitContainer.hasSplits {
                    remote.requestCloseSplitPane(paneID, in: controller.window)
                    return .closedSplitPane
                }
                model.requestCloseWorkbenchRemoteTab(remoteID, in: controller)
                return .closedSessionTab(remoteID)
            }
            controller.window.performClose(sender)
            return .closedWindow

        case nil:
            controller.window.performClose(sender)
            return .closedWindow
        }
    }

    // MARK: - Split & Focus Helpers (`⌘D`, `⇧⌘D`, `⌥⌘I`, `⌥⌘←`, `⌥⌘→`)

    func splitActiveRemotePane(axis: TerminalSplitTree.Axis, in preferred: WorkbenchWindowController? = nil) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        guard case .remote(let remoteID, let paneID) = model.resolveWorkbenchStage(in: state).terminal,
              let remote = model.session(byTabID: remoteID),
              remote.splitContainer.canSplit else { return }
        _ = remote.splitContainer.split(axis: axis, from: paneID)
    }

    func toggleBroadcastInput(in preferred: WorkbenchWindowController? = nil) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        guard let remoteID = model.resolveWorkbenchStage(in: state).remoteTabID,
              let remote = model.session(byTabID: remoteID),
              remote.splitContainer.hasSplits else { return }
        remote.splitContainer.toggleBroadcastInput()
    }

    func focusAdjacentPane(delta: Int, in preferred: WorkbenchWindowController? = nil) {
        let controller = resolveTargetWindow(preferred: preferred)
        let state = controller?.state ?? model.workbenchState
        guard let remoteID = model.resolveWorkbenchStage(in: state).remoteTabID,
              let remote = model.session(byTabID: remoteID),
              remote.splitContainer.hasSplits else { return }
        if delta < 0 {
            remote.splitContainer.focusPreviousPane()
        } else {
            remote.splitContainer.focusNextPane()
        }
    }

    // MARK: - Internal Helpers

    private func applyNodeSelection(_ nodeID: UUID, in state: WorkbenchState) {
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            let switched = (state.selectedNodeID != nodeID)
            state.selectedNodeID = nodeID
            state.reconcileCompanionTab(isLocal: true)
            if switched {
                state.selectedSessionID = model.latestStandaloneSessionID(for: nodeID)
            }
        } else if model.states[nodeID] != nil {
            let switched = (state.selectedNodeID != nodeID)
            state.selectedNodeID = nodeID
            state.reconcileCompanionTab(isLocal: false)
            model.selectedID = nodeID
            if switched {
                state.selectedSessionID = model.latestStandaloneSessionID(for: nodeID)
            }
        }
    }
}
