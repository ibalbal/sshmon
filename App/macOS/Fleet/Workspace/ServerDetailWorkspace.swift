import SwiftUI
import SSHMonCore

/// One window and one outer surface hosting up to three user-orderable columns:
/// Server Monitor, SSH Terminal, and SFTP File Manager.
struct ServerDetailWorkspace: View {
    var state: HostState
    var presentation: ServerDetailPresentation
    var previewActions: PanelPreviewActions?
    var isStandardWindow: Bool = false
    let connectTerminal: () -> Void
    let collapseTerminal: () -> Void
    var toggleSFTP: () -> Void = {}
    var collapseSFTP: () -> Void = {}
    var toggleMonitorCollapsed: () -> Void = {}
    var selectTerminalTab: (TerminalTabID) -> Void = { _ in }
    var closeTerminalTab: (TerminalTabID) -> Void = { _ in }
    var addSameServerTab: () -> Void = {}
    var openTabInCurrentDirectory: (TerminalTabID) -> Void = { _ in }
    var openServerTab: (UUID) -> Void = { _ in }
    var onColumnWidthsAdjusted: ((CGFloat?, CGFloat?) -> Void)? = nil

    private var activeState: HostState {
        presentation.hostState ?? state
    }

    var body: some View {
        ServerDetailColumnsStage(
            activeState: activeState,
            presentation: presentation,
            previewActions: previewActions,
            isStandardWindow: isStandardWindow,
            connectTerminal: connectTerminal,
            collapseTerminal: collapseTerminal,
            toggleSFTP: toggleSFTP,
            collapseSFTP: collapseSFTP,
            toggleMonitorCollapsed: toggleMonitorCollapsed,
            selectTerminalTab: selectTerminalTab,
            closeTerminalTab: closeTerminalTab,
            addSameServerTab: addSameServerTab,
            openTabInCurrentDirectory: openTabInCurrentDirectory,
            openServerTab: openServerTab,
            onColumnWidthsAdjusted: onColumnWidthsAdjusted
        )
    }
}
