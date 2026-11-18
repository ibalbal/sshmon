import SwiftUI

struct MonitoringSettingsView: View {
    @ObservedObject var services: MonitoringServices
    @State private var storageExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            RuntimeControls(options: services.options)

            SettingsSection(
                title: "本地时序历史存储 (SQLite)",
                subtitle: "在悬浮面板底部点击时钟图标，可回溯 1 小时秒级或 24 小时分钟级曲线。",
                badge: "本机私有存储"
            ) {
                SettingsRow(
                    title: "细粒度原始样本保留期",
                    subtitle: "Mac 在线连接期间采集的秒级指标序列",
                    icon: "waveform.path.ecg"
                ) {
                    SettingsTagPill(text: "最近 24 小时", tint: MonitorColor.mint)
                }
                SettingsCardDivider()
                SettingsRow(
                    title: "分钟级聚合摘要保留期",
                    subtitle: "后台单写者队列自动归档，到期滚动清理",
                    icon: "chart.xyaxis.line"
                ) {
                    SettingsTagPill(text: "最近 7 天", tint: MonitorColor.blue)
                }
                SettingsCardDivider()
                DisclosureGroup("查看数据库与共享快照路径状态", isExpanded: $storageExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(services.persistenceMessage)
                        Text(services.snapshotLocationMessage)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1)
                    }
                    .padding(.top, 8)
                }
                .font(.system(size: 12, weight: .medium))

                SettingsNote(text: "断线、休眠或退出期间真实留白，绝不伪造零值样本。")
            }
        }
    }
}

private struct RuntimeControls: View {
    @ObservedObject var options: RuntimeOptions

    var body: some View {
        SettingsSection(
            title: "异常阈值与系统通知抑制",
            subtitle: "统一作用于在线主机；磁盘自动监测最高占用的真实数据分区，过滤伪挂载。",
            badge: "恢复回落 ≥5%"
        ) {
            SettingsSliderRow(
                title: "CPU 告警阈值",
                value: Binding(get: { options.cpuThreshold }, set: { options.setCPUThreshold($0) }),
                range: 50...100,
                displayValue: "\(Int(options.cpuThreshold))%"
            )
            SettingsCardDivider()
            SettingsSliderRow(
                title: "内存告警阈值",
                value: Binding(get: { options.memoryThreshold }, set: { options.setMemoryThreshold($0) }),
                range: 50...100,
                displayValue: "\(Int(options.memoryThreshold))%"
            )
            SettingsCardDivider()
            SettingsSliderRow(
                title: "磁盘告警阈值",
                value: Binding(get: { options.diskThreshold }, set: { options.setDiskThreshold($0) }),
                range: 50...100,
                displayValue: "\(Int(options.diskThreshold))%"
            )
            SettingsCardDivider()
            SettingsRow(
                title: "连续异常触发门槛",
                subtitle: "过滤瞬时毛刺，仅统计连续新鲜样本",
                icon: "number.circle"
            ) {
                Stepper(
                    value: Binding(get: { options.consecutiveSamples }, set: { options.setConsecutiveSamples($0) }),
                    in: 2...60
                ) {
                    Text("\(options.consecutiveSamples) 个连续样本")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                }
                .fixedSize()
            }
            SettingsCardDivider()
            SettingsSliderRow(
                title: "重复通知冷却",
                value: Binding(get: { options.cooldownSeconds }, set: { options.setCooldown($0) }),
                range: 60...1800,
                step: 60,
                displayValue: "\(Int(options.cooldownSeconds / 60)) 分钟"
            )
            SettingsCardDivider()
            SettingsRow(
                title: "推送 macOS 系统通知",
                subtitle: options.notificationMessage,
                icon: "bell.badge"
            ) {
                Toggle(
                    "发送异常与恢复通知",
                    isOn: Binding(get: { options.notificationsEnabled }, set: { options.setNotificationsEnabled($0) })
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(options.notificationBusy)
            }
        }
        .disabled(options.isDemo)
    }
}
