import SwiftUI
import UserNotifications

struct MobileAlertsView: View {
    var body: some View {
        AlertsInboxView()
    }
}

// MARK: - On-Demand Alert Policy & APNs Sheet (Shared with Settings, System Form)

struct AlertPolicySheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AlertStore.self) private var alertStore
    @Environment(FleetStore.self) private var fleetStore
    @ObservedObject private var push = PushNotificationCoordinator.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var bindableAlert = alertStore
        return NavigationStack {
            Form {
                Section("APNs 时效性推送") {
                    HStack {
                        Text("推送状态")
                        Spacer()
                        Text(pushStatusText)
                            .foregroundStyle(pushStatusColor)
                            .font(MobileType.subheadlineStrong)
                    }

                    if !push.deviceTokenHex.isEmpty {
                        HStack {
                            Text("设备令牌")
                            Spacer()
                            Text("\(push.deviceTokenHex.prefix(10))…\(push.deviceTokenHex.suffix(6))")
                                .font(MobileType.monoFootnote)
                                .foregroundStyle(MobilePalette.secondary)
                        }
                    }

                    if !push.lastPushError.isEmpty {
                        Text(push.lastPushError)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.amber)
                    }

                    Button(push.authorizationStatus == .authorized ? "重新同步推送令牌" : "开启时效性通知") {
                        Task { await push.requestPermissionAndRegister() }
                    }

                    if let firstHost = fleetStore.mergedHosts.first {
                        Button("测试直达排障") {
                            dismiss()
                            model.handleNotificationDeepLink(
                                DeepLinkAlertPayload(
                                    hostID: firstHost.hostID,
                                    hostName: firstHost.name,
                                    metric: "cpu",
                                    kind: "triggered"
                                )
                            )
                        }
                    }
                }

                Section("7×24 云端告警阈值") {
                    Toggle("启用云端告警引擎", isOn: $bindableAlert.alertRules.enabled)

                    sliderRow(title: "CPU 告警水位", value: $bindableAlert.alertRules.cpuThreshold)
                    sliderRow(title: "内存告警水位", value: $bindableAlert.alertRules.memoryThreshold)
                    sliderRow(title: "磁盘告警水位", value: $bindableAlert.alertRules.diskThreshold)

                    Toggle("节点离线告警", isOn: $bindableAlert.alertRules.offlineEnabled)

                    Stepper(value: $bindableAlert.alertRules.offlineSeconds, in: 10...600, step: 10) {
                        HStack {
                            Text("离线超时")
                            Spacer()
                            Text("\(alertStore.alertRules.offlineSeconds) 秒")
                                .monospacedDigit()
                                .foregroundStyle(MobilePalette.secondary)
                        }
                    }

                    Stepper(value: $bindableAlert.alertRules.cooldownSeconds, in: 60...3600, step: 60) {
                        HStack {
                            Text("静默冷却")
                            Spacer()
                            Text("\(alertStore.alertRules.cooldownSeconds / 60) 分钟")
                                .monospacedDigit()
                                .foregroundStyle(MobilePalette.secondary)
                        }
                    }
                }

                Section {
                    Button {
                        Task { await model.saveAlertRules() }
                    } label: {
                        HStack {
                            Spacer()
                            if alertStore.isSavingRules {
                                ProgressView()
                                    .padding(.trailing, 6)
                            }
                            Text("保存策略至云端")
                                .font(MobileType.headline)
                            Spacer()
                        }
                    }
                    .disabled(alertStore.isSavingRules)
                } footer: {
                    if !alertStore.alertFeedbackMessage.isEmpty {
                        Text(alertStore.alertFeedbackMessage)
                            .foregroundStyle(MobilePalette.pulse)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(MobilePalette.groupedBackground.ignoresSafeArea())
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

    private var pushStatusText: String {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? "已就绪" : "本机已授权"
        case .denied:
            return "已关闭"
        default:
            return "待开启"
        }
    }

    private var pushStatusColor: Color {
        switch push.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return push.tokenUploadedToServer ? MobilePalette.pulse : MobilePalette.cyan
        case .denied:
            return MobilePalette.coral
        default:
            return MobilePalette.amber
        }
    }

    private func sliderRow(title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.0f%%", value.wrappedValue))
                    .font(MobileType.subheadlineStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
            Slider(value: value, in: 50...99, step: 1)
                .tint(MobilePalette.pulse)
        }
    }
}
