import SwiftUI
import UserNotifications

struct MobileAlertsView: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var push = PushNotificationCoordinator.shared

    var body: some View {
        NavigationStack {
            ZStack {
                MobilePalette.background.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        apnsRegistrationCard
                        alertRulesEditorCard
                        alertTimelineCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .refreshable {
                    await model.refreshAlertsData()
                }
            }
            .navigationTitle("告警与通知中心")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await push.refreshAuthorizationStatus()
                await model.refreshAlertsData()
            }
        }
    }

    private var apnsRegistrationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Apple 官方 APNs 实时告警推送", systemImage: "bell.badge.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                apnsStatusPill
            }

            Text("服务端 7×24 监控引擎检测到 CPU / 内存 / 磁盘越限或节点离线时，通过 HTTP/2 APNs 直推时效性通知（Time-Sensitive），点击横幅直达排障终端。")
                .font(.system(size: 11.5))
                .foregroundStyle(MobilePalette.secondary)

            if !push.deviceTokenHex.isEmpty {
                HStack {
                    Text("设备推送令牌")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text("\(push.deviceTokenHex.prefix(10))…\(push.deviceTokenHex.suffix(6))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(push.tokenUploadedToServer ? MobilePalette.mint : MobilePalette.amber)
                }
                .font(.system(size: 12))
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
                    Label(push.authorizationStatus == .authorized ? "重新同步推送令牌" : "开启时效性告警推送",
                          systemImage: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 12.5, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(MobilePalette.mint, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)

                if let firstHost = model.mergedHosts.first {
                    Button {
                        model.handleNotificationDeepLink(
                            DeepLinkAlertPayload(
                                hostID: firstHost.hostID,
                                hostName: firstHost.name,
                                metric: "cpu",
                                kind: "triggered"
                            )
                        )
                    } label: {
                        Text("测试告警直达")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(MobilePalette.elevated, in: Capsule())
                            .foregroundStyle(MobilePalette.cyan)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private var apnsStatusPill: some View {
        let (title, color): (String, Color) = {
            switch push.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                return push.tokenUploadedToServer ? ("已就绪", MobilePalette.mint) : ("已授权", MobilePalette.cyan)
            case .denied:
                return ("已关闭", MobilePalette.coral)
            default:
                return ("待开启", MobilePalette.amber)
            }
        }()
        return Text(title)
            .font(.system(size: 10.5, weight: .bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var alertRulesEditorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("服务端 7×24 告警策略", systemImage: "slider.horizontal.below.square.and.square.filled")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Toggle("", isOn: $model.alertRules.enabled)
                    .labelsHidden()
            }

            thresholdSliderRow(title: "CPU 告警阈值", value: $model.alertRules.cpuThreshold, tint: MobilePalette.mint)
            thresholdSliderRow(title: "内存告警阈值", value: $model.alertRules.memoryThreshold, tint: MobilePalette.cyan)
            thresholdSliderRow(title: "磁盘告警阈值", value: $model.alertRules.diskThreshold, tint: MobilePalette.amber)

            Divider().background(MobilePalette.line)

            HStack {
                Toggle("组网节点离线检测", isOn: $model.alertRules.offlineEnabled)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MobilePalette.text)
            }

            HStack(spacing: 12) {
                stepperMetricBox(title: "离线判定 (秒)", value: $model.alertRules.offlineSeconds, range: 10...600, step: 10)
                stepperMetricBox(title: "冷却静默 (秒)", value: $model.alertRules.cooldownSeconds, range: 60...3600, step: 60)
            }

            if !model.alertFeedbackMessage.isEmpty {
                Text(model.alertFeedbackMessage)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MobilePalette.mint)
            }

            Button {
                Task { await model.saveAlertRules() }
            } label: {
                HStack {
                    if model.isSavingRules {
                        ProgressView().tint(.black).scaleEffect(0.8)
                    }
                    Text("保存策略至云端引擎")
                        .font(.system(size: 13.5, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(MobilePalette.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
            .disabled(model.isSavingRules)
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }

    private func thresholdSliderRow(title: String, value: Binding<Double>, tint: Color) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MobilePalette.secondary)
                Spacer()
                Text(String(format: "%.0f%%", value.wrappedValue))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
            }
            Slider(value: value, in: 50...99, step: 1)
                .tint(tint)
        }
    }

    private func stepperMetricBox(title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(MobilePalette.secondary)
            Stepper(value: value, in: range, step: step) {
                Text("\(value.wrappedValue)s")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
            }
        }
        .padding(8)
        .background(MobilePalette.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var alertTimelineCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("告警事件时间线", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Text("\(model.alertEvents.count) 条记录")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }

            if model.alertEvents.isEmpty {
                Text("当前无触发中的异常告警事件，全部主机运行平稳。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 68, alignment: .center)
            } else {
                ForEach(model.alertEvents) { ev in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(ev.isTriggered ? MobilePalette.coral : MobilePalette.mint)
                                .frame(width: 8, height: 8)
                            Text(ev.hostName)
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(MobilePalette.text)
                            Text(ev.isTriggered ? "告警触发 · \(ev.metricTitle)" : "已恢复 · \(ev.metricTitle)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background((ev.isTriggered ? MobilePalette.coral : MobilePalette.mint).opacity(0.16), in: Capsule())
                                .foregroundStyle(ev.isTriggered ? MobilePalette.coral : MobilePalette.mint)
                            Spacer()
                            Text(MobileFormat.clockTime(ev.eventDate))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(MobilePalette.muted)
                        }

                        if !ev.message.isEmpty {
                            Text(ev.message)
                                .font(.system(size: 12))
                                .foregroundStyle(MobilePalette.secondary)
                        }

                        if let uuid = ev.parsedHostUUID {
                            HStack(spacing: 10) {
                                Button {
                                    model.selectedTab = .dashboard
                                    model.dashboardPath = [uuid]
                                } label: {
                                    Label("查看主机曲线", systemImage: "chart.xyaxis.line")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(MobilePalette.cyan)
                                }
                                Button {
                                    _ = model.openTerminalForHost(uuid)
                                } label: {
                                    Label("紧急排障终端", systemImage: "terminal.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(MobilePalette.mint)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                    .padding(12)
                    .background(MobilePalette.elevated.opacity(0.55), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
    }
}
