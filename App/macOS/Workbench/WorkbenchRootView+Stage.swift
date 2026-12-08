import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func mainStage(
        bot: WorkbenchBot?,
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
        let primaryQuota = quotaCoordinator.primarySnapshot(
            preferredEngine: bot?.activeEngine,
            activeAgent: activeSessionItem?.agentKind
        )
        let healthy = quotaCoordinator.healthyEngines(excluding: bot?.activeEngine)
        let suggestedAlt = bot.map { botStore.suggestedAlternateEngine(for: $0, healthyEngines: healthy) }

        return VStack(spacing: 0) {
            if let bot {
                WorkbenchBotHeaderBar(
                    bot: bot,
                    machineTabs: buildMachineTabs(for: bot),
                    availableNodes: nodes,
                    onSelectSession: { sid in
                        model.switchBotActiveSession(botID: bot.id, sessionID: sid, in: ownerWindow)
                    },
                    onAttachNode: { nodeID in
                        botStore.attachNode(nodeID, to: bot.id)
                        model.selectWorkbenchBot(bot.id, in: ownerWindow)
                    },
                    onOpenStepsGraph: {
                        model.openWorkbenchOrchestration(.dagCanvas)
                    },
                    onOpenDiff: {
                        model.openWorkbenchCompanionTab(activeNode.isLocal ? .diff : .timeline, in: ownerWindow)
                    },
                    onArchiveBot: {
                        botStore.archiveBot(bot.id)
                        if state.selectedBotID == bot.id { state.selectedBotID = nil }
                    },
                    onRetryNow: {
                        botStore.retryBotNow(bot.id)
                    },
                    onSwitchEngine: { engine in
                        botStore.switchBotEngineNow(bot.id, to: engine)
                    },
                    onCancelResume: {
                        botStore.cancelResumeTask(bot.id)
                    }
                )
            }

            if handoffActive {
                WorkbenchHandoffBanner(
                    store: orchStore,
                    activeNodeName: activeNode.name,
                    isLocalNode: activeNode.isLocal
                )
            }

            if bot == nil && state.autopilotVisible {
                WorkbenchAutopilotOverlayStrip(
                    store: model.workbenchAutopilotStore,
                    nodes: nodes,
                    maxHeight: autopilotCap
                )
            }

            if let approval = activePendingApproval {
                WorkbenchInlineApprovalBar(
                    approval: approval,
                    isBotContext: bot != nil,
                    onEnableBotAutonomous: bot != nil ? {
                        model.enableBotAutonomousAndApprove(approval)
                    } : nil
                ) { decision in
                    model.resolveWorkbenchApproval(approval, decision: decision)
                }
            }

            if let banner = inlineReconnectBanner {
                WorkbenchTerminalInlineReconnectBanner(
                    message: banner.message,
                    isError: banner.isError,
                    onReconnect: banner.reconnect
                )
            }

            terminalCanvasSlot(bot: bot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let bot {
                if state.botComposerVisible {
                    WorkbenchBotInstructionBar(
                        bot: bot,
                        globalDefaults: botStore.globalDefaults,
                        focusRevision: state.botComposerFocusRevision,
                        onSend: { text in
                            _ = botStore.dispatchInstruction(
                                text,
                                for: bot.id,
                                preferredNodeID: activeNode.id,
                                directory: activeWorkingDirectory
                            )
                            model.selectWorkbenchBot(bot.id, in: ownerWindow)
                        },
                        onChangeApprovalMode: { mode in
                            botStore.updateApprovalMode(mode, for: bot.id)
                        },
                        onChangeQuotaStrategy: { strategy in
                            botStore.updateQuotaStrategy(strategy, for: bot.id)
                        },
                        onChangePreferredEngine: { engine in
                            botStore.updateQuotaStrategy(
                                bot.policy.quotaStrategy,
                                preferredEngine: engine,
                                for: bot.id
                            )
                            botStore.updateActiveEngine(engine, for: bot.id)
                        },
                        onCollapse: {
                            state.botComposerVisible = false
                        }
                    )
                }
            } else if state.terminalCmdKBarVisible || state.pinTerminalAIBar {
                WorkbenchTerminalSummonBar(
                    nodeName: activeNode.name,
                    workingDirectory: activeWorkingDirectory,
                    isPinned: state.pinTerminalAIBar,
                    focusRevision: state.botComposerFocusRevision,
                    onSummon: { goal in
                        _ = model.summonWorkbenchBotFromTerminal(
                            goal: goal,
                            nodeID: activeNode.id,
                            directory: activeWorkingDirectory,
                            in: ownerWindow
                        )
                    },
                    onTogglePin: {
                        state.pinTerminalAIBar.toggle()
                        state.persistPinTerminalAIBar(to: model.defaults, isDemo: model.isDemo)
                        if state.pinTerminalAIBar {
                            state.terminalCmdKBarVisible = true
                        }
                    },
                    onDismiss: {
                        state.terminalCmdKBarVisible = false
                    }
                )
            }

            WorkbenchTelemetryFooterBar(
                node: activeNode,
                hostState: activeHostState,
                localTelemetry: localTelemetrySampler.snapshot,
                sidebarVisible: sidebarShown,
                activeRemoteTerminal: activeRemoteTerminal,
                activeLocalPTY: activeLocalPTYSession,
                primaryQuotaSnapshot: primaryQuota,
                allQuotaSnapshots: quotaCoordinator.orderedSnapshots,
                isRefreshingQuota: quotaCoordinator.isRefreshing,
                activeBot: bot,
                globalAutonomyDefaults: botStore.globalDefaults,
                suggestedAlternateEngine: suggestedAlt,
                quotaPopoverPresented: $state.quotaPopoverPresented,
                onRefreshQuota: {
                    Task { @MainActor in
                        await quotaCoordinator.refresh(nodeID: activeNode.isLocal ? "local" : activeNode.id.uuidString, force: true)
                    }
                },
                onChangeBotQuotaStrategy: bot.map { currentBot in
                    { strategy in botStore.updateQuotaStrategy(strategy, for: currentBot.id) }
                },
                onSwitchBotEngineNow: bot.map { currentBot in
                    { engine in botStore.switchBotEngineNow(currentBot.id, to: engine) }
                },
                onTapTelemetryDrawer: activeNode.isLocal ? nil : {
                    model.workbenchRouter.toggleInspectorTab(.telemetry, in: ownerWindow)
                }
            )
        }
    }

    @ViewBuilder
    private func terminalCanvasSlot(bot: WorkbenchBot?) -> some View {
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
        } else if let localPTY = activeLocalPTYSession {
            WorkbenchLocalTerminalPane(
                activeSession: localPTY,
                onRestartSession: {
                    model.restartLocalPTYSession(localPTY.id)
                }
            )
            .equatable()
        } else if let bot {
            let names = bot.targetNodeIDs.compactMap { nid in nodes.first(where: { $0.id == nid })?.name }
            WorkbenchBotEmptyCanvasView(
                bot: bot,
                targetNodeNames: names,
                onFocusComposer: {
                    state.botComposerVisible = true
                    state.botComposerFocusRevision &+= 1
                },
                onOpenFirstTerminal: {
                    let target = bot.targetNodeIDs.first ?? activeNode.id
                    botStore.attachNode(target, to: bot.id)
                    model.selectWorkbenchBot(bot.id, in: ownerWindow)
                }
            )
        } else {
            WorkbenchPureTerminalEmptyView(
                node: activeNode,
                onOpenTerminal: {
                    model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow)
                }
            )
        }
    }

    private var inlineReconnectBanner: (message: String, isError: Bool, reconnect: () -> Void)? {
        if let remote = activeRemoteTerminal, !remote.isDemo {
            let pane = remote.splitContainer.displaySession
            if pane.tabState.status == .failed {
                let detail = pane.message.trimmingCharacters(in: .whitespacesAndNewlines)
                return (
                    detail.isEmpty ? "与 \(activeNode.name) 的连接已失败" : "连接失败：\(detail)",
                    true,
                    { pane.start(focusOnConnect: true) }
                )
            }
            if pane.canvasState.hasStarted && pane.tabState.status == .ended {
                return (
                    "\(activeNode.name) 终端会话已断开",
                    false,
                    { pane.start(focusOnConnect: true) }
                )
            }
        }
        return nil
    }

    private func buildMachineTabs(for bot: WorkbenchBot) -> [WorkbenchBotMachineTab] {
        let selectedID = bot.activeSessionID ?? bot.sessionIDs.first
        return bot.sessionIDs.compactMap { sid in
            guard let nid = model.nodeID(forSessionID: sid) else { return nil }
            let nodeName = nodes.first(where: { $0.id == nid })?.name ?? "终端"
            var isRunning = false
            var isCompleted = false
            var isFailed = false
            if let remote = model.session(byTabID: sid) {
                isRunning = remote.tabActivityState == .runningCommand || remote.tabActivityState == .connecting
                isCompleted = remote.splitContainer.anyCompletedUnreadTask || (!isRunning && remote.status == .connected)
                isFailed = remote.status == .failed || remote.tabActivityState == .abnormal
            } else if let local = sharedState.localSessions.first(where: { $0.id == sid }) {
                isRunning = local.turnState == .working
                isCompleted = local.turnState == .completed || local.hasCompletedUnreadTask
                isFailed = local.turnState == .failed
            }
            return WorkbenchBotMachineTab(
                id: sid,
                nodeID: nid,
                nodeName: nodeName,
                isRunning: isRunning,
                isCompleted: isCompleted,
                isFailed: isFailed,
                isSelected: sid == selectedID
            )
        }
    }
}
