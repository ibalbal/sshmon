import SwiftUI
import UserNotifications

struct MobileAlertsView: View {
    private enum EventFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case triggered = "触发中"
        case recovered = "已恢复"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var push = PushNotificationCoordinator.shared
    @State private var showingPolicySheet = false
    @State private var eventFilter: EventFilter = .all

    private var filteredEvents: [MobileAlertEventItem] {
        switch eventFilter {
        case .all:
            return model.alertEvents
        case .triggered:
            return model.alertEvents.filter(\.isTriggered)
        case .recovered:
            return model.alertEvents.filter { !$0.isTriggered }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: model.triggeredAlertCount > 0 ? MobilePalette.amber : MobilePalette.pulse)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        topHeader
                        policyStatusSummaryStrip

                        if !model.alertEvents.isEmpty {
                            eventFilterStrip
                        }

                        if filteredEvents.isEmpty {
                            emptyEventsCard
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(filteredEvents) { ev in
                                    AlertEventCard(
                                        event: ev,
                                        onOpenDetail: { uuid in
                                            model.selectedTab = .dashboard
                                            model.dashboardPath = [uuid]
                                        },
                                        onOpenTerminal: { uuid in
                                            _ = model.openTerminalForHost(uuid)
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .refreshable {
                    await model.refreshAlertsData()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .task {
                await push.refreshAuthorizationStatus()
                await model.refreshAlertsData()
            }
            .sheet(isPresented: $showingPolicySheet) {
                AlertPolicySheet()
                    .environmentObject(model)
            }
        }
    }

    private var topHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    MobileSlashMark(color: model.triggeredAlertCount > 0 ? MobilePalette.amber : MobilePalette.pulse)
                        .frame(width: 16, height: 13)
                    Text("告警")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(model.triggeredAlertCount > 0 ? MobilePalette.amber : MobilePalette.mint)
                        .frame(width: 6, height: 6)
                    Text(model.triggeredAlertCount > 0 ? "\(model.triggeredAlertCount) 条活跃异常待处理" : "全部监控主机运行平稳")
                        .font(.system(size: 12))
                        .foregroundStyle(model.triggeredAlertCount > 0 ? MobilePalette.amber : MobilePalette.secondary)
                }
            }

            Spacer()

            Button {
                showingPolicySheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                    Text("策略与推送")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(MobilePalette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
                .foregroundStyle(MobilePalette.text)
            }
            .buttonStyle(.plain)
        }
    }

    private var policyStatusSummaryStrip: some View {
        Button {
            showingPolicySheet = true
        } label: {
            MobileGlassCard(cornerRadius: 16, padding: 12) {
                HStack(spacing: 10) {
                    Image(systemName: model.alertRules.enabled ? "bell.badge.fill" : "bell.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(model.alertRules.enabled ? MobilePalette.pulse : MobilePalette.muted)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.alertRules.enabled
                             ? String(format: "7×24 阈值 · CPU %.0f%% · 内存 %.0f%% · 盘 %.0f%%",
                                      model.alertRules.cpuThreshold,
                                      model.alertRules.memoryThreshold,
                                      model.alertRules.diskThreshold)
                             : "云端告警引擎已暂停")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)

                        Text(apnsSummarySubtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var apnsSummarySubtitle: String {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? "APNs 时效性推送已就绪" : "本机通知已授权 · 登录后自动绑定云端"
        case .denied:
            return "系统通知权限已关闭 · 点击调整"
        default:
            return "点击开启 APNs 实时告警横幅推送"
        }
    }

    private var eventFilterStrip: some View {
        HStack(spacing: 4) {
            ForEach(EventFilter.allCases) { item in
                let selected = eventFilter == item
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        eventFilter = item
                    }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6.5)
                        .background(selected ? MobilePalette.elevated : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3.5)
        .background(MobilePalette.surface.opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
    }

    private var emptyEventsCard: some View {
        MobileGlassCard(cornerRadius: 20, padding: 26) {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(MobilePalette.mint)
                Text(eventFilter == .triggered ? "当前无触发中的异常" : "暂无告警事件记录")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Text("当服务器资源越限或节点离线时，事件时间线将实时置顶展示。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MobilePalette.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct AlertEventCard: View {
    let event: MobileAlertEventItem
    let onOpenDetail: (UUID) -> Void
    let onOpenTerminal: (UUID) -> Void

    var body: some View {
        let active = event.isTriggered
        let accent = active ? MobilePalette.amber : MobilePalette.mint

        MobileGlassCard(cornerRadius: 17, tintGlow: active ? MobilePalette.amber : nil, padding: 13) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    Text(event.hostName)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(active ? "\(event.metricTitle) 告警" : "\(event.metricTitle) 已恢复")
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(accent)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Text(MobileFormat.shortTime(event.eventDate))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MobilePalette.muted)
                }

                if !event.message.isEmpty {
                    Text(event.message)
                        .font(.system(size: 12))
                        .foregroundStyle(MobilePalette.secondary)
                }

                if let uuid = event.parsedHostUUID {
                    HStack(spacing: 8) {
                        Button {
                            onOpenDetail(uuid)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chart.xyaxis.line")
                                    .font(.system(size: 10.5))
                                Text("查看仪表")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5.5)
                            .background(MobilePalette.elevated, in: Capsule())
                            .foregroundStyle(MobilePalette.text)
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            onOpenTerminal(uuid)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "terminal.fill")
                                    .font(.system(size: 10))
                                Text("一键排障")
                                    .font(.system(size: 11.5, weight: .bold))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5.5)
                            .background(active ? MobilePalette.warningFill : MobilePalette.elevated, in: Capsule())
                            .foregroundStyle(active ? MobilePalette.warningForeground : MobilePalette.text)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - On-Demand Alert Policy & APNs Sheet (Shared with Settings)

struct AlertPolicySheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var push = PushNotificationCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView {
                    VStack(spacing: 14) {
                        apnsSectionCard
                        thresholdRulesCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("告警策略与推送")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .task {
                await push.refreshAuthorizationStatus()
            }
        }
    }

    private var apnsSectionCard: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    MobileBentoHeader(icon: "bell.badge.fill", title: "APNS 时效性推送")
                    Spacer()
                    statusBadge
                }

                if !push.deviceTokenHex.isEmpty {
                    HStack {
                        Text("设备令牌")
                            .font(.system(size: 12))
                            .foregroundStyle(MobilePalette.secondary)
                        Spacer()
                        Text("\(push.deviceTokenHex.prefix(10))…\(push.deviceTokenHex.suffix(6))")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(push.tokenUploadedToServer ? MobilePalette.mint : MobilePalette.amber)
                    }
                }

                if !push.lastPushError.isEmpty {
                    Text(push.lastPushError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MobilePalette.amber)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await push.requestPermissionAndRegister() }
                    } label: {
                        Text(push.authorizationStatus == .authorized ? "重新同步推送令牌" : "开启时效性通知")
                            .font(.system(size: 12.5, weight: .bold))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8.5)
                            .background(MobilePalette.ctaFill, in: Capsule())
                            .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(.plain)

                    if let firstHost = model.mergedHosts.first {
                        Button {
                            dismiss()
                            model.handleNotificationDeepLink(
                                DeepLinkAlertPayload(
                                    hostID: firstHost.hostID,
                                    hostName: firstHost.name,
                                    metric: "cpu",
                                    kind: "triggered"
                                )
                            )
                        } label: {
                            Text("测试直达排障")
                                .font(.system(size: 12.5, weight: .semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8.5)
                                .background(MobilePalette.elevated, in: Capsule())
                                .foregroundStyle(MobilePalette.text)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var statusBadge: some View {
        let (title, color): (String, Color) = {
            switch push.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                return push.tokenUploadedToServer ? ("已就绪", MobilePalette.mint) : ("本机已授权", MobilePalette.cyan)
            case .denied:
                return ("已关闭", MobilePalette.coral)
            default:
                return ("待开启", MobilePalette.amber)
            }
        }()
        return Text(title)
            .font(.system(size: 10, weight: .bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var thresholdRulesCard: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    MobileBentoHeader(icon: "slider.horizontal.3", title: "7×24 云端告警阈值")
                    Spacer()
                    Toggle("", isOn: $model.alertRules.enabled)
                        .labelsHidden()
                }

                sliderRow(title: "CPU 告警水位", value: $model.alertRules.cpuThreshold)
                sliderRow(title: "内存告警水位", value: $model.alertRules.memoryThreshold)
                sliderRow(title: "磁盘告警水位", value: $model.alertRules.diskThreshold)

                Divider().overlay(MobilePalette.line)

                Toggle("节点离线告警", isOn: $model.alertRules.offlineEnabled)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(MobilePalette.text)

                HStack(spacing: 10) {
                    stepperBox(title: "离线超时", value: $model.alertRules.offlineSeconds, range: 10...600, step: 10)
                    stepperBox(title: "静默冷却", value: $model.alertRules.cooldownSeconds, range: 60...3600, step: 60)
                }

                if !model.alertFeedbackMessage.isEmpty {
                    Text(model.alertFeedbackMessage)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MobilePalette.mint)
                }

                Button {
                    Task { await model.saveAlertRules() }
                } label: {
                    HStack(spacing: 6) {
                        if model.isSavingRules {
                            ProgressView().scaleEffect(0.8)
                        }
                        Text("保存策略至云端")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(MobilePalette.ctaForeground)
                }
                .buttonStyle(.plain)
                .disabled(model.isSavingRules)
            }
        }
    }

    private func sliderRow(title: String, value: Binding<Double>) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MobilePalette.secondary)
                Spacer()
                Text(String(format: "%.0f%%", value.wrappedValue))
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
            }
            Slider(value: value, in: 50...99, step: 1)
                .tint(MobilePalette.pulse)
        }
    }

    private func stepperBox(title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(MobilePalette.secondary)
            Stepper(value: value, in: range, step: step) {
                Text("\(value.wrappedValue)s")
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(MobilePalette.text)
            }
        }
        .padding(9)
        .background(MobilePalette.elevated.opacity(0.75), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
