import SwiftUI
import SSHMonCore

struct AlertsAndHistoryPageView: View {
    var services: MonitoringServices
    var options: RuntimeOptions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCalmHeader(title: "告警与历史") {
                Text("阈值 CPU \(Int(options.cpuThreshold))%  ·  内存 \(Int(options.memoryThreshold))%  ·  磁盘 \(Int(options.diskThreshold))%")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MonitorColor.secondary)
            }

            ScrollView {
                MonitoringSettingsView(services: services)
                    .frame(maxWidth: SettingsMetrics.maxContentWidth, alignment: .leading)
                    .padding(.horizontal, SettingsMetrics.pageHorizontalPadding)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(SettingsPalette.canvas)
    }
}
