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
