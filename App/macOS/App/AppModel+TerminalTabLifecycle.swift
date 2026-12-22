import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Confirm-Target Bound Remote Tab Close, Detach & Forget (`⌘W` / Context / Menu)

    func requestCloseRemoteTab(
        _ tabID: UUID,
        in window: NSWindow?,
        onSettled: (@MainActor () -> Void)? = nil
    ) {
        guard let target = session(byTabID: tabID) else {
            onSettled?()
            return
        }
        if target.splitContainer.panes.allSatisfy({ $0.isDemo || $0.core == nil }) {
            target.stop()
            removeSettledRemoteTab(tabID)
            onSettled?()
            return
        }
        let liveIdentities = captureLiveAttachmentIdentities(for: target)
        if !liveIdentities.isEmpty {
            terminalCloseConfirmation.confirmCloseRemoteTab(
                title: target.tabServerTitle,
                liveIdentities: liveIdentities,
                in: window ?? target.terminal.window
            ) { [weak self] confirmation in
                Task { @MainActor [weak self] in
                    let outcome = await self?.closeRemoteTabConfirmed(tabID, confirmation: confirmation)
                    if outcome == .forgotten { onSettled?() }
                }
            }
            return
        }
        Task { @MainActor [weak self] in
            let outcome = await self?.closeUnattachedRemoteTab(tabID)
            if outcome == .forgotten { onSettled?() }
        }
    }

    @discardableResult
    func closeRemoteTabConfirmed(
        _ tabID: UUID,
        confirmation: MacConfirmedTermination
    ) async -> TerminalForgetOutcome {
        await settleRemoteTabPanes(tabID) { pane in
            if confirmation.expectedIdentity(for: pane.id) != nil {
                return await pane.terminateAndForget(confirmed: confirmation)
            }
            return await pane.closeUnattachedPane()
        }
    }

    @discardableResult
    func closeUnattachedRemoteTab(_ tabID: UUID) async -> TerminalForgetOutcome {
        await settleRemoteTabPanes(tabID) { pane in
            await pane.closeUnattachedPane()
        }
    }

    func detachRemoteTab(_ tabID: UUID) {
        guard let target = session(byTabID: tabID) else { return }
        Task { @MainActor [weak self] in
            await target.detach()
            self?.removeSettledRemoteTab(tabID)
        }
    }

    func requestForgetRemoteTab(_ tabID: UUID, in window: NSWindow?) {
        guard let target = session(byTabID: tabID) else { return }
        let liveIdentities = captureLiveAttachmentIdentities(for: target)
        terminalCloseConfirmation.confirmForgetRemoteTab(
            title: target.tabServerTitle,
            liveIdentities: liveIdentities,
            in: window ?? target.terminal.window
        ) { [weak self] decision in
            Task { @MainActor [weak self] in
                switch decision {
                case .historyOnly:
                    _ = await self?.forgetRemoteTabHistory(tabID)
                case .terminateAndForget(let confirmation):
                    _ = await self?.forgetRemoteTabTerminating(tabID, confirmation: confirmation)
                }
            }
        }
    }

    @discardableResult
    func forgetRemoteTabHistory(_ tabID: UUID) async -> TerminalForgetOutcome {
        await settleRemoteTabPanes(tabID) { pane in
            await pane.forgetHistoryOnly()
        }
    }

    private func settleRemoteTabPanes(
        _ tabID: UUID,
        settlePane: (SSHTerminalSession) async -> TerminalForgetOutcome
    ) async -> TerminalForgetOutcome {
        guard let target = session(byTabID: tabID) else { return .forgotten }
        var firstFailure: TerminalForgetOutcome?
        for pane in target.splitContainer.panes {
            let outcome = await settlePane(pane)
            guard session(byTabID: tabID) === target else { return .forgotten }
            if outcome == .forgotten {
                if target.splitContainer.hasSplits {
                    target.splitContainer.removeForgottenPane(pane.id)
                } else {
                    removeSettledRemoteTab(tabID)
                    return .forgotten
                }
            } else if firstFailure == nil {
                firstFailure = outcome
            }
        }
        if let firstFailure {
            persistWorkspaceLayoutManifest()
            notifyWorkspaceSessionsChanged()
            return firstFailure
        }
        removeSettledRemoteTab(tabID)
        return .forgotten
    }

    @discardableResult
    func forgetRemoteTabTerminating(
        _ tabID: UUID,
        confirmation: MacConfirmedTermination
    ) async -> TerminalForgetOutcome {
        await closeRemoteTabConfirmed(tabID, confirmation: confirmation)
    }

    /// Retries checkpoint removal strictly on the single pane whose deletion failed,
    /// using ONLY that pane's own `TerminalSessionCore` (`forget(.historyOnly)`), without
    /// touching sibling split panes or rescanning the checkpoint directory.
    @discardableResult
    func retryForgetFailedPane(_ pane: SSHTerminalSession) async -> TerminalForgetOutcome {
        let outcome = await pane.forgetHistoryOnly()
        guard outcome == .forgotten else {
            notifyWorkspaceSessionsChanged()
            return outcome
        }
        if let ownerTab = terminalSessions.first(where: { $0.id == pane.id || $0.splitContainer.contains(pane.id) }) {
            if ownerTab.splitContainer.hasSplits {
                ownerTab.splitContainer.removeForgottenPane(pane.id)
                persistWorkspaceLayoutManifest()
                notifyWorkspaceSessionsChanged()
            } else {
                removeSettledRemoteTab(ownerTab.id)
            }
        }
        return .forgotten
    }

    func captureLiveAttachmentIdentities(for tab: SSHTerminalSession) -> [UUID: TerminalAttachmentIdentity] {
        var result: [UUID: TerminalAttachmentIdentity] = [:]
        for pane in tab.splitContainer.panes where !pane.isDemo {
            if let identity = pane.currentAttachmentIdentity {
                result[pane.id] = identity
            }
        }
        return result
    }

    func removeSettledRemoteTab(_ tabID: UUID) {
        let hostID = session(byTabID: tabID)?.server.id
        let allStates = ([workbenchState] + workbenchState.windowControllers.map(\.state))
        var visited = Set<ObjectIdentifier>()
        for state in allStates where visited.insert(ObjectIdentifier(state)).inserted {
            if state.presentedRemoteSessionID == tabID {
                syncWorkbenchPresentedRemoteSession(to: nil, in: state)
            }
        }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(tabID) }) {
            ownerWorkspace.removeClosedTabFromWindow(tabID)
        }
        if let idx = terminalSessions.firstIndex(where: { $0.id == tabID }) {
            terminalSessions.remove(at: idx)
        }
        discardSFTPSessions(forSessionID: tabID)
        if let hostID, activeTerminalByHost[hostID] == tabID {
            activeTerminalByHost[hostID] = standaloneSessions(for: hostID).last?.id
        }
        workbenchState.botStore?.removeClosedSession(tabID)
        let owned = workbenchState.botStore?.ownedSessionIDs ?? []
        visited.removeAll()
        for state in allStates where visited.insert(ObjectIdentifier(state)).inserted {
            if state.selectedSessionID == tabID {
                let fallbackID = hostID.flatMap {
                    WorkbenchStageResolution.fallbackStandaloneSessionID(
                        from: sessions(for: $0).map(\.id),
                        botOwnedSessionIDs: owned
                    )
                }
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
        persistWorkspaceLayoutManifest()
        notifyWorkspaceSessionsChanged()
    }
}
