import AppKit
import Foundation
import SSHMonCore

extension AppModel {
    // MARK: - Confirm-Target Bound Remote Tab Close, Detach & Forget (`⌘W` / Context / Menu)

    func requestCloseRemoteTab(
        _ tabID: TerminalTabID,
        in window: NSWindow?,
        onSettled: (@MainActor () -> Void)? = nil
    ) {
        guard let target = session(byTabID: tabID) else {
            onSettled?()
            return
        }
        if target.splitContainer.panes.allSatisfy({ $0.isDemo || $0.isSharedGuestSession || $0.core == nil }) {
            if target.splitContainer.panes.contains(where: \.isSharedGuestSession) {
                Task { @MainActor [weak self] in
                    let outcome = await self?.closeUnattachedRemoteTab(tabID)
                    if outcome == .forgotten { onSettled?() }
                }
            } else {
                target.stop()
                removeSettledRemoteTab(tabID)
                onSettled?()
            }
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
        _ tabID: TerminalTabID,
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
    func closeUnattachedRemoteTab(_ tabID: TerminalTabID) async -> TerminalForgetOutcome {
        await settleRemoteTabPanes(tabID) { pane in
            await pane.closeUnattachedPane()
        }
    }

    private func settleRemoteTabPanes(
        _ tabID: TerminalTabID,
        settlePane: (SSHTerminalSession) async -> TerminalForgetOutcome
    ) async -> TerminalForgetOutcome {
        guard let target = session(byTabID: tabID) else { return .forgotten }
        var firstFailure: TerminalForgetOutcome?
        for pane in target.splitContainer.panes {
            let outcome: TerminalForgetOutcome
            if pane.isSharedGuestSession {
                await pane.detachSinglePane()
                outcome = .forgotten
            } else {
                outcome = await settlePane(pane)
            }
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

    func captureLiveAttachmentIdentities(for tab: SSHTerminalSession) -> [TerminalPaneID: TerminalAttachmentIdentity] {
        var result: [TerminalPaneID: TerminalAttachmentIdentity] = [:]
        for pane in tab.splitContainer.panes where !pane.isDemo && !pane.isSharedGuestSession {
            if let identity = pane.currentAttachmentIdentity {
                result[pane.id] = identity
            }
        }
        return result
    }

    func removeSettledRemoteTab(_ tabID: TerminalTabID) {
        let hostID = session(byTabID: tabID)?.server.id
        for controller in workbenchWindows {
            let state = controller.state
            if state.presentedRemoteSessionID == tabID {
                syncWorkbenchPresentedRemoteSession(to: nil, in: state)
            }
        }
        if let ownerWorkspace = workspaceWindows.first(where: { $0.hasOpenTab(tabID) }) {
            ownerWorkspace.removeClosedTabFromWindow(tabID)
        }
        if let idx = terminalSessions.firstIndex(where: { $0.tabID == tabID }) {
            terminalSessions.remove(at: idx)
        }
        discardSFTPSessions(forSessionID: tabID)
        if let hostID, activeTerminalByHost[hostID] == tabID {
            activeTerminalByHost[hostID] = standaloneSessions(for: hostID).last?.tabID
        }
        workbenchApp.botStore?.removeClosedSession(tabID)
        let owned = workbenchApp.botStore?.ownedSessionIDs ?? []
        for owner in workbenchWindows {
            let state = owner.state
            if state.selectedSessionID == tabID {
                let fallbackID = hostID.flatMap {
                    WorkbenchStageResolution.fallbackStandaloneSessionID(
                        from: sessions(for: $0).map(\.tabID),
                        botOwnedSessionIDs: owned
                    )
                }
                state.selectedSessionID = fallbackID
                let visibleWin = owner.window.isVisible ? owner.window : nil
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
