import SwiftUI

struct MonitoringSettingsView: View {
    @ObservedObject var services: MonitoringServices
    @State private var storageExpanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection(title: "本地历史", subtitle: "在悬浮面板底部点击时钟，查看 CPU 与内存趋势。") {
                SettingsRow(title: "细粒度样本", subtitle: "Mac 连接期间采集的原始指标。") {
                    Text("24 小时").font(.system(size: 13, weight: .medium)).monospacedDigit()
                }
                SettingsRow(title: "分钟摘要", subtitle: "按分钟汇总，供较长时间范围查询。") {
                    Text("7 天").font(.system(size: 13, weight: .medium)).monospacedDigit()
                }
                SettingsNote(text: "断线、休眠或 App 未运行期间留空。删除主机后，已有历史按保留策略到期清理。")
                DisclosureGroup("存储状态", isExpanded: $storageExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(services.persistenceMessage)
                        Text(services.snapshotLocationMessage)
                    }.font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                        .textSelection(.enabled).padding(.top, 12)
                }.font(.system(size: 12))
            }
            Divider()
            RuntimeControls(options: services.options)
        }
    }
}

private struct RuntimeControls: View {
    @ObservedObject var options: RuntimeOptions
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection(title: "阈值与通知", subtitle: "对所有服务器生效。面板内异常提示始终开启。") {
                SettingsSliderRow(title: "CPU 阈值", value: Binding(get: { options.cpuThreshold }, set: { options.setCPUThreshold($0) }),
                    range: 50...100, displayValue: "\(Int(options.cpuThreshold))%")
                SettingsSliderRow(title: "内存阈值", value: Binding(get: { options.memoryThreshold }, set: { options.setMemoryThreshold($0) }),
                    range: 50...100, displayValue: "\(Int(options.memoryThreshold))%")
                SettingsRow(title: "触发条件", subtitle: "连续达到阈值的新鲜样本数。") {
                    Stepper(value: Binding(get: { options.consecutiveSamples }, set: { options.setConsecutiveSamples($0) }), in: 2...60) {
                        Text("\(options.consecutiveSamples) 个样本").font(.system(size: 12)).monospacedDigit()
                    }.fixedSize()
                }
                SettingsSliderRow(title: "异常冷却", value: Binding(get: { options.cooldownSeconds }, set: { options.setCooldown($0) }),
                    range: 60...1800, step: 60, displayValue: "\(Int(options.cooldownSeconds / 60)) 分钟")
                SettingsNote(text: "恢复需连续样本低于阈值 5 个百分点。缺失或过期样本不参与判断。")
                SettingsRow(title: "发送系统通知", subtitle: options.notificationMessage) {
                    Toggle("发送异常与恢复通知", isOn: Binding(get: { options.notificationsEnabled }, set: { options.setNotificationsEnabled($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(options.notificationBusy)
                }
            }
            Divider()
            SettingsSection(title: "启动") {
                SettingsRow(title: "登录时启动", subtitle: options.loginMessage) {
                    Toggle("登录时启动", isOn: Binding(get: { options.launchAtLogin }, set: { options.setLaunchAtLogin($0) }))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(options.loginBusy)
                }
                HStack(spacing: 12) {
                    Button("打开登录项设置") { options.openLoginSettings() }
                    Button("刷新系统状态") { options.refreshLoginStatus(); Task { await options.refreshNotificationStatus() } }
                }.controlSize(.large)
            }
        }.disabled(options.isDemo)
    }
}
