import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func sidebarResizer(cols: ResolvedWorkbenchColumns, totalWidth: CGFloat) -> some View {
        WorkspaceColumnResizerLine(
            isDragging: draggingSidebar,
            onDragStart: {
                draggingSidebar = true
                dragStartWidth = cols.sidebarWidth
                setTerminalDividerResizing(true)
            },
            onDragDelta: { deltaX in
                let dividers = CGFloat(cols.dividerCount) * WorkbenchLayoutMetrics.dividerWidth
                let maxAllowed = min(
                    WorkbenchLayoutMetrics.sidebarMaxWidth,
                    max(WorkbenchLayoutMetrics.sidebarMinWidth, totalWidth - cols.inspectorWidth - WorkbenchLayoutMetrics.minimumTerminalWidth - dividers)
                )
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) {
                    state.sidebarWidth = min(maxAllowed, max(WorkbenchLayoutMetrics.sidebarMinWidth, (dragStartWidth + deltaX).rounded()))
                }
            },
            onDragEnd: {
                draggingSidebar = false
                setTerminalDividerResizing(false)
                state.persistColumnWidths(to: model.defaults, isDemo: model.isDemo)
            },
            onDoubleClickReset: {
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) { state.resetSidebarWidth() }
                setTerminalDividerResizing(false)
                state.persistColumnWidths(to: model.defaults, isDemo: model.isDemo)
            }
        )
        .zIndex(5)
    }

    func inspectorResizer(cols: ResolvedWorkbenchColumns, totalWidth: CGFloat) -> some View {
        WorkspaceColumnResizerLine(
            isDragging: draggingInspector,
            onDragStart: {
                draggingInspector = true
                dragStartWidth = cols.inspectorWidth
                setTerminalDividerResizing(true)
            },
            onDragDelta: { deltaX in
                let dividers = CGFloat(cols.dividerCount) * WorkbenchLayoutMetrics.dividerWidth
                let maxAllowed = min(
                    WorkbenchLayoutMetrics.inspectorMaxWidth,
                    max(WorkbenchLayoutMetrics.inspectorMinWidth, totalWidth - cols.sidebarWidth - WorkbenchLayoutMetrics.minimumTerminalWidth - dividers)
                )
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) {
                    let next = min(maxAllowed, max(WorkbenchLayoutMetrics.inspectorMinWidth, (dragStartWidth - deltaX).rounded()))
                    state.setPreferredInspectorWidth(next)
                }
            },
            onDragEnd: {
                draggingInspector = false
                setTerminalDividerResizing(false)
                state.persistColumnWidths(to: model.defaults, isDemo: model.isDemo)
            },
            onDoubleClickReset: {
                var tx = Transaction(); tx.disablesAnimations = true
                withTransaction(tx) { state.resetInspectorWidth() }
                setTerminalDividerResizing(false)
                state.persistColumnWidths(to: model.defaults, isDemo: model.isDemo)
            }
        )
        .zIndex(5)
    }

    func setTerminalDividerResizing(_ resizing: Bool) {
        if let remote = activeRemoteTerminal {
            for pane in remote.splitContainer.panes {
                pane.terminal.isInteractiveDividerResizing = resizing
                if !resizing { pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true) }
            }
            if !resizing { remote.splitContainer.refreshAllPaneDimensions() }
        }
        for local in activeLocalPTYSession?.tab?.panes ?? [] {
            local.terminal.isInteractiveDividerResizing = resizing
            if !resizing { local.terminal.recomputeLayoutAndCommitIfNeeded(force: true) }
        }
    }

    func closeSession(nodeID: UUID, sessionID: TerminalTabID) {
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            model.workbenchApp.localTabs[sessionID]?.requestClosePane(nil, in: ownerWindow?.window)
        } else {
            model.requestCloseWorkbenchRemoteTab(sessionID, in: ownerWindow)
        }
    }
}

/// Equatable isolation host so 1Hz telemetry publications from other servers never re-evaluate
/// the live remote Metal terminal hierarchy inside `WorkbenchRootView`.
struct WorkbenchRemoteTerminalStageHost: View, Equatable {
    let session: SSHTerminalSession
    let hostState: HostState
    let tabs: [SSHTerminalSession]
    let availableServers: [ServerDefinition]
    let toggleSFTP: () -> Void
    let selectTab: (TerminalTabID) -> Void
    let closeTab: (TerminalTabID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (TerminalTabID) -> Void
    let openServerTab: (UUID) -> Void
    let stepSession: (Int) -> Void
    let selectSessionIndex: (Int) -> Void
    let connect: () -> Void

    nonisolated static func == (lhs: WorkbenchRemoteTerminalStageHost, rhs: WorkbenchRemoteTerminalStageHost) -> Bool {
        guard lhs.session === rhs.session,
              lhs.hostState === rhs.hostState,
              lhs.tabs.count == rhs.tabs.count,
              lhs.availableServers.count == rhs.availableServers.count else {
            return false
        }
        for (a, b) in zip(lhs.tabs, rhs.tabs) where a !== b { return false }
        for (a, b) in zip(lhs.availableServers, rhs.availableServers)
            where a.id != b.id || a.name != b.name {
            return false
        }
        return true
    }

    var body: some View {
        TerminalStageView(
            session: session,
            hostState: hostState,
            tabs: tabs,
            availableServers: availableServers,
            toggleSFTP: toggleSFTP,
            selectTab: selectTab,
            closeTab: closeTab,
            addSameServerTab: addSameServerTab,
            openTabInCurrentDirectory: openTabInCurrentDirectory,
            openServerTab: openServerTab,
            stepSession: stepSession,
            selectSessionIndex: selectSessionIndex,
            connect: connect
        )
    }
}
