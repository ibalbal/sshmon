import SSHMonCore
import SSHMonShared
import SwiftUI

/// Default iPhone launch tab (`待处理`): high-signal pending approvals, Autopilot acceptance summaries,
/// inline one-sentence Autopilot goal input bar (text + keyboard dictation ready), and
/// 「最近活跃终端」 quick-reattach list so an empty inbox is never a dead blank screen.
struct CockpitInboxView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(AlertStore.self) private var alertStore
    @Environment(CockpitInboxStore.self) private var cockpitStore

    @State private var showingNewSessionSheet = false
    @State private var pendingPresentAfterSheet = false
    @State private var persistedRecords: [PersistentPTYSessionRecord] = []

    private var recoverableRecords: [PersistentPTYSessionRecord] {
        let openPTYIDs = Set(terminalStore.sessions.map(\.ptySessionID).filter { !$0.isEmpty })
        return persistedRecords.filter { !openPTYIDs.contains($0.ptySessionID) }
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
                    if !cockpitStore.feedbackMessage.isEmpty {
                        statusBanner(cockpitStore.feedbackMessage, tint: MobilePalette.pulse, icon: "checkmark.circle.fill")
                    }
                    if !cockpitStore.lastError.isEmpty {
                        statusBanner(cockpitStore.lastError, tint: MobilePalette.coral, icon: "exclamationmark.circle.fill")
                    }

                    CockpitAutopilotPromptBar(
                        text: $bindableCockpit.autopilotPromptDraft,
                        isDispatching: cockpitStore.isDispatchingAutopilot,
                        targetNodeName: defaultAutopilotNode.name,
                        onSubmit: triggerAutopilotDispatch
                    )

                    if cockpitStore.pendingApprovals.isEmpty && cockpitStore.actionableSummaryCount == 0 {
                        quietInboxCard
                    }

                    if !cockpitStore.pendingApprovals.isEmpty {
                        sectionHeader(
                            "待拍板审批 · \(cockpitStore.pendingApprovals.count)",
                            tint: cockpitStore.highRiskPendingCount > 0 ? MobilePalette.coral : MobilePalette.amber
                        )
                        VStack(spacing: 10) {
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
                            }
                        }
                    }

                    if !cockpitStore.autopilotSummaries.isEmpty {
                        sectionHeader("Autopilot 验收摘要 · \(cockpitStore.autopilotSummaries.count)", tint: MobilePalette.pulse)
                        VStack(spacing: 10) {
                            ForEach(cockpitStore.autopilotSummaries) { summary in
                                CockpitAutopilotCard(
                                    summary: summary,
                                    onInspectDiff: { cockpitStore.selectedAutopilotForDiff = summary },
                                    onOpenTerminal: {
                                        model.openTerminalFromIdentifier(sessionID: summary.sessionID, nodeID: summary.nodeID)
                                    },
                                    onConfirmDelivery: { cockpitStore.confirmAutopilotDelivery(runID: summary.id) }
                                )
                            }
                        }
                    }

                    alertsCompactSection

                    CockpitRecentTerminalsSection(
                        sessions: terminalStore.sessions,
                        recoverableRecords: recoverableRecords,
                        quickLaunchHosts: quickLaunchHosts,
                        onShowAllTerminals: { model.selectedTab = .terminal },
                        onSelectSession: { sid in
                            terminalStore.selectedSessionID = sid
                            model.isPresentingTerminal = true
                        },
                        onReattachRecord: { rec in _ = model.reattachPersistedPTYSession(rec) },
                        onOpenHost: { hid in _ = model.openTerminalForHost(hid) },
                        onNewSession: { showingNewSessionSheet = true }
                    )
                }
                .padding(.horizontal, MobileMetrics.horizontalPadding)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(MobilePalette.background.ignoresSafeArea())
            .navigationTitle("待处理")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewSessionSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                    }
                    .accessibilityLabel("新建终端会话")
                }
            }
            .refreshable {
                persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
                await model.refreshCockpitInbox()
                await model.refreshAlertsData()
                await model.refreshSnapshotsOnce()
            }
            .onAppear {
                cockpitStore.pruneExpiredApprovals()
                persistedRecords = PersistentPTYSessionStore.shared.activeRecords()
            }
            .sheet(isPresented: $showingNewSessionSheet, onDismiss: {
                if pendingPresentAfterSheet {
                    pendingPresentAfterSheet = false
                    model.isPresentingTerminal = true
                }
            }) {
                NewTerminalSessionSheet(hostedInsideCover: false) {
                    pendingPresentAfterSheet = true
                }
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
            VStack(alignment: .leading, spacing: 2) {
                Text("全部已处理")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                Text("策略预设 \(cockpitStore.autoApprovalPreset.rawValue) · 已静默放行 \(cockpitStore.autoApprovedAuditCount) 项安全操作")
                    .font(MobileType.caption)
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
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(unreadTriggeredAlerts.isEmpty ? MobilePalette.secondary : MobilePalette.amber)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unreadTriggeredAlerts.first.map { "\($0.hostName) · \($0.message)" } ?? "系统监控告警记录")
                            .font(MobileType.subheadlineStrong)
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        Text(unreadTriggeredAlerts.isEmpty ? "当前无未读异常" : "共 \(unreadTriggeredAlerts.count) 条待查看告警")
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .serverCard()
            }
            .buttonStyle(.plain)
        }
    }

    private func sectionHeader(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(MobileType.footnoteStrong)
            .foregroundStyle(tint)
            .padding(.leading, 4)
    }

    private func statusBanner(_ message: String, tint: Color, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
            Text(message)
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
