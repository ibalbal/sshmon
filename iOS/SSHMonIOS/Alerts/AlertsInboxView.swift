import SwiftUI
import SSHMonShared

struct AlertsInboxView: View {
    private enum EventFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case active = "未恢复"
        case recovered = "已恢复"
        var id: String { rawValue }
    }

    @Environment(MobileAppModel.self) private var model
    @Environment(AlertStore.self) private var alertStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var push = PushNotificationCoordinator.shared

    @State private var showingPolicySheet = false
    @State private var eventFilter: EventFilter = .all
    @State private var readFeedbackTrigger = 0

    private var filteredEvents: [MobileAlertEventItem] {
        switch eventFilter {
        case .all:
            return alertStore.alertEvents
        case .active:
            return alertStore.alertEvents.filter(\.isTriggered)
        case .recovered:
            return alertStore.alertEvents.filter { !$0.isTriggered }
        }
    }

    private var todayEvents: [MobileAlertEventItem] {
        filteredEvents.filter { AlertTimeFormat.isToday($0.eventDate) }
    }

    private var earlierEvents: [MobileAlertEventItem] {
        filteredEvents.filter { !AlertTimeFormat.isToday($0.eventDate) }
    }

    private var rulesSummaryText: String {
        let rules = alertStore.alertRules
        let cpu = Int(rules.cpuThreshold.rounded())
        let mem = Int(rules.memoryThreshold.rounded())
        let disk = Int(rules.diskThreshold.rounded())
        let offlineMins = max(1, Int((Double(rules.offlineSeconds) / 60.0).rounded()))
        if cpu == mem && mem == disk {
            return "规则：CPU / 内存 / 磁盘 ≥ \(cpu)%，离线 ≥ \(offlineMins) 分钟"
        }
        return "规则：CPU ≥ \(cpu)% · 内存 ≥ \(mem)% · 磁盘 ≥ \(disk)%，离线 ≥ \(offlineMins) 分钟"
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredEvents.isEmpty {
                    emptyInboxState
                } else {
                    List {
                        if !todayEvents.isEmpty {
                            Section("今天") {
                                ForEach(todayEvents) { event in
                                    alertRowButton(event)
                                }
                            }
                        }

                        if !earlierEvents.isEmpty {
                            Section {
                                ForEach(earlierEvents) { event in
                                    alertRowButton(event)
                                }
                            } header: {
                                Text("更早")
                            } footer: {
                                footerText
                            }
                        } else {
                            Section {} footer: {
                                footerText
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.groupedBackground.ignoresSafeArea())
                    .motionAware(MobileMotion.content, value: filteredEvents.map(\.id))
                    .refreshable {
                        await model.refreshAlertsData()
                    }
                }
            }
            .navigationTitle("告警")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        ForEach(EventFilter.allCases) { item in
                            Button {
                                eventFilter = item
                            } label: {
                                if eventFilter == item {
                                    Label(item.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(item.rawValue)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: eventFilter == .all
                              ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                            .font(MobileType.headline)
                    }
                    .accessibilityLabel("筛选告警：\(eventFilter.rawValue)")

                    Button("规则") {
                        showingPolicySheet = true
                    }
                    .font(MobileType.bodyStrong)
                }
            }
            .sensoryFeedback(.selection, trigger: readFeedbackTrigger)
            .task {
                await push.refreshAuthorizationStatus()
                await model.refreshAlertsData()
            }
            .sheet(isPresented: $showingPolicySheet) {
                AlertPolicySheet()
            }
        }
    }

    private func alertRowButton(_ event: MobileAlertEventItem) -> some View {
        Button {
            if let uuid = event.parsedHostUUID {
                model.selectedTab = .dashboard
                model.dashboardPath = [uuid]
            }
        } label: {
            AlertRow(event: event, isRead: alertStore.isRead(event.id))
        }
        .buttonStyle(.plain)
        .listRowBackground(MobilePalette.surface)
        .motionAwareTransition(.push(from: .top))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !alertStore.isRead(event.id) {
                Button {
                    alertStore.markAsRead(event.id)
                    readFeedbackTrigger += 1
                } label: {
                    Label("标记已读", systemImage: "envelope.open")
                }
                .tint(MobilePalette.pulse)
            }
        }
    }

    private var footerText: some View {
        Text("点按任意告警跳到该主机详情 · \(rulesSummaryText)")
            .font(MobileType.caption)
            .foregroundStyle(MobilePalette.muted)
            .padding(.top, 4)
    }

    private var emptyInboxState: some View {
        ContentUnavailableView {
            Label {
                Text(eventFilter == .all ? "一切正常" : "暂无\(eventFilter.rawValue)告警")
            } icon: {
                if reduceMotion {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(MobilePalette.pulse)
                } else {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(MobilePalette.pulse)
                        .symbolEffect(.pulse)
                }
            }
        } description: {
            Text(rulesSummaryText)
        } actions: {
            if eventFilter != .all {
                Button("显示全部") {
                    eventFilter = .all
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All 3 Alert States, Dark & Light)

#if DEBUG
@MainActor
private struct AlertsInboxPreviewHost: View {
    let model: MobileAppModel

    init(events: [MobileAlertEventItem], readIDs: Set<String> = []) {
        let m = MobileAppModel(autoBootstrap: false)
        m.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), isDemoMode: false)
        m.alertStore.configureForPreview(events: events, readIDs: readIDs)
        self.model = m
    }

    var body: some View {
        AlertsInboxView()
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.watchBridge)
    }
}

#Preview("告警 · 一切正常 深色") {
    AlertsInboxPreviewHost(events: []).preferredColorScheme(.dark)
}

#Preview("告警 · 一切正常 浅色") {
    AlertsInboxPreviewHost(events: []).preferredColorScheme(.light)
}

#Preview("告警 · 今天与更早 深色") {
    AlertsInboxPreviewHost(
        events: AlertStore.demoAlertEvents(),
        readIDs: [AlertStore.demoHistoricalReadEventID]
    ).preferredColorScheme(.dark)
}

#Preview("告警 · 今天与更早 浅色") {
    AlertsInboxPreviewHost(
        events: AlertStore.demoAlertEvents(),
        readIDs: [AlertStore.demoHistoricalReadEventID]
    ).preferredColorScheme(.light)
}

#Preview("告警 · 只有恢复事件 深色") {
    AlertsInboxPreviewHost(
        events: AlertStore.demoAlertEvents().filter { !$0.isTriggered }
    ).preferredColorScheme(.dark)
}

#Preview("告警 · 只有恢复事件 浅色") {
    AlertsInboxPreviewHost(
        events: AlertStore.demoAlertEvents().filter { !$0.isTriggered }
    ).preferredColorScheme(.light)
}
#endif
