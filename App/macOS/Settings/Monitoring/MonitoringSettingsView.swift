import SwiftUI

struct MonitoringSettingsView: View {
    var services: MonitoringServices
    @State private var storageExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            RuntimeThresholdControlsView(options: services.options)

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

