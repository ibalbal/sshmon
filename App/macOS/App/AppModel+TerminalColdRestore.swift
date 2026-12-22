import AppKit
import Foundation
import OSLog
import SSHMonCore

private let coldRestoreAppLogger = Logger(subsystem: "com.airtty.sshmon", category: "AppModelColdRestore")

extension AppModel {
    // MARK: - Verified Account Activation, Multi-Window Cold Restore & Atomic Revocation

    /// Single trigger point invoked strictly by `observeMeshStatus()` on a verified-account
    /// activation transition (`nil -> account` or `accountA -> accountB`). Runs at most once per activation.
    func activateVerifiedAccount(accountID: String, login: CheckpointLogin) {
        guard !isDemo, !isShuttingDown else { return }
        coldRestoreTask?.cancel()
        coldRestoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSilentColdRestore(expectedAccountID: accountID, login: login)
        }
    }

    private func performSilentColdRestore(expectedAccountID: String, login: CheckpointLogin) async {
        guard !Task.isCancelled, !isDemo, !isShuttingDown,
              trustedIdentityProvider.activeAccountID == expectedAccountID,
              trustedIdentityProvider.activeLogin == login else {
            return
        }

        let knownServerIDs = Set(servers.map(\.id))
        var peerNodeByServer: [UUID: String] = [:]
        for server in servers where server.isPeerSelfHost {
            if let peerID = server.peerNodeID, !peerID.isEmpty {
                peerNodeByServer[server.id] = peerID
            }
        }
        guard let plan = await coldRestoreCoordinator.buildRestorePlan(
            knownServerIDs: knownServerIDs,
            peerNodeIDByServerID: peerNodeByServer
        ), !plan.isEmpty else {
            return
        }
        guard !Task.isCancelled, !isShuttingDown,
              trustedIdentityProvider.activeAccountID == plan.accountID,
              trustedIdentityProvider.activeLogin == login else {
            return
        }

        // 1. Restore App-level shared Workbench tabs first.
        for tabPlan in plan.workbenchTabs {
            if tabPlan.isLocal {
                restoreLocalTab(tabPlan, into: workbenchState)
            } else {
                _ = restoreRemoteTab(tabPlan, isSelectedInWindow: tabPlan.isForeground)
            }
        }

        // 2. Rebuild each window and apply its saved frame & selection (nil if missing).
        var restoredPrimaryWorkbench = false
        for windowPlan in plan.windows {
            switch windowPlan.kind {
            case .workbench:
                if !restoredPrimaryWorkbench {
                    restoredPrimaryWorkbench = true
                    restorePrimaryWorkbenchWindow(from: windowPlan)
                } else {
                    restoreSecondaryWorkbenchWindow(from: windowPlan)
                }

            case .workspace:
                var restoredWorkspaceTabs: [SSHTerminalSession] = []
                for tabPlan in windowPlan.tabs where !tabPlan.isLocal {
                    if let restored = restoreRemoteTab(tabPlan, isSelectedInWindow: tabPlan.isForeground) {
                        restoredWorkspaceTabs.append(restored)
                    }
                }
                if !restoredWorkspaceTabs.isEmpty {
                    restoreWorkspaceWindow(from: windowPlan, tabs: restoredWorkspaceTabs)
                }
            }
        }
        notifyWorkspaceSessionsChanged()
    }

    private func restorePrimaryWorkbenchWindow(from windowPlan: MacColdRestorePlan.WindowPlan) {
        let wb = workbenchState
        wb.loadPersistedLayoutIfNeeded(from: defaults, isDemo: isDemo)
        let resolvedNodeID = resolveWorkbenchNodeID(from: windowPlan)
        let resolvedTabID = existingRestoredWorkbenchTabID(windowPlan.selectedTabID)
        wb.selectedBotID = nil
        wb.selectedNodeID = resolvedNodeID
        wb.expandedNodeIDs.insert(resolvedNodeID)
        wb.reconcileCompanionTab(isLocal: resolvedNodeID == WorkbenchNodeItem.localMacNodeID)
        wb.selectedSessionID = resolvedTabID
        if resolvedNodeID != WorkbenchNodeItem.localMacNodeID, states[resolvedNodeID] != nil {
            selectedID = resolvedNodeID
        }
        let controller: WorkbenchWindowController
        if let existing = wb.windowControllers.first(where: \.isPrimaryWindow) ?? wb.windowController {
            controller = existing
        } else {
            let created = WorkbenchWindowController(model: self, state: wb)
            registerWorkbenchWindow(created)
            controller = created
        }
        Self.applyRestoredFrame(windowPlan.frameString, to: controller.window)
        controller.present(focus: false)
    }

    private func restoreSecondaryWorkbenchWindow(from windowPlan: MacColdRestorePlan.WindowPlan) {
        let wb = workbenchState
        let windowState = WorkbenchState()
        windowState.loadPersistedLayoutIfNeeded(from: defaults, isDemo: isDemo)
        windowState.sessionSortMode = wb.sessionSortMode
        let resolvedNodeID = resolveWorkbenchNodeID(from: windowPlan)
        let resolvedTabID = existingRestoredWorkbenchTabID(windowPlan.selectedTabID)
        windowState.selectedBotID = nil
        windowState.selectedNodeID = resolvedNodeID
        windowState.expandedNodeIDs.insert(resolvedNodeID)
        windowState.reconcileCompanionTab(isLocal: resolvedNodeID == WorkbenchNodeItem.localMacNodeID)
        windowState.selectedSessionID = resolvedTabID

        let offset = CGFloat(wb.windowControllers.count % 6) * 26
        let created = WorkbenchWindowController(model: self, state: windowState, cascadeOffset: offset)
        Self.applyRestoredFrame(windowPlan.frameString, to: created.window)
        registerWorkbenchWindow(created)
        created.present(focus: false)
    }

    private func existingRestoredWorkbenchTabID(_ tabID: UUID?) -> UUID? {
        guard let tabID else { return nil }
        if workbenchState.localPTYSessions[tabID] != nil || session(byTabID: tabID) != nil {
            return tabID
        }
        return nil
    }

    private func restoreWorkspaceWindow(
        from windowPlan: MacColdRestorePlan.WindowPlan,
        tabs: [SSHTerminalSession]
    ) {
        let selectedTab = tabs.first(where: { $0.id == windowPlan.selectedTabID }) ?? tabs[0]
        let offset = CGFloat(workspaceWindows.count % 6) * 28
        let controller = WorkspaceWindowController(model: self, initialHostID: selectedTab.server.id, cascadeOffset: offset)
        registerWorkspaceWindow(controller)
        Self.applyRestoredFrame(windowPlan.frameString, to: controller.window)
        controller.restoreRestoredTabs(tabs, selectedTab: selectedTab)
    }

    private func resolveWorkbenchNodeID(from windowPlan: MacColdRestorePlan.WindowPlan) -> UUID {
        if let selectedNode = windowPlan.selectedNodeID,
           selectedNode == WorkbenchNodeItem.localMacNodeID || states[selectedNode] != nil {
            return selectedNode
        }
        if let selectedTabID = windowPlan.selectedTabID {
            if workbenchState.localPTYSessions[selectedTabID] != nil {
                return WorkbenchNodeItem.localMacNodeID
            }
            if let remote = session(byTabID: selectedTabID) {
                return remote.server.id
            }
        }
        return WorkbenchNodeItem.localMacNodeID
    }

    static func applyRestoredFrame(_ frameString: String?, to window: NSWindow) {
        guard let frameString, !frameString.isEmpty else { return }
        let parsed = NSRectFromString(frameString)
        guard parsed.width >= window.minSize.width,
              parsed.height >= window.minSize.height else {
            return
        }
        let visibleFrames = MonitorScreenGeometry.visibleFrames
        let resolved = visibleFrames.isEmpty
            ? parsed
            : PanelLayout.reachableFrame(parsed, visibleFrames: visibleFrames)
        window.setFrame(resolved, display: false)
    }

    private func restoreLocalTab(_ tabPlan: MacColdRestorePlan.TabPlan, into wb: WorkbenchState) {
        guard let leaf = tabPlan.leaves.first, wb.localPTYSessions[leaf.sessionID] == nil else { return }
        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: leaf.localDirectory ?? "~",
            preset: .loginShell,
            customCommand: ""
        )
        let session = LocalPTYSession(
            id: leaf.sessionID,
            request: request,
            isDemo: false,
            isDark: resolvedWorkbenchIsDark,
            defaults: defaults,
            appearanceStore: terminalAppearanceStore,
            connectionService: connectionService,
            localPTYLauncher: resolveLocalPTYLauncher(),
            checkpoints: terminalCheckpointStore,
            checkpointing: trustedIdentityProvider.localCheckpointContext(),
            isDirectDaemon: !meshController.usesInProcessEngine
        )
        wireLocalPTYSessionCallbacks(session)
        wb.localPTYSessions[session.id] = session
        wb.localSessions.append(session.toSessionItem())
        if let ptyID = leaf.ptySessionID {
            let offset: UInt64 = {
                if case .restore(let r) = leaf.openIntent { return r.resumeOffset }
                return 0
            }()
            session.attachExisting(
                ptySessionID: ptyID,
                resumeOffset: offset,
                labels: [:],
                checkpointRead: leaf.checkpointRead,
                restorationMode: leaf.restorationMode
            )
        } else if let read = leaf.checkpointRead {
            session.attachExisting(
                ptySessionID: "",
                resumeOffset: 0,
                labels: [:],
                checkpointRead: read,
                restorationMode: .historyOnly
            )
        }
        wb.localPTYRevision &+= 1
    }

    @discardableResult
    private func restoreRemoteTab(
        _ tabPlan: MacColdRestorePlan.TabPlan,
        isSelectedInWindow: Bool
    ) -> SSHTerminalSession? {
        if let existing = session(byTabID: tabPlan.tabID) {
            return existing
        }
        guard let primaryLeaf = tabPlan.leaves.first(where: { $0.sessionID == tabPlan.tabID }) ?? tabPlan.leaves.first,
              let primary = makeRestoredRemoteSession(for: primaryLeaf) else {
            return nil
        }
        if tabPlan.leaves.count > 1 {
            var companions: [SSHTerminalSession] = []
            for leaf in tabPlan.leaves where leaf.sessionID != primary.id {
                guard let targetServer = states[leaf.serverID]?.server else { continue }
                let companion = primary.makeCompanionSplitSession(
                    for: targetServer,
                    paneSlot: leaf.splitPaneSlot,
                    explicitID: leaf.sessionID
                )
                companions.append(companion)
            }
            primary.splitContainer.restoreSplitLayout(tree: tabPlan.splitTree, companions: companions)
            for leaf in tabPlan.leaves where leaf.sessionID != primary.id {
                if let companion = primary.splitContainer.session(for: leaf.sessionID) {
                    companion.startRestored(
                        read: leaf.checkpointRead,
                        intent: leaf.openIntent,
                        restorationMode: leaf.restorationMode
                    )
                }
            }
        }
        primary.startRestored(
            read: primaryLeaf.checkpointRead,
            intent: primaryLeaf.openIntent,
            restorationMode: primaryLeaf.restorationMode
        )
        if isSelectedInWindow {
            activeTerminalByHost[primary.server.id] = primary.id
        }
        return primary
    }

    private func makeRestoredRemoteSession(for leaf: MacColdRestorePlan.LeafPlan) -> SSHTerminalSession? {
        guard states[leaf.serverID] != nil else { return nil }
        return makeTerminalSession(for: leaf.serverID, explicitID: leaf.sessionID, instanceNumber: leaf.instanceNumber)
    }

    /// Persists the current account's v2 layout manifest (zero terminal text or secrets):
    /// - App-level `workbenchTabs` holds the shared Workbench session list (not owned by any window).
    /// - Every open Workbench window (primary and secondary identically) stores only identity, frame, and selection.
    /// - Every Workspace window stores its own `openTabs`.
    func persistWorkspaceLayoutManifest() {
        guard !isDemo, !isShuttingDown, let accountID = trustedIdentityProvider.activeAccountID else { return }

        let wb = workbenchState
        let workspaceOwnedTabIDs = Set(workspaceWindows.flatMap { $0.openTabs.map(\.id) })

        var workbenchTabs: [MacWorkspaceLayoutManifest.TabRecord] = []
        for local in wb.localSessions {
            guard let live = wb.localPTYSessions[local.id], !live.isDemo else { continue }
            let leaf = MacWorkspaceLayoutManifest.LeafRecord(
                sessionID: live.id,
                serverID: WorkbenchNodeItem.localMacNodeID,
                isLocal: true,
                ptySessionID: live.hostedPTYSessionID,
                localDirectory: live.workingDirectory
            )
            workbenchTabs.append(MacWorkspaceLayoutManifest.TabRecord(
                tabID: live.id,
                serverID: WorkbenchNodeItem.localMacNodeID,
                isLocal: true,
                splitTree: TerminalSplitTree(leaf: live.id),
                leaves: [leaf]
            ))
        }
        for term in terminalSessions where !term.isDemo && !workspaceOwnedTabIDs.contains(term.id) {
            workbenchTabs.append(makeTabRecord(for: term))
        }

        var windowRecords: [MacWorkspaceLayoutManifest.WindowRecord] = []
        for controller in wb.windowControllers {
            let winState = controller.state
            let selectedID = resolvedSelectedWorkbenchTabID(in: winState, excluding: workspaceOwnedTabIDs)
            windowRecords.append(.workbench(
                windowID: controller.id,
                frameString: NSStringFromRect(controller.window.frame),
                selectedNodeID: winState.selectedNodeID,
                selectedTabID: selectedID
            ))
        }

        for ws in workspaceWindows {
            let tabs = ws.openTabs.filter { !$0.isDemo }.map(makeTabRecord(for:))
            guard !tabs.isEmpty else { continue }
            windowRecords.append(.workspace(
                windowID: ws.id,
                frameString: NSStringFromRect(ws.window.frame),
                selectedNodeID: ws.currentHostID,
                selectedTabID: ws.terminalSession?.id ?? tabs.first?.tabID,
                tabs: tabs
            ))
        }

        let manifest = MacWorkspaceLayoutManifest(workbenchTabs: workbenchTabs, windows: windowRecords)
        do {
            try workspaceLayoutStore.save(manifest, forAccountID: accountID)
        } catch {
            coldRestoreAppLogger.error("Failed to persist workspace layout manifest: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Cold-restore persistence inspects session registries directly (independent of stage resolution
    /// or stage visibility) so layout manifests always preserve valid selections across all windows.
    private func resolvedSelectedWorkbenchTabID(
        in state: WorkbenchState,
        excluding excludedTabIDs: Set<UUID>
    ) -> UUID? {
        guard let selected = state.selectedSessionID else { return nil }
        if state.selectedNodeID == WorkbenchNodeItem.localMacNodeID {
            return workbenchState.localSessions.contains(where: { $0.id == selected }) ? selected : nil
        }
        guard states[state.selectedNodeID] != nil,
              let match = terminalSessions.first(where: { $0.id == selected || $0.splitContainer.contains(selected) }),
              match.server.id == state.selectedNodeID || match.splitContainer.allServerIDs.contains(state.selectedNodeID),
              !excludedTabIDs.contains(match.id) else {
            return nil
        }
        return match.id
    }

    private func makeTabRecord(for session: SSHTerminalSession) -> MacWorkspaceLayoutManifest.TabRecord {
        let leaves = session.splitContainer.panes.map { pane in
            MacWorkspaceLayoutManifest.LeafRecord(
                sessionID: pane.id,
                serverID: pane.server.id,
                isLocal: pane.server.id == WorkbenchNodeItem.localMacNodeID,
                ptySessionID: pane.hostedPTYSessionID,
                localDirectory: pane.ownWorkingDirectoryForNewTab,
                instanceNumber: pane.instanceNumber,
                splitPaneSlot: pane.splitPaneSlot
            )
        }
        return MacWorkspaceLayoutManifest.TabRecord(
            tabID: session.id,
            serverID: session.server.id,
            isLocal: session.server.id == WorkbenchNodeItem.localMacNodeID,
            splitTree: session.splitContainer.splitTree,
            leaves: leaves
        )
    }

    /// Synchronously unbinds & seals every remote and local terminal surface and clears UI registries
    /// so old account titles/directories/snapshots can never reappear across an async hop.
    func sealAndClearRevokedAccountSessionsSynchronously() {
        coldRestoreTask?.cancel()
        coldRestoreTask = nil
        let remoteTabs = terminalSessions
        for tab in remoteTabs {
            for pane in tab.splitContainer.panes {
                pane.revokeRenderAccessAndUnbind()
            }
            tab.revokeRenderAccessAndUnbind()
        }
        let localSessions = Array(workbenchState.localPTYSessions.values)
        for local in localSessions {
            local.revokeRenderAccessAndUnbind()
        }

        for ws in workspaceWindows {
            ws.detachOwnedSessions()
        }
        terminalSessions.removeAll()
        activeTerminalByHost.removeAll()
        workbenchState.localPTYSessions.removeAll()
        workbenchState.localSessions.removeAll()
        workbenchState.selectedSessionID = nil
        workbenchState.presentedRemoteSessionID = nil
        for wb in workbenchState.windowControllers {
            wb.state.selectedSessionID = nil
            wb.state.presentedRemoteSessionID = nil
        }
        workbenchState.localPTYRevision &+= 1
        notifyWorkspaceSessionsChanged()
    }

    /// Removes all persisted checkpoints and layout manifest for a revoked account login.
    func purgeRevokedAccountStorage(
        login: CheckpointLogin,
        accountID: String
    ) async {
        do {
            try await terminalCheckpointStore.removeAll(for: login)
        } catch {
            coldRestoreAppLogger.error("Failed to remove checkpoints on account revocation: \(error.localizedDescription, privacy: .public)")
        }
        workspaceLayoutStore.removeLayout(forAccountID: accountID)
    }

    /// Atomic logout / account-switch revocation (`P2-05C.plan.md` §2.2(4)).
    func revokeAccountCheckpointsAndSessions(
        login: CheckpointLogin,
        accountID: String
    ) async {
        sealAndClearRevokedAccountSessionsSynchronously()
        await purgeRevokedAccountStorage(login: login, accountID: accountID)
    }
}
