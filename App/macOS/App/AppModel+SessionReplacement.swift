import AppKit
import SSHMonCore

extension AppModel {
    /// "New Shell" on an ended session starts the new shell where that session was
    /// shown: its tab's split container swaps the leaf in place, so the layout, the
    /// pane count and the tab identity stay the same, for single and split tabs alike.
    /// The ended display is settled like "Close Display" first; its archive stays in
    /// the session list. Without a display there is no place to reuse, so the shell
    /// opens as a new tab.
    func startShellReplacing(_ ref: TerminalOpenTabRef?, on server: UUID,
                             in preferred: WorkbenchWindowController?) async throws {
        guard let ref else {
            workbenchRouter.openInstantShell(on: server, in: preferred)
            return
        }
        guard let core = directoryCore(ref) else { throw MacSessionError.changed }
        if let pane = directoryPane(ref) { await pane.detachSinglePane() } else { await core.detach() }
        guard directoryCore(ref) === core else { throw MacSessionError.changed }
        if let pane = directoryPane(ref), let tab = session(byTabID: ref.tabID) {
            guard let fresh = tab.splitContainer.replaceLeaf(pane.id) else { throw MacSessionError.unavailable }
            tab.splitContainer.focus(fresh.id)
        } else if let pane = directoryLocalPane(ref), let tab = workbenchApp.localTabs[ref.tabID] {
            guard let fresh = tab.replaceLeaf(pane.id) else { throw MacSessionError.unavailable }
            tab.focus(fresh.id)
            refreshLocalTab(tab.id)
        } else {
            throw MacSessionError.changed
        }
        persistWorkspaceLayoutManifest()
    }
}
