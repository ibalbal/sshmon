import SwiftUI

struct RuntimeThresholdControlsView: View {
    var options: RuntimeOptions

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
