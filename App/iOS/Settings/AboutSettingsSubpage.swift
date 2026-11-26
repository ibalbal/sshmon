import SwiftUI

struct AboutSettingsSubpage: View {
    @Environment(FleetStore.self) private var fleetStore
    let versionText: String

    var body: some View {
        @Bindable var bindableFleet = fleetStore
        List {
            Section("SSH Mon") {
                HStack {
                    Text("版本")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text(versionText)
                        .font(MobileType.monoFootnote)
                        .foregroundStyle(MobilePalette.text)
                }
                HStack {
                    Text("传输安全")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text("HTTPS / SSH 端到端加密")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.pulse)
                }
            }

            Section {
                Toggle("演示预览模式", isOn: $bindableFleet.isDemoMode)
                    .tint(MobilePalette.accent)
            } footer: {
                Text("开启后将在未配置服务器时展示内置示例监控数据，便于体验界面。")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.background.ignoresSafeArea())
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}
