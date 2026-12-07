import SwiftUI
import SSHMonCore

extension WorkbenchRootView {
    func mainStage(
        orchStore: OrchestrationWorkbenchStore,
        sidebarShown: Bool,
        stageHeight: CGFloat
    ) -> some View {
        let activeNodePressure = WorkbenchHandoffBanner.matchingPressure(
            in: orchStore.activePressureWarnings,
            activeNodeName: activeNode.name,
            isLocal: activeNode.isLocal
        )
        let handoffActive = orchStore.handoffSuggestion != nil || activeNodePressure != nil
        let autopilotCap = WorkbenchLayoutMetrics.autopilotMaxHeight(
            forStageHeight: max(0, stageHeight - WorkbenchLayoutMetrics.footerBarHeight)
        )
        return VStack(spacing: 0) {
            if handoffActive {
                WorkbenchHandoffBanner(
                    store: orchStore,
                    activeNodeName: activeNode.name,
                    isLocalNode: activeNode.isLocal
                )
            }

            if state.autopilotVisible {
                WorkbenchAutopilotOverlayStrip(
                    store: model.workbenchAutopilotStore,
                    nodes: nodes,
                    maxHeight: autopilotCap
                )
            }

            if let approval = activePendingApproval {
                WorkbenchInlineApprovalBar(approval: approval) { decision in
                    model.resolveWorkbenchApproval(approval, decision: decision)
                }
            }

            if let remoteSession = activeRemoteTerminal, let hostState = activeHostState {
                WorkbenchRemoteTerminalStageHost(
                    session: remoteSession,
                    hostState: hostState,
                    tabs: model.sessions(for: hostState.server.id),
                    availableServers: model.orderedDockServers,
                    toggleSFTP: {
                        model.workbenchRouter.toggleInspectorTab(.files, in: ownerWindow)
                    },
                    selectTab: { tabID in
                        model.selectWorkbenchSession(nodeID: hostState.server.id, sessionID: tabID, in: ownerWindow)
                    },
                    closeTab: { tabID in
                        model.requestCloseWorkbenchRemoteTab(tabID, in: ownerWindow)
                    },
                    addSameServerTab: {
                        model.workbenchRouter.openInstantShell(on: hostState.server.id, in: ownerWindow)
                    },
                    openTabInCurrentDirectory: { sourceID in
                        model.workbenchRouter.openTabInCurrentDirectory(in: ownerWindow, fromSessionID: sourceID)
                    },
                    openServerTab: { serverID in
                        model.selectWorkbenchNode(serverID, in: ownerWindow)
                    },
                    stepSession: { delta in
                        model.workbenchRouter.stepActiveSession(by: delta, in: ownerWindow)
                    },
                    selectSessionIndex: { digit in
                        model.workbenchRouter.selectSession(atShortcutIndex: digit, in: ownerWindow)
                    },
                    connect: {
                        if let window = ownerWindow?.window ?? state.windowController?.window {
                            remoteSession.activate(in: window, focus: true)
                        }
                    }
                )
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let localPTY = activeLocalPTYSession {
                WorkbenchLocalTerminalPane(
                    activeSession: localPTY,
                    onRestartSession: {
                        model.restartLocalPTYSession(localPTY.id)
                    }
                )
                .equatable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkbenchNodeLandingView(
                    node: activeNode,
                    localSession: activeLocalSession,
                    isDemo: model.isDemo,
                    launchNotice: state.lastLaunchNotice ?? sharedState.lastLaunchNotice,
                    onPrimaryConnect: {
                        model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow)
                    },
                    onLaunchPreset: { preset in
                        model.launchWorkbenchSession(
                            WorkbenchLaunchRequest(nodeID: activeNode.id, directory: "~", preset: preset, customCommand: ""),
                            in: ownerWindow
                        )
                    },
                    onOpenQuickLauncher: {
                        model.presentWorkbenchQuickLauncher(for: activeNode.id, in: ownerWindow)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            WorkbenchTelemetryFooterBar(
                node: activeNode,
                hostState: activeHostState,
                localTelemetry: localTelemetrySampler.snapshot,
                sidebarVisible: sidebarShown,
                activeRemoteTerminal: activeRemoteTerminal,
                activeLocalPTY: activeLocalPTYSession,
                quotaSnapshot: sharedState.activeQuotaSnapshot,
                onTapTelemetryDrawer: activeNode.isLocal ? nil : {
                    model.workbenchRouter.toggleInspectorTab(.telemetry, in: ownerWindow)
                }
            )
        }
    }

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
                if !resizing { pane.terminal.flushPendingWindowSizeIfNeeded() }
            }
            if !resizing { remote.splitContainer.refreshAllPaneDimensions() }
        }
        if let local = activeLocalPTYSession {
            local.terminal.isInteractiveDividerResizing = resizing
            if !resizing { local.terminal.flushPendingWindowSizeIfNeeded() }
        }
    }

    func closeSession(nodeID: UUID, sessionID: UUID) {
        if nodeID == WorkbenchNodeItem.localMacNodeID {
            model.requestCloseLocalPTYSession(sessionID, in: ownerWindow)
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
    let selectTab: (UUID) -> Void
    let closeTab: (UUID) -> Void
    let addSameServerTab: () -> Void
    let openTabInCurrentDirectory: (UUID) -> Void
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
        for (a, b) in zip(lhs.tabs, rhs.tabs) where a !== b {
            return false
        }
        for (a, b) in zip(lhs.availableServers, rhs.availableServers)
            where a.id != b.id || a.name != b.name || a.spriteID != b.spriteID {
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
