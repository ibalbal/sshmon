import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    static let minimumBotSplitStageWidth: CGFloat = 860

    func mainStage(
        bot: WorkbenchBot?,
        orchStore: OrchestrationWorkbenchStore,
        sidebarShown: Bool,
        stageWidth: CGFloat,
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
        let canSplit = stageWidth >= Self.minimumBotSplitStageWidth

        return VStack(spacing: 0) {
            if let bot {
                botHeader(for: bot, canSplit: canSplit)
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

            if bot == nil || !state.botStageMode.isConversation, let banner = inlineReconnectBanner {
                WorkbenchTerminalInlineReconnectBanner(
                    message: banner.message,
                    isError: banner.isError,
                    onReconnect: banner.reconnect
                )
            }

            if let bot {
                botMainBody(bot: bot, stageWidth: stageWidth, canSplit: canSplit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                terminalCanvasSlot(sessionID: activeSessionItem?.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if bot == nil && (state.terminalCmdKBarVisible || state.pinTerminalAIBar) {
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
                            existingSessionID: activeSessionItem?.id,
                            in: ownerWindow
                        )
                    },
                    onTogglePin: {
                        state.pinTerminalAIBar.toggle()
                        state.persistPinTerminalAIBar(to: model.defaults, isDemo: model.isDemo)
                        if state.pinTerminalAIBar { state.terminalCmdKBarVisible = true }
                    },
                    onDismiss: { state.terminalCmdKBarVisible = false }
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
                detectedCLIs: activeNode.isLocal
                    ? quotaCoordinator.localDetectedCLIs
                    : botStore.detectedCLIs(for: activeNode.id),
                isRefreshingQuota: quotaCoordinator.isRefreshing,
                isProbingCLIs: activeNode.isLocal
                    ? quotaCoordinator.isProbingCLIs
                    : botStore.probingNodeIDs.contains(activeNode.id),
                activeBot: bot,
                globalAutonomyDefaults: botStore.globalDefaults,
                suggestedAlternateEngine: suggestedAlt,
                quotaPopoverPresented: $state.quotaPopoverPresented,
                onRefreshQuota: {
                    Task { @MainActor in
                        await quotaCoordinator.refresh(nodeID: activeNode.isLocal ? "local" : activeNode.id.uuidString, force: true)
                        if !activeNode.isLocal {
                            await botStore.refreshDiscovery(for: activeNode.id, force: true)
                        }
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

    private func botHeader(for bot: WorkbenchBot, canSplit: Bool) -> some View {
        WorkbenchBotHeaderBar(
            bot: bot,
            stageMode: state.botStageMode,
            unreadConversationCount: botStore.unreadConversationCount(for: bot.id),
            isSplitVisible: state.botSplitTerminalVisible && canSplit,
            canSplit: canSplit,
            machineTabs: buildMachineTabs(for: bot),
            availableNodes: nodes,
            detectedCLIsForNode: { botStore.detectedCLIs(for: $0) },
            onProbeNode: { nid in
                Task { @MainActor in await botStore.refreshDiscovery(for: nid) }
            },
            onSelectConversation: {
                model.switchBotToConversation(botID: bot.id, in: ownerWindow)
            },
            onSelectSession: { sid in
                model.switchBotActiveSession(botID: bot.id, sessionID: sid, in: ownerWindow)
            },
            onOpenChildCLI: { draft in
                let targetName = model.nodeName(for: draft.nodeID)
                if let sid = botStore.openChildCLITerminal(
                    for: bot.id,
                    nodeID: draft.nodeID,
                    engine: draft.engine,
                    workingDirectory: draft.workingDirectory,
                    initialPrompt: draft.initialPrompt,
                    resumePrimaryRef: draft.resumePrimaryRef,
                    nodeName: targetName
                ) {
                    model.switchBotActiveSession(botID: bot.id, sessionID: sid, in: ownerWindow)
                }
            },
            onToggleSplit: {
                model.toggleBotSplitTerminal(for: bot.id, in: ownerWindow)
            },
            onOpenStepsGraph: { model.openWorkbenchOrchestration(.dagCanvas) },
            onOpenDiff: {
                model.openWorkbenchCompanionTab(activeNode.isLocal ? .diff : .timeline, in: ownerWindow)
            },
            onRequestEditDirectory: { state.botDirectoryEditTargetID = bot.id },
            onRequestRename: { state.botRenameTargetID = bot.id },
            onArchiveBot: {
                botStore.archiveBot(bot.id)
                if state.selectedBotID == bot.id { state.selectedBotID = nil }
            },
            onRetryNow: { botStore.retryBotNow(bot.id) },
            onSwitchEngine: { botStore.switchBotEngineNow(bot.id, to: $0) },
            onCancelResume: { botStore.cancelResumeTask(bot.id) }
        )
    }

    @ViewBuilder
    private func botMainBody(bot: WorkbenchBot, stageWidth: CGFloat, canSplit: Bool) -> some View {
        switch state.botStageMode {
        case .conversation:
            if state.botSplitTerminalVisible, canSplit,
               let splitSID = bot.activeSessionID ?? bot.sessionIDs.first {
                let leftWidth = max(380, floor(stageWidth * 0.52))
                HStack(spacing: 0) {
                    botConversationColumn(bot: bot, canSplit: canSplit)
                        .frame(width: leftWidth)
                        .clipped()
                    AirTTYPalette.Border.divider.frame(width: 1)
                    botChildTerminalPane(bot: bot, sessionID: splitSID, isSplitPane: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            } else {
                botConversationColumn(bot: bot, canSplit: canSplit)
            }

        case .terminal(let sid):
            if bot.sessionIDs.contains(sid) {
                botChildTerminalPane(bot: bot, sessionID: sid, isSplitPane: false)
            } else {
                botConversationColumn(bot: bot, canSplit: canSplit)
                    .onAppear { state.botStageMode = .conversation }
            }
        }
    }

    private func botConversationColumn(bot: WorkbenchBot, canSplit: Bool) -> some View {
        let primaryName = model.nodeName(for: bot.primaryNodeID)
        let primaryCLIs = botStore.detectedCLIs(for: bot.primaryNodeID)
        return VStack(spacing: 0) {
            WorkbenchBotConversationView(
                bot: bot,
                primaryNodeName: primaryName,
                detectedCLIs: primaryCLIs,
                isProbingPrimary: botStore.probingNodeIDs.contains(bot.primaryNodeID),
                nodeNameResolver: { model.nodeName(for: $0) },
                canSplit: canSplit,
                onSendSuggestion: { text in
                    _ = botStore.sendConversationMessage(text, for: bot.id)
                },
                onOpenInteractiveCLI: {
                    model.openOrFocusBotChildCLI(botID: bot.id, openInSplit: false, in: ownerWindow)
                },
                onViewTerminal: { sid in
                    model.openOrFocusBotChildCLI(botID: bot.id, preferredSessionID: sid, openInSplit: false, in: ownerWindow)
                },
                onSplitTerminal: { sid in
                    model.openOrFocusBotChildCLI(botID: bot.id, preferredSessionID: sid, openInSplit: true, in: ownerWindow)
                },
                onOpenRemoteTerminal: {
                    _ = model.workbenchRouter.openTerminal(for: bot.primaryNodeID, in: ownerWindow)
                },
                onRetryQuota: { botStore.retryBotNow(bot.id) },
                onSwitchEngineQuota: { botStore.switchBotEngineNow(bot.id, to: $0) },
                onCancelQuota: { botStore.cancelResumeTask(bot.id) },
                onOpenDiff: {
                    model.openWorkbenchCompanionTab(activeNode.isLocal ? .diff : .timeline, in: ownerWindow)
                },
                onArchiveBot: {
                    botStore.archiveBot(bot.id)
                    if state.selectedBotID == bot.id { state.selectedBotID = nil }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if state.botComposerVisible {
                WorkbenchBotInstructionBar(
                    bot: bot,
                    primaryNodeName: primaryName,
                    detectedCLIs: primaryCLIs,
                    globalDefaults: botStore.globalDefaults,
                    isRunningTurn: botStore.isRunningTurn(bot.id),
                    focusRevision: state.botComposerFocusRevision,
                    onSend: { text in
                        _ = botStore.sendConversationMessage(text, for: bot.id)
                    },
                    onStop: { botStore.cancelActiveTurn(for: bot.id) },
                    onChangeApprovalMode: { botStore.updateApprovalMode($0, for: bot.id) },
                    onChangeQuotaStrategy: { botStore.updateQuotaStrategy($0, for: bot.id) },
                    onChangePreferredEngine: { engine in
                        botStore.updateQuotaStrategy(bot.policy.quotaStrategy, preferredEngine: engine, for: bot.id)
                        botStore.updateActiveEngine(engine, for: bot.id)
                    },
                    onCollapse: { state.botComposerVisible = false }
                )
            }
        }
        .task(id: bot.primaryNodeID) {
            await botStore.refreshDiscovery(for: bot.primaryNodeID)
        }
    }

    @ViewBuilder
    func terminalCanvasSlot(sessionID: UUID?) -> some View {
        if let sid = sessionID, let remoteSession = model.session(byTabID: sid),
           let hostState = model.states[remoteSession.server.id] {
            WorkbenchRemoteTerminalStageHost(
                session: remoteSession,
                hostState: hostState,
                tabs: model.sessions(for: hostState.server.id),
                availableServers: model.orderedDockServers,
                toggleSFTP: { model.workbenchRouter.toggleInspectorTab(.files, in: ownerWindow) },
                selectTab: { model.selectWorkbenchSession(nodeID: hostState.server.id, sessionID: $0, in: ownerWindow) },
                closeTab: { model.requestCloseWorkbenchRemoteTab($0, in: ownerWindow) },
                addSameServerTab: { model.workbenchRouter.openInstantShell(on: hostState.server.id, in: ownerWindow) },
                openTabInCurrentDirectory: { model.workbenchRouter.openTabInCurrentDirectory(in: ownerWindow, fromSessionID: $0) },
                openServerTab: { model.selectWorkbenchNode($0, in: ownerWindow) },
                stepSession: { model.workbenchRouter.stepActiveSession(by: $0, in: ownerWindow) },
                selectSessionIndex: { model.workbenchRouter.selectSession(atShortcutIndex: $0, in: ownerWindow) },
                connect: {
                    if let window = ownerWindow?.window ?? state.windowController?.window {
                        remoteSession.activate(in: window, focus: true)
                    }
                }
            )
            .equatable()
        } else if let sid = sessionID, let localPTY = model.localPTYSession(for: sid) {
            WorkbenchLocalTerminalPane(
                activeSession: localPTY,
                onRestartSession: { model.restartLocalPTYSession(localPTY.id) }
            )
            .equatable()
        } else {
            WorkbenchPureTerminalEmptyView(
                node: activeNode,
                onOpenTerminal: { model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow) }
            )
        }
    }

    private var inlineReconnectBanner: (message: String, isError: Bool, reconnect: () -> Void)? {
        if let remote = activeRemoteTerminal, !remote.isDemo {
            let pane = remote.splitContainer.displaySession
            if pane.tabState.status == .failed {
                let detail = pane.message.trimmingCharacters(in: .whitespacesAndNewlines)
                return (detail.isEmpty ? "与 \(activeNode.name) 的连接已失败" : "连接失败：\(detail)", true, { pane.start(focusOnConnect: true) })
            }
            if pane.canvasState.hasStarted && pane.tabState.status == .ended {
                return ("\(activeNode.name) 终端会话已断开", false, { pane.start(focusOnConnect: true) })
            }
        }
        return nil
    }
}
