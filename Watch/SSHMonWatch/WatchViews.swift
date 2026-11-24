import SwiftUI
import SSHMonShared

enum WatchColor {
    static let mint = WatchPalette.accent
    static let blue = WatchPalette.flow
    static let secondary = WatchPalette.secondary
    static let warning = WatchPalette.warning
    static let critical = WatchPalette.critical
}

struct WatchFleetView: View {
    @ObservedObject var model: WatchModel

    var body: some View {
        WatchHomeView(model: model)
    }
}

struct WatchWidgetGallery: View {
    @ObservedObject var model: WatchModel

    private var hosts: [HostSnapshot] { WatchDisplayPolicy.fleet(model.hosts) }
    private var selected: HostSnapshot? {
        model.hosts.first(where: { model.isWidgetHost($0.hostID) }) ?? model.orderedHosts.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("长按表盘或智能叠放，添加以下组件。长按组件可更换服务器。")
                    .font(.footnote)
                    .foregroundStyle(WatchPalette.secondary)

                if model.isDemo {
                    Text("演示预览 · 不改变真实组件")
                        .font(.footnote)
                        .foregroundStyle(WatchPalette.warning)
                }

                ForEach(WatchWidgetStyle.allCases) { style in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(style.title)
                            .font(.headline)
                        InstrumentWidget(
                            style: style,
                            host: style == .attention ? WatchDisplayPolicy.attentionHost(model.hosts, at: Date()) : selected,
                            hosts: hosts,
                            failed: model.refreshFailed
                        )
                        .frame(height: 86)
                        .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        Text(style.subtitle)
                            .font(.caption2)
                            .foregroundStyle(WatchPalette.secondary)
                    }
                }
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 16)
        }
        .navigationTitle("表盘组件")
        .navigationBarTitleDisplayMode(.inline)
    }
}
