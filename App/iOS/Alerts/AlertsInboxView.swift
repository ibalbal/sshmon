import SwiftUI
import SSHMonShared

struct AlertsInboxView: View {
    private enum EventFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case active = "未恢复"
        case recovered = "已恢复"
        var id: String { rawValue }
    }

    var embedsNavigationStack: Bool = true

    @Environment(MobileAppModel.self) private var model
    @Environment(AlertStore.self) private var alertStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var push: PushNotificationCoordinator { .shared }

    @State private var showingPolicySheet = false
    @State private var eventFilter: EventFilter = .all
    @State private var readFeedbackTrigger = 0

    private var activeCount: Int {
        alertStore.alertEvents.filter(\.isTriggered).count
    }

    private var filteredEvents: [MobileAlertEventItem] {
        switch eventFilter {
        case .all: return alertStore.alertEvents
        case .active: return alertStore.alertEvents.filter(\.isTriggered)
        case .recovered: return alertStore.alertEvents.filter { !$0.isTriggered }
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
            return "阈值 ≥ \(cpu)% · 离线 ≥ \(offlineMins)m"
        }
        return "CPU ≥ \(cpu)% · MEM ≥ \(mem)% · DSK ≥ \(disk)% · 离线 ≥ \(offlineMins)m"
    }

    var body: some View {
        if embedsNavigationStack {
            NavigationStack {
                inboxBodyContent
            }
        } else {
            inboxBodyContent
        }
    }

    private var inboxBodyContent: some View {
            Group {
                if filteredEvents.isEmpty {
                    emptyInboxState
                } else {
                    List {
                        if activeCount > 0 {
                            Section {
                                activeSummaryRow
                                    .listRowBackground(MobilePalette.surface)
                                    .listRowInsets(EdgeInsets())
                            }
                        }

                        if !todayEvents.isEmpty {
                            Section {
                                ForEach(todayEvents) { event in
                                    alertRowButton(event)
                                }
                            } header: {
                                Text("今天")
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .textCase(nil)
                            }
                        }

                        if !earlierEvents.isEmpty {
                            Section {
                                ForEach(earlierEvents) { event in
                                    alertRowButton(event)
                                }
                            } header: {
                                Text("更早")
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .textCase(nil)
                            } footer: {
                                footerText
                            }
                        } else {
                            Section {
                                EmptyView()
                            } footer: {
                                footerText
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .listSectionSpacing(16)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.background.ignoresSafeArea())
                    .motionAware(MobileMotion.springInteractive, value: filteredEvents.map(\.id))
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
                                let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                                withAnimation(anim) { eventFilter = item }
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

    private var activeSummaryRow: some View {
        let showingActive = eventFilter == .active
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(activeCount) 条活跃告警")
                    .font(MobileType.headline)
                    .foregroundStyle(MobilePalette.text)
                Text(rulesSummaryText)
                    .font(MobileType.monoCaption)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                withAnimation(anim) {
                    eventFilter = showingActive ? .all : .active
                }
            } label: {
                Text(showingActive ? "显示全部" : "仅看未恢复")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.accentText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(MobilePalette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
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
        .listRowSeparatorTint(MobilePalette.line)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
        .motionAwareTransition(.push(from: .top))
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !alertStore.isRead(event.id) {
                Button {
                    alertStore.markAsRead(event.id)
                    readFeedbackTrigger += 1
                } label: {
                    Label("标记已读", systemImage: "envelope.open")
                }
                .tint(MobilePalette.accent)
            }
        }
    }

    private var footerText: some View {
        Text("点按告警直达主机 · 左滑标记已读")
            .font(MobileType.monoMicro)
            .foregroundStyle(MobilePalette.muted)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 4)
            .padding(.bottom, 20)
    }

    private var emptyInboxState: some View {
        ContentUnavailableView {
            Label {
                Text(eventFilter == .all ? "一切正常" : "暂无\(eventFilter.rawValue)告警")
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(MobilePalette.pulse)
                    .symbolEffect(.pulse, isActive: !reduceMotion)
            }
        } description: {
            Text(rulesSummaryText)
        } actions: {
            if eventFilter != .all {
                Button("显示全部") {
                    let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                    withAnimation(anim) { eventFilter = .all }
                }
                .buttonStyle(.bordered)
                .tint(MobilePalette.accentText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobilePalette.background.ignoresSafeArea())
    }
}

#if DEBUG
@MainActor
private struct AlertsInboxPreviewHost: View {
    let model: MobileAppModel
    init(events: [MobileAlertEventItem], readIDs: Set<String> = []) {
        let m = MobileAppModel(autoBootstrap: false, terminalAppearanceStore: .makeIsolated())
        m.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), isDemoMode: false)
        m.alertStore.configureForPreview(events: events, readIDs: readIDs)
        self.model = m
    }
    var body: some View {
        AlertsInboxView()
            .environment(model).environment(model.authStore).environment(model.fleetStore)
            .environment(model.terminalStore).environment(model.alertStore)
    }
}

#Preview("告警 · 深色") {
    AlertsInboxPreviewHost(events: AlertStore.demoAlertEvents(), readIDs: [AlertStore.demoHistoricalReadEventID]).preferredColorScheme(.dark)
}
#Preview("告警 · 浅色") {
    AlertsInboxPreviewHost(events: AlertStore.demoAlertEvents(), readIDs: [AlertStore.demoHistoricalReadEventID]).preferredColorScheme(.light)
}
#endif
