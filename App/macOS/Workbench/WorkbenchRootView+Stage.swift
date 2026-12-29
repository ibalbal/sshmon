import SSHMonCore
import SwiftUI

extension WorkbenchRootView {
    func mainStage(
        stage: WorkbenchStageContent,
        bot: WorkbenchBot?,
        orchStore: OrchestrationPanelState,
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
        let canSplit = WorkbenchStageResolution.canSplitBotStage(stageWidth: state.stageWidth)

        return GeometryReader { stageGeometry in
            VStack(spacing: 0) {
                NetdNoticeCallout(mesh: model.meshController, presentation: .workbenchStrip)

                if let bot {
                    botHeader(for: bot, stage: stage, canSplit: canSplit)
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
                        store: model.autopilotPanel(for: state),
                        model: model,
                        state: state,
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

                if stage.remoteTabID != nil, let banner = inlineReconnectBanner {
                    WorkbenchTerminalInlineReconnectBanner(
                        message: banner.message,
                        isError: banner.isError,
                        command: banner.command
                    )
                }

                stageBody(for: stage, canSplit: canSplit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) {
                        if state.copilotBarVisible && model.copilotCoordinator.preferences.isEnabled {
                            MacCopilotBarView(
                                coordinator: model.copilotCoordinator,
                                attachment: model.activeCopilotAttachment(in: state),
                                model: model,
                                ownerWindow: ownerWindow,
                                focusRevision: state.copilotBarFocusRevision,
                                onDismiss: {
                                    state.copilotBarVisible = false
                                    model.copilotCoordinator.clearBarOutput()
                                }
                            )
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                        }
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
                                existingSessionID: stage.displayedTabID,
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
            .frame(width: stageGeometry.size.width, height: stageGeometry.size.height)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                model.updateWorkbenchStageWidth(newWidth, in: state)
            }
        }
    }

    @ViewBuilder
    private func stageBody(for stage: WorkbenchStageContent, canSplit: Bool) -> some View {
        switch stage {
        case .empty:
            WorkbenchPureTerminalEmptyView(
                node: activeNode,
                onOpenTerminal: { model.workbenchRouter.openInstantShell(on: activeNode.id, in: ownerWindow) }
            )
            .accessibilityIdentifier(WorkbenchStageAccessibility.emptyStageIdentifier)

        case .botConversation(let botID):
            if let bot = botStore.bot(id: botID) {
                botConversationColumn(bot: bot, canSplit: canSplit)
                    .accessibilityIdentifier(WorkbenchStageAccessibility.botConversationIdentifier(for: botID))
            }

        case .botSplit(let botID, let terminal):
            if let bot = botStore.bot(id: botID) {
                let leftWidth = max(380, floor(state.stageWidth * 0.52))
                HStack(spacing: 0) {
                    botConversationColumn(bot: bot, canSplit: canSplit)
                        .frame(width: leftWidth)
                        .clipped()
                    AirTTYPalette.Border.divider.frame(width: 1)
                    botChildTerminalPane(bot: bot, terminal: terminal, isSplitPane: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }

        case .botTerminal(let botID, let terminal):
            if let bot = botStore.bot(id: botID) {
                botChildTerminalPane(bot: bot, terminal: terminal, isSplitPane: false)
            }

        case .localTerminal, .remoteTerminal:
            if let terminal = stage.standaloneTerminal {
                terminalCanvasSlot(for: terminal)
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
    func terminalCanvasSlot(for terminal: WorkbenchStageTerminal) -> some View {
        let config: WorkbenchTerminalStageHost.Configuration? = {
            switch terminal {
            case .remote(let tabID, _):
                guard let remoteSession = model.session(byTabID: tabID),
                      let hostState = model.states[remoteSession.server.id] else {
                    return nil
                }
                return .remote(WorkbenchTerminalStageHost.RemoteConfiguration(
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
                    connect: { remoteSession.splitContainer.displaySession.start(focusOnConnect: true) }
                ))
            case .local(let sessionID, _):
                guard let tab = model.workbenchApp.localTabs[sessionID] else { return nil }
                return .local(tab: tab) { model.restartLocalPTYSession($0, in: ownerWindow) }
            }
        }()

        if let config {
            let copilotAttachment = model.activeCopilotAttachment(in: state)
            let inputTick = model.activeCopilotHostBinding(in: state)?.inputActivityTick ?? 0
            WorkbenchTerminalStageHost(configuration: config)
                .equatable()
                .overlay(alignment: .bottomLeading) {
                    if let copilotAttachment {
                        MacCopilotCanvasOverlaySlot(
                            coordinator: model.copilotCoordinator,
                            attachment: copilotAttachment,
                            inputTick: inputTick,
                            isSuppressedByBar: state.copilotBarVisible,
                            isDark: model.resolvedWorkbenchIsDark
                        )
                    }
                }
        }
    }

    private var inlineReconnectBanner: (message: String, isError: Bool, command: MacSessionCommand)? {
        guard let pane = activeRemoteTerminal?.splitContainer.displaySession,
              let command = pane.terminal.resumeCommand else { return nil }
        if pane.tabState.status == .failed {
            let detail = pane.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return (detail.isEmpty ? "与 \(activeNode.name) 的连接已失败" : "连接失败：\(detail)", true, command)
        }
        if pane.canvasState.hasStarted && pane.tabState.status == .ended {
            return ("\(activeNode.name) 终端会话已断开", false, command)
        }
        return nil
    }
}
