import AppKit
import SSHMonCore

extension AppModel {
    /// "New Shell" on an ended session starts the new shell where that session was
    /// shown: the same split slot, or the same tab position. The ended display then
    /// closes; its archive stays in the session list. Without a display there is no
    /// place to reuse, so the shell opens as a new tab.
    func startShellReplacing(_ ref: TerminalOpenTabRef?, on server: UUID,
                             in preferred: WorkbenchWindowController?) throws {
        guard let ref else {
            workbenchRouter.openInstantShell(on: server, in: preferred)
            return
        }
        if let pane = directoryPane(ref), let root = session(byTabID: ref.tabID), root.splitContainer.hasSplits {
            guard root.splitContainer.split(axis: .horizontal, from: pane.id) != nil else { throw MacSessionError.unavailable }
        } else if ref.paneID == nil, let tab = workbenchApp.localTab(containing: ref.tabID), tab.hasSplits {
            guard tab.split(axis: .horizontal, from: ref.tabID) != nil else { throw MacSessionError.unavailable }
        } else {
            try startShellTab(replacing: ref, on: server, in: preferred)
        }
        removeDirectoryDisplay(ref)
    }

    private func startShellTab(replacing ref: TerminalOpenTabRef, on server: UUID,
                               in preferred: WorkbenchWindowController?) throws {
        let local = workbenchApp.localPTYSessions[ref.tabID]
        let directory = local?.workingDirectory ?? directoryPane(ref)?.currentWorkingDirectoryForNewTab ?? "~"
        let controller = workbenchRouter.ensureWindow(preferred: preferred)
        let request = WorkbenchLaunchRequest(nodeID: server, directory: directory, preset: .loginShell, customCommand: "")
        guard let created = launchWorkbenchSession(request, in: controller) else { throw MacSessionError.unavailable }
        if local != nil {
            workbenchApp.localSessions.move(created, to: ref.tabID)
            workbenchApp.localPTYRevision &+= 1
        } else {
            terminalSessions.move(created, to: ref.tabID)
        }
        persistWorkspaceLayoutManifest()
    }
}

private extension Array where Element: Identifiable, Element.ID == UUID {
    /// Puts `id` at the position `anchor` holds, just before it.
    mutating func move(_ id: UUID, to anchor: UUID) {
        guard let from = firstIndex(where: { $0.id == id }) else { return }
        let item = remove(at: from)
        insert(item, at: firstIndex(where: { $0.id == anchor }) ?? from)
    }
}
