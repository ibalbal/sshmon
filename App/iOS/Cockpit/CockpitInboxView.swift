import SSHMonCore
import SSHMonShared
import SwiftUI

/// Default iPhone launch tab (`待处理`): high-signal pending approvals, Autopilot acceptance summaries,
/// inline one-sentence Autopilot goal input bar (text + keyboard dictation ready), and
/// unified two-group recent terminal recovery section backed by `MobileTerminalRecoveryControlling`.
struct CockpitInboxView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(AlertStore.self) private var alertStore
    @Environment(CockpitInboxStore.self) private var cockpitStore
    @Environment(CockpitOrchestrationStore.self) private var orchestrationStore

    @State private var showingNewSessionSheet = false
    @State private var pendingPresentAfterSheet = false
    @State private var refreshSuccessTrigger = 0
    @State private var refreshErrorTrigger = 0

    private var recovery: MobileTerminalRecoverySnapshot {
        TerminalRecoveryGrouping.deduplicated(terminalStore.recoverySnapshot)
    }

    private var unreadTriggeredAlerts: [MobileAlertEventItem] {
        alertStore.alertEvents.filter { $0.isTriggered && !alertStore.isRead($0.id) }
    }

    private var quickLaunchHosts: [HostSnapshot] {
        Array(fleetStore.mergedHosts.filter { !fleetStore.isHostOffline($0) }.prefix(4))
    }

    private var defaultAutopilotNode: (id: String?, name: String) {
        if let macPeer = authStore.remoteMeshPeers.first(where: {
            $0.node.online && $0.node.osType.lowercased().contains("darwin")
        }) {
            return (macPeer.node.id, macPeer.node.displayName)
        }
        return (nil, "This Mac")
    }

    var body: some View {
        @Bindable var bindableCockpit = cockpitStore

        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    feedbackBannersSection

                    CockpitAutopilotPromptBar(
                        text: $bindableCockpit.autopilotPromptDraft,
                        isDispatching: cockpitStore.isDispatchingAutopilot,
                        targetNodeName: defaultAutopilotNode.name,
                        onSubmit: triggerAutopilotDispatch
                    )

                    if cockpitStore.pendingApprovals.isEmpty
                        && orchestrationStore.pendingGates.isEmpty
                        && cockpitStore.actionableSummaryCount == 0 {
                        quietInboxCard
                            .motionAwareTransition(.opacity)
                    }

                    pendingApprovalsSection
                    pendingGatesSection
                    dagRunsSection
                    autopilotSummariesSection
                    aiopsCardsSection
                    alertsCompactSection
                    recentTerminalsSection
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 8)
                .padding(.bottom, 32)
                .motionAware(MobileMotion.springInteractive, value: cockpitStore.pendingApprovals.map(\.id))
                .motionAware(MobileMotion.springInteractive, value: orchestrationStore.pendingGates.map(\.id))
                .motionAware(MobileMotion.springInteractive, value: orchestrationStore.isHandoffBannerDismissed)
                .motionAware(MobileMotion.springSnappy, value: cockpitStore.feedbackMessage + orchestrationStore.feedbackMessage + cockpitStore.lastError + orchestrationStore.lastError)
            }
            .background(MobilePalette.background.ignoresSafeArea())
            .safeAreaInset(edge: .top, spacing: 0) {
                if let handoff = orchestrationStore.visibleHandoffSuggestion {
                    CockpitHandoffBanner(
                        suggestion: handoff,
                        onDismiss: { orchestrationStore.dismissHandoffBanner() },
                        onTriggerHandoff: { model.openTerminalFromIdentifier(sessionID: nil, nodeID: handoff.recommendedNodeId) }
                    )
                    .padding(.horizontal, MobileMetrics.horizontalPadding)
                    .padding(.vertical, 6)
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
            .motionAware(MobileMotion.springInteractive, value: orchestrationStore.isHandoffBannerDismissed)
            .navigationTitle("待处理")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewSessionSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新建终端会话")
                }
            }
            .task {
                await terminalStore.refreshRecoveryEntries()
            }
            .refreshable {
                await terminalStore.refreshRecoveryEntries()
                await model.refreshCockpitInbox()
                await model.refreshAlertsData()
                await model.refreshSnapshotsOnce()
                if cockpitStore.lastError.isEmpty && orchestrationStore.lastError.isEmpty {
                    refreshSuccessTrigger += 1
                } else {
                    refreshErrorTrigger += 1
                }
            }
            .sensoryFeedback(.success, trigger: refreshSuccessTrigger)
            .sensoryFeedback(.error, trigger: refreshErrorTrigger)
            .onAppear {
                cockpitStore.pruneExpiredApprovals()
                orchestrationStore.pruneExpiredGates()
            }
            .sheet(isPresented: $showingNewSessionSheet, onDismiss: {
                if pendingPresentAfterSheet {
                    pendingPresentAfterSheet = false
                    model.isPresentingTerminal = true
                }
            }) {
                NewTerminalSessionSheet(presentAfterDismissal: $pendingPresentAfterSheet)
            }
            .sheet(item: $bindableCockpit.quickReplyTarget) { item in
                CockpitQuickReplySheet(item: item)
            }
        }
    }

    private var quietInboxCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(MobilePalette.pulse)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("全部已处理")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("策略预设 \(cockpitStore.autoApprovalPreset.rawValue) · 已静默放行 \(cockpitStore.autoApprovedAuditCount) 项安全操作")
                    .font(MobileType.caption)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .serverCard()
    }

    private var alertsCompactSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !unreadTriggeredAlerts.isEmpty {
                sectionHeader("未读系统告警 · \(unreadTriggeredAlerts.count)", tint: MobilePalette.amber)
            }
            NavigationLink {
                AlertsInboxView(embedsNavigationStack: false)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: unreadTriggeredAlerts.isEmpty ? "bell" : "bell.badge.fill")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(unreadTriggeredAlerts.isEmpty ? MobilePalette.secondary : MobilePalette.amber)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unreadTriggeredAlerts.first.map { "\($0.hostName) · \($0.message)" } ?? "系统监控告警记录")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        Text(unreadTriggeredAlerts.isEmpty ? "当前无未读异常" : "共 \(unreadTriggeredAlerts.count) 条待查看告警")
                            .font(MobileType.caption)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .serverCard()
            }
            .buttonStyle(BentoCardPressStyle())
        }
    }

    @ViewBuilder
    private var feedbackBannersSection: some View {
        if !cockpitStore.feedbackMessage.isEmpty {
            statusBanner(cockpitStore.feedbackMessage, tint: MobilePalette.pulse, icon: "checkmark.circle.fill")
                .motionAwareTransition(MobileMotion.cardTransition)
        }
        if !orchestrationStore.feedbackMessage.isEmpty {
            statusBanner(orchestrationStore.feedbackMessage, tint: MobilePalette.pulse, icon: "checkmark.circle.fill")
                .motionAwareTransition(MobileMotion.cardTransition)
        }
        if !cockpitStore.lastError.isEmpty {
            statusBanner(cockpitStore.lastError, tint: MobilePalette.coral, icon: "exclamationmark.circle.fill")
                .motionAwareTransition(MobileMotion.cardTransition)
        }
        if !orchestrationStore.lastError.isEmpty {
            statusBanner(orchestrationStore.lastError, tint: MobilePalette.coral, icon: "exclamationmark.circle.fill")
                .motionAwareTransition(MobileMotion.cardTransition)
        }
    }

    @ViewBuilder
    private var pendingApprovalsSection: some View {
        if !cockpitStore.pendingApprovals.isEmpty {
            sectionHeader(
                "待拍板审批 · \(cockpitStore.pendingApprovals.count)",
                tint: cockpitStore.highRiskPendingCount > 0 ? MobilePalette.coral : MobilePalette.amber
            )
            VStack(spacing: 12) {
                ForEach(cockpitStore.pendingApprovals) { item in
                    CockpitApprovalCard(
                        item: item,
                        isSubmitting: cockpitStore.submittingApprovalIDs.contains(item.id),
                        onDeny: {
                            Task { _ = await model.submitCockpitApprovalDecision(item, allow: false) }
                        },
                        onApproveOnce: {
                            Task { _ = await model.submitCockpitApprovalDecision(item, allow: true, requestedScope: .once) }
                        },
                        onQuickReply: { cockpitStore.quickReplyTarget = item },
                        onOpenDetail: { cockpitStore.selectedApprovalForDetail = item }
                    )
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
        }
    }

    @ViewBuilder
    private var pendingGatesSection: some View {
        if !orchestrationStore.pendingGates.isEmpty {
            sectionHeader("待拍板决策门 · \(orchestrationStore.pendingGates.count)", tint: MobilePalette.amber)
            VStack(spacing: 12) {
                ForEach(orchestrationStore.pendingGates) { gate in
                    CockpitDecisionGateCard(
                        gate: gate,
                        isSubmitting: orchestrationStore.submittingGateIDs.contains(gate.id),
                        isAuthenticated: authStore.authBundle != nil,
                        isHighlighted: orchestrationStore.highlightedGateID == gate.id
                    ) { allow, option in
                        await model.submitDecisionGateDecision(gate, allow: allow, selectedOption: option)
                    }
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
        }
    }

    @ViewBuilder
    private var dagRunsSection: some View {
        if !orchestrationStore.dagRuns.isEmpty {
            sectionHeader("跨机 DAG 编排 · \(orchestrationStore.dagRuns.count)", tint: MobilePalette.accentText)
            VStack(spacing: 12) {
                ForEach(orchestrationStore.dagRuns) { run in
                    CockpitDAGProgressCard(run: run) {
                        orchestrationStore.selectedDAGRun = run
                    }
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
        }
    }

    @ViewBuilder
    private var autopilotSummariesSection: some View {
        if !cockpitStore.autopilotSummaries.isEmpty {
            sectionHeader("Autopilot 验收摘要 · \(cockpitStore.autopilotSummaries.count)", tint: MobilePalette.pulse)
            VStack(spacing: 12) {
                ForEach(cockpitStore.autopilotSummaries) { summary in
                    CockpitAutopilotCard(
                        summary: summary,
                        onInspectDiff: { cockpitStore.selectedAutopilotForDiff = summary },
                        onOpenTerminal: {
                            model.openTerminalFromIdentifier(sessionID: summary.sessionID, nodeID: summary.nodeID)
                        },
                        onConfirmDelivery: { cockpitStore.confirmAutopilotDelivery(runID: summary.id) }
                    )
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
        }
    }

    @ViewBuilder
    private var aiopsCardsSection: some View {
        if !orchestrationStore.aiopsCards.isEmpty {
            sectionHeader("AIOps 只读巡检 · \(orchestrationStore.aiopsCards.count)", tint: MobilePalette.cyan)
            VStack(spacing: 12) {
                ForEach(orchestrationStore.aiopsCards) { card in
                    CockpitAIOpsCard(card: card) {
                        orchestrationStore.selectedAIOpsCard = card
                    }
                    .motionAwareTransition(MobileMotion.cardTransition)
                }
            }
        }
    }

    private var recentTerminalsSection: some View {
        CockpitRecentTerminalsSection(
            activeEntries: recovery.activeEntries,
            historyEntries: recovery.historyEntries,
            quickLaunchHosts: quickLaunchHosts,
            onShowAllTerminals: { model.selectedTab = .terminal },
            onAttachActiveEntry: { entry in
                let action = TerminalRecoveryGrouping.openAction(for: entry, in: terminalStore.recoverySnapshot)
                Task {
                    switch action {
                    case .attachActive(let target):
                        if await terminalStore.attachActiveEntry(target, presentWorkspace: true) != nil {
                            model.isPresentingTerminal = true
                        }
                    case .openHistory(let history):
                        if await terminalStore.openHistoryEntry(history, presentWorkspace: true) != nil {
                            model.isPresentingTerminal = true
                        }
                    case .none:
                        break
                    }
                }
            },
            onOpenHistoryEntry: { entry in
                Task {
                    if await terminalStore.openHistoryEntry(entry, presentWorkspace: true) != nil {
                        model.isPresentingTerminal = true
                    }
                }
            },
            onOpenHost: { hid in _ = model.openTerminalForHost(hid) },
            onNewSession: { showingNewSessionSheet = true }
        )
    }

    private func sectionHeader(_ title: LocalizedStringKey, tint: Color) -> some View {
        Text(title)
            .font(MobileType.footnoteStrong)
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.leading, 4)
    }

    private func statusBanner(_ message: String, tint: Color, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(MobileType.footnoteStrong)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func triggerAutopilotDispatch() {
        let target = defaultAutopilotNode
        Task {
            await cockpitStore.dispatchAutopilotGoal(
                targetNodeID: target.id,
                targetNodeName: target.name,
                authBundle: authStore.authBundle,
                apiClient: model.apiClient
            )
        }
    }
}
