import SwiftUI
import SSHMonCore

/// Isolates `SSHTerminalPane` from 1Hz `HostState` metric publications in `ServerDetailColumnsStage`
/// so neither `TerminalGlass` nor `TerminalEmulator` re-evaluates unless workspace structure or tab identity changes.
struct WorkspaceTerminalColumnHost: View, Equatable {
    let session: SSHTerminalSession
    let hostState: HostState
    let tabs: [SSHTerminalSession]
    let availableServers: [ServerDefinition]
    let monitorCollapsed: Bool
    let sftpExpanded: Bool
    let visibleColumns: [WorkspaceColumn]
    let showsPin: Bool
    let isStandardWindow: Bool
    let showsTrafficLightInset: Bool
    let toggleMonitorCollapsed: () -> Void
    let toggleSFTP: () -> Void
    let selectTab: (TerminalTabID) -> Void
    let closeTab: (TerminalTabID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (TerminalTabID) -> Void
    let openServerTab: (UUID) -> Void
    let connect: () -> Void
    let collapse: () -> Void

    nonisolated static func == (lhs: WorkspaceTerminalColumnHost, rhs: WorkspaceTerminalColumnHost) -> Bool {
        guard lhs.session === rhs.session,
              lhs.hostState === rhs.hostState,
              lhs.tabs.count == rhs.tabs.count,
              lhs.availableServers == rhs.availableServers,
              lhs.monitorCollapsed == rhs.monitorCollapsed,
              lhs.sftpExpanded == rhs.sftpExpanded,
              lhs.visibleColumns == rhs.visibleColumns,
              lhs.showsPin == rhs.showsPin,
              lhs.isStandardWindow == rhs.isStandardWindow,
              lhs.showsTrafficLightInset == rhs.showsTrafficLightInset else {
            return false
        }
        for (a, b) in zip(lhs.tabs, rhs.tabs) where a !== b {
            return false
        }
        return true
    }

    var body: some View {
        SSHTerminalPane(
            session: session,
            hostState: hostState,
            tabs: tabs,
            availableServers: availableServers,
            monitorCollapsed: monitorCollapsed,
            sftpExpanded: sftpExpanded,
            visibleColumns: visibleColumns,
            toggleMonitorCollapsed: toggleMonitorCollapsed,
            toggleSFTP: toggleSFTP,
            selectTab: selectTab,
            closeTab: closeTab,
            addSameServerTab: addSameServerTab,
            openTabInCurrentDirectory: openTabInCurrentDirectory,
            openServerTab: openServerTab,
            connect: connect,
            collapse: collapse,
            showsPin: showsPin,
            isStandardWindow: isStandardWindow,
            showsTrafficLightInset: showsTrafficLightInset
        )
    }
}
