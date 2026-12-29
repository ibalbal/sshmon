import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    /// Shared macOS Soul Copilot coordinator scoped to this `AppModel`'s `AirTTYDataRoot`.
    var copilotCoordinator: MacCopilotCoordinator {
        let wb = workbenchApp
        if let existing = wb.copilotCoordinator {
            return existing
        }
        let coordinator = MacCopilotCoordinator(
            dataRoot: dataRoot,
            isDemo: isDemo,
            sandboxPolicy: MacCopilotBuildTrack.sandboxPolicy
        )
        wb.copilotCoordinator = coordinator
        return coordinator
    }

    /// Resolves the focused terminal pane (`This Mac` or remote `SSH`) currently visible in `state`.
    func activeCopilotAttachment(in state: WorkbenchState) -> MacCopilotPaneAttachment? {
        switch resolveWorkbenchStage(in: state).terminal {
        case .local(let tabID, let paneID):
            guard let tab = workbenchApp.localTabs[tabID],
                  let pane = tab.session(for: paneID) else {
                return nil
            }
            return .forLocal(pane, tabID: tabID)

        case .remote(let tabID, let paneID):
            guard let rootSession = session(byTabID: tabID),
                  let pane = rootSession.splitContainer.session(for: paneID) else {
                return nil
            }
            return .forRemote(pane, hostState: states[pane.server.id], tabID: tabID)

        case nil:
            return nil
        }
    }

    /// Resolves a specific terminal pane by immutable `TerminalPaneID` along with its owning `TerminalTabID`.
    func copilotAttachment(forPaneID paneID: TerminalPaneID) -> MacCopilotPaneAttachment? {
        for (tabID, tab) in workbenchApp.localTabs {
            if let localPane = tab.session(for: paneID) {
                return .forLocal(localPane, tabID: tabID)
            }
        }
        if let localPane = localPTYSession(for: paneID) {
            return .forLocal(localPane, tabID: nil)
        }
        for remoteRoot in terminalSessions {
            if let pane = remoteRoot.splitContainer.session(for: paneID) {
                return .forRemote(pane, hostState: states[pane.server.id], tabID: remoteRoot.tabID)
            }
        }
        return nil
    }

    func activeCopilotHostBinding(in state: WorkbenchState) -> MacTerminalHostBinding? {
        switch resolveWorkbenchStage(in: state).terminal {
        case .local(let tabID, let paneID):
            return workbenchApp.localTabs[tabID]?.session(for: paneID)?.host
        case .remote(let tabID, let paneID):
            return session(byTabID: tabID)?.splitContainer.session(for: paneID)?.host
        case nil:
            return nil
        }
    }

    /// Summons, focuses, or collapses the Soul Copilot floating bar (`⇧⌘L`).
    /// When the master switch (`preferences.isEnabled`) is OFF, never opens the bar onto terminal data —
    /// navigates to Settings instead so disabled state is strictly respected across all entry points.
    func toggleWorkbenchCopilotBar(
        mode: MacCopilotCoordinator.BarMode? = nil,
        autoSubmit: Bool = false,
        in controller: WorkbenchWindowController? = nil
    ) {
        let resolvedController = controller ?? workbenchRouter.ensureWindow()
        let wb = resolvedController.state
        let coordinator = copilotCoordinator

        guard coordinator.preferences.isEnabled else {
            wb.copilotBarVisible = false
            coordinator.clearBarOutput()
            showGlobalSettings(page: .autonomy)
            openSettings?()
            return
        }

        if let mode {
            let switchingMode = (coordinator.barMode != mode)
            coordinator.barMode = mode
            if autoSubmit {
                coordinator.clearBarOutput()
                coordinator.barDraft = ""
            } else if switchingMode {
                coordinator.clearBarOutput()
            }
            wb.copilotBarVisible = true
            wb.copilotBarFocusRevision &+= 1
            if autoSubmit {
                let attachment = activeCopilotAttachment(in: wb)
                coordinator.submitBarQuery(
                    attachment: attachment,
                    model: self,
                    ownerWindow: resolvedController,
                    inputSource: .liveTerminalOnly
                )
            }
            return
        }

        wb.copilotBarVisible.toggle()
        if wb.copilotBarVisible {
            wb.copilotBarFocusRevision &+= 1
        } else {
            coordinator.clearBarOutput()
        }
    }

    func notifyCopilotCommandFinished(_ event: TerminalTabCommandCompletion) {
        guard event.core.instanceID == event.completion.coreInstanceID else { return }
        if let localTab = workbenchApp.localTabs[event.tabID],
           let pane = localTab.panes.first(where: { $0.core === event.core }) {
            copilotCoordinator.handleCommandFinished(event.completion, for: .forLocal(pane, tabID: event.tabID))
            return
        }
        if let remoteTab = session(byTabID: event.tabID),
           let pane = remoteTab.splitContainer.panes.first(where: { $0.core === event.core }) {
            copilotCoordinator.handleCommandFinished(
                event.completion,
                for: .forRemote(pane, hostState: states[pane.server.id], tabID: event.tabID)
            )
        }
    }
}
