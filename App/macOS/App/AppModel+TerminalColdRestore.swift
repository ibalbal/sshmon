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
                restoreLocalTab(tabPlan)
            } else {
                _ = restoreRemoteTab(tabPlan, isSelectedInWindow: tabPlan.isForeground)
            }
        }

        // 2. Rebuild each window and apply its saved frame & selection (nil if missing).
        var existingWindows = workbenchWindows.makeIterator()
        for windowPlan in plan.windows {
            switch windowPlan.kind {
            case .workbench:
                let controller = existingWindows.next() ?? makeWorkbenchWindow()
                restoreWorkbenchWindow(controller, from: windowPlan)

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
        if let front = plan.windows.first {
            let node = resolveWorkbenchNodeID(from: front)
            selectedID = states[node] == nil ? nil : node
        }
        notifyWorkspaceSessionsChanged()
    }

    private func restoreWorkbenchWindow(_ controller: WorkbenchWindowController, from windowPlan: MacColdRestorePlan.WindowPlan) {
        let wb = controller.state
        let resolvedNodeID = resolveWorkbenchNodeID(from: windowPlan)
        let resolvedTabID = existingRestoredWorkbenchTabID(windowPlan.selectedTabID)
        wb.selectedBotID = nil
        wb.selectedNodeID = resolvedNodeID
        wb.expandedNodeIDs.insert(resolvedNodeID)
        wb.reconcileCompanionTab(isLocal: resolvedNodeID == WorkbenchNodeItem.localMacNodeID)
        wb.selectedSessionID = resolvedTabID
        Self.applyRestoredFrame(windowPlan.frameString, to: controller.window)
        controller.present(focus: false)
    }

    private func existingRestoredWorkbenchTabID(_ tabID: TerminalTabID?) -> TerminalTabID? {
        guard let tabID, workbenchApp.localTabs[tabID] != nil || session(byTabID: tabID) != nil else { return nil }
        return tabID
    }

    private func restoreWorkspaceWindow(
        from windowPlan: MacColdRestorePlan.WindowPlan,
        tabs: [SSHTerminalSession]
    ) {
        let selectedTab = tabs.first(where: { $0.tabID == windowPlan.selectedTabID }) ?? tabs[0]
        let offset = CGFloat(workspaceWindows.count % 6) * 28
        let controller = WorkspaceWindowController(model: self, initialHostID: selectedTab.server.id, cascadeOffset: offset)
        registerWorkspaceWindow(controller)
        Self.applyRestoredFrame(windowPlan.frameString, to: controller.window)
        controller.restoreRestoredTabs(tabs, selectedTab: selectedTab)
    }

    /// The selected tab decides the node: a persisted node no pane of that tab lives on
    /// any more (its first leaf was lost) gives way to the host now holding the tab.
    private func resolveWorkbenchNodeID(from windowPlan: MacColdRestorePlan.WindowPlan) -> UUID {
        if let selectedTabID = windowPlan.selectedTabID {
            if workbenchApp.localTabs[selectedTabID] != nil {
                return WorkbenchNodeItem.localMacNodeID
            }
            if let remote = session(byTabID: selectedTabID) {
                if let node = windowPlan.selectedNodeID, remote.splitContainer.allServerIDs.contains(node) {
                    return node
                }
                return remote.server.id
            }
        }
        if let selectedNode = windowPlan.selectedNodeID,
           selectedNode == WorkbenchNodeItem.localMacNodeID || states[selectedNode] != nil {
            return selectedNode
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

    /// Rebuilds the tab under its persisted identity.
    func restoreLocalTab(_ plan: MacColdRestorePlan.TabPlan) {
        guard let first = plan.leaves.first, workbenchApp.localTabs[plan.tabID] == nil,
              plan.leaves.allSatisfy({ $0.isLocal && workbenchApp.localPTYSessions[$0.sessionID] == nil }) else { return }
        registerLocalPTYSession(restoredLocalPane(first, trigger: .selection), as: plan.tabID)
        let others = plan.leaves.dropFirst().map { restoredLocalPane($0, trigger: .selection) }
        workbenchApp.localTabs[plan.tabID]?.restoreSplitLayout(tree: plan.splitTree, companions: others)
        refreshLocalTab(plan.tabID)
    }

    /// Reopens one archived pane as a new tab and returns that tab, or nil when the pane is already open.
    @discardableResult
    func restoreLocalLeaf(_ leaf: MacColdRestorePlan.LeafPlan, trigger: MacAttachmentTrigger) -> TerminalTabID? {
        guard workbenchApp.localPTYSessions[leaf.sessionID] == nil else { return nil }
        let tabID = TerminalTabID()
        registerLocalPTYSession(restoredLocalPane(leaf, trigger: trigger), as: tabID)
        return tabID
    }

    private func restoredLocalPane(_ leaf: MacColdRestorePlan.LeafPlan, trigger: MacAttachmentTrigger) -> LocalPTYSession {
        let session = makeLocalPane(
            .init(nodeID: WorkbenchNodeItem.localMacNodeID,
                  directory: leaf.localDirectory ?? "~", preset: .loginShell, customCommand: ""),
            id: leaf.sessionID,
            isSharedGuestSession: leaf.isSharedGuestSession
        )
        let effectiveRead = leaf.isSharedGuestSession ? nil : leaf.checkpointRead
        let plan = MacPaneRestore(read: effectiveRead, intent: leaf.openIntent, mode: leaf.restorationMode, trigger: trigger)
        session.attachmentTrigger = plan.trigger
        if let ptyID = leaf.ptySessionID {
            let offset: UInt64 = {
                if case .restore(let r) = plan.intent { return r.resumeOffset }
                return 0
            }()
            let claimPolicy: InitialControlClaimPolicy = (leaf.restorationMode == .historyOnly || leaf.isSharedGuestSession)
                ? .never
                : leaf.initialControlClaim
            session.attachExisting(
                ptySessionID: ptyID,
                resumeOffset: offset,
                labels: [:],
                checkpointRead: effectiveRead,
                restorationMode: plan.mode,
                initialControlClaim: claimPolicy
            )
        } else if let read = effectiveRead {
            session.attachExisting(
                ptySessionID: "",
                resumeOffset: 0,
                labels: [:],
                checkpointRead: read,
                restorationMode: .historyOnly,
                initialControlClaim: .never
            )
        }
        return session
    }

    @discardableResult
    private func restoreRemoteTab(
        _ tabPlan: MacColdRestorePlan.TabPlan,
        isSelectedInWindow: Bool
    ) -> SSHTerminalSession? {
        if let existing = session(byTabID: tabPlan.tabID) {
            return existing
        }
        // The tab keeps its persisted identity; its first surviving leaf hosts it.
        guard let primaryLeaf = tabPlan.leaves.first,
              let primary = makeRestoredRemoteSession(for: primaryLeaf, tabID: tabPlan.tabID) else {
            return nil
        }
        if tabPlan.leaves.count > 1 {
            var companions: [SSHTerminalSession] = []
            for leaf in tabPlan.leaves where leaf.sessionID != primary.id {
                guard let targetServer = states[leaf.serverID]?.server else { continue }
                let companion = primary.makeCompanionSplitSession(
                    for: targetServer,
                    paneSlot: leaf.splitPaneSlot,
                    explicitID: leaf.sessionID,
                    isSharedGuestSession: leaf.isSharedGuestSession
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
            activeTerminalByHost[primary.server.id] = primary.tabID
        }
        return primary
    }

    private func makeRestoredRemoteSession(for leaf: MacColdRestorePlan.LeafPlan, tabID: TerminalTabID) -> SSHTerminalSession? {
        guard states[leaf.serverID] != nil else { return nil }
        return makeTerminalSession(for: leaf.serverID, explicitID: leaf.sessionID, tabID: tabID,
                                   instanceNumber: leaf.instanceNumber,
                                   isSharedGuestSession: leaf.isSharedGuestSession)
    }

    /// Persists the current account's v2 layout manifest (zero terminal text or secrets):
    /// - App-level `workbenchTabs` holds the shared Workbench session list (not owned by any window).
    /// - Every open Workbench window (primary and secondary identically) stores only identity, frame, and selection.
    /// - Every Workspace window stores its own `openTabs`.
    func persistWorkspaceLayoutManifest() {
        do { try saveSessionLayout() }
        catch { coldRestoreAppLogger.error("Failed to persist workspace layout manifest: \(error.localizedDescription, privacy: .public)") }
    }

    func saveSessionLayout() throws {
        guard !isDemo, !isShuttingDown, let accountID = trustedIdentityProvider.activeAccountID else { return }

        let wb = workbenchApp
        let workspaceOwnedTabIDs = Set(workspaceWindows.flatMap { $0.openTabs.map(\.tabID) })

        var workbenchTabs: [MacWorkspaceLayoutManifest.TabRecord] = []
        for local in wb.localSessions {
            guard let tab = wb.localTabs[local.id], !tab.displaySession.isDemo,
                  let record = tab.layoutRecord else { continue }
            workbenchTabs.append(record)
        }
        for term in terminalSessions where !term.isDemo && !workspaceOwnedTabIDs.contains(term.tabID) {
            if let record = makeTabRecord(for: term) {
                workbenchTabs.append(record)
            }
        }
        let persistedWorkbenchTabIDs = Set(workbenchTabs.map(\.tabID))

        var windowRecords: [MacWorkspaceLayoutManifest.WindowRecord] = []
        for controller in workbenchWindows {
            let winState = controller.state
            let candidateSelectedID = resolvedSelectedWorkbenchTabID(in: winState, excluding: workspaceOwnedTabIDs)
            let selectedID = candidateSelectedID.flatMap { persistedWorkbenchTabIDs.contains($0) ? $0 : nil }
            windowRecords.append(.workbench(
                windowID: controller.id,
                frameString: NSStringFromRect(controller.window.frame),
                selectedNodeID: winState.selectedNodeID,
                selectedTabID: selectedID
            ))
        }

        for ws in workspaceWindows {
            let tabs = ws.openTabs.filter { !$0.isDemo }.compactMap(makeTabRecord(for:))
            guard !tabs.isEmpty else { continue }
            let persistedWorkspaceTabIDs = Set(tabs.map(\.tabID))
            let selectedTabID: TerminalTabID?
            if let currentID = ws.terminalSession?.tabID, persistedWorkspaceTabIDs.contains(currentID) {
                selectedTabID = currentID
            } else {
                selectedTabID = tabs.first?.tabID
            }
            windowRecords.append(.workspace(
                windowID: ws.id,
                frameString: NSStringFromRect(ws.window.frame),
                selectedNodeID: ws.currentHostID,
                selectedTabID: selectedTabID,
                tabs: tabs
            ))
        }

        let manifest = MacWorkspaceLayoutManifest(workbenchTabs: workbenchTabs, windows: windowRecords)
        try workspaceLayoutStore.save(manifest, forAccountID: accountID)
    }

    /// Cold-restore persistence inspects session registries directly (independent of stage resolution
    /// or stage visibility) so layout manifests always preserve valid selections across all windows.
    private func resolvedSelectedWorkbenchTabID(
        in state: WorkbenchState,
        excluding excludedTabIDs: Set<TerminalTabID>
    ) -> TerminalTabID? {
        guard let selected = state.selectedSessionID else { return nil }
        if state.selectedNodeID == WorkbenchNodeItem.localMacNodeID {
            return workbenchApp.localTabs[selected]?.id
        }
        guard states[state.selectedNodeID] != nil,
              let match = session(byTabID: selected),
              match.server.id == state.selectedNodeID || match.splitContainer.allServerIDs.contains(state.selectedNodeID),
              !excludedTabIDs.contains(match.tabID) else {
            return nil
        }
        return match.tabID
    }

    private func makeTabRecord(for session: SSHTerminalSession) -> MacWorkspaceLayoutManifest.TabRecord? {
        let persistentLeaves = session.splitContainer.panes
            .filter { !$0.isSharedGuestSession }
            .map { pane in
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
        return .persisting(
            tabID: session.tabID,
            splitTree: session.splitContainer.splitTree,
            leaves: persistentLeaves
        )
    }

    /// Synchronously unbinds & seals every remote and local terminal surface and clears UI registries
    /// so old account titles/directories/snapshots can never reappear across an async hop.
    private func sealAndClearRevokedAccountSessionsSynchronously() {
        sessionCatalog.events?.cancel()
        sessionCatalog = MacSessionCatalog()
        coldRestoreTask?.cancel()
        coldRestoreTask = nil
        let remoteTabs = terminalSessions
        for tab in remoteTabs {
            for pane in tab.splitContainer.panes {
                pane.revokeRenderAccessAndUnbind()
            }
            tab.revokeRenderAccessAndUnbind()
        }
        let localSessions = Array(workbenchApp.localPTYSessions.values)
        for local in localSessions {
            local.revokeRenderAccessAndUnbind()
        }

        for ws in workspaceWindows {
            ws.detachOwnedSessions()
        }
        terminalSessions.removeAll()
        activeTerminalByHost.removeAll()
        workbenchApp.localTabs.removeAll()
        workbenchApp.localSessions.removeAll()
        for wb in workbenchWindows {
            wb.state.selectedSessionID = nil
            wb.state.presentedRemoteSessionID = nil
        }
        workbenchApp.localPTYRevision &+= 1
        notifyWorkspaceSessionsChanged()
    }

    /// Seal on this actor turn. Only disk cleanup waits for earlier revocations.
    @discardableResult
    func revokeAccountCheckpointsAndSessions(
        login: CheckpointLogin,
        accountID: String
    ) -> Task<Void, Never> {
        sealAndClearRevokedAccountSessionsSynchronously()
        let purge = Task { [previous = revocationPurge, terminalCheckpointStore, workspaceLayoutStore] in
            await previous?.value
            do {
                try await terminalCheckpointStore.removeAll(for: login)
            } catch {
                coldRestoreAppLogger.error("Failed to remove checkpoints on account revocation: \(error.localizedDescription, privacy: .public)")
            }
            workspaceLayoutStore.removeLayout(forAccountID: accountID)
        }
        revocationPurge = purge
        return purge
    }
}
