import SwiftUI
import SSHMonCore

struct DockMiniCard: View {
    var model: AppModel
    var session: MonitorDockSession
    var state: HostState
    let staleHostIDs: Set<UUID>

    var body: some View {
        let _ = staleHostIDs
        cardBody(at: Date())
    }

    private func cardBody(at date: Date) -> some View {
        let readings = DockReadings(state: state, at: date)
        let position = session.ids.firstIndex(of: state.server.id).map { $0 + 1 } ?? 0
        let alerts = model.servers.filter { session.isAlert($0.id, at: date) }.count
        return HStack(spacing: 6) {
            Button { session.open(state.server.id) } label: {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Circle().fill(DockReadings.statusColor(state, at: date)).frame(width: 5, height: 5)
                        Text(cleanLabel(state.title)).font(.system(size: 11, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                        if state.isDemo { Text("DEMO").font(.system(size: 5.5, weight: .medium)).foregroundStyle(MonitorColor.copper).fixedSize() }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    capsuleMetric("CPU", value: readings.cpuValue)
                    capsuleMetric("内存", value: readings.memoryValue)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("\(state.title) · CPU \(readings.cpu) · 内存 \(readings.memory)；悬停查看完整监控，点击固定")
            AIApprovalActionBadge(serverID: state.server.id, fallbackFleetWide: true, compact: true)
            Button(action: session.toggleExpanded) {
                Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold)).frame(width: 16, height: 24)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("展开全部服务器")
            .accessibilityLabel("展开全部服务器")
            Menu {
                if alerts > 0 {
                    Button("\(alerts) 台异常，展开筛选", action: session.showAlerts)
                    Divider()
                }
                if !model.orderedDockServers.isEmpty {
                    ForEach(model.orderedDockServers) { server in Button(server.displayName) { session.select(server.id) } }
                    Divider()
                }
                Button("上一台服务器") { session.step(-1) }.disabled(session.ids.count < 2)
                Button("下一台服务器") { session.step(1) }.disabled(session.ids.count < 2)
                Toggle("自动轮播", isOn: Binding(get: { model.dockPreferences.carouselEnabled }, set: { enabled in
                    model.updateDockPreferences { $0.carouselEnabled = enabled }
                }))
                if model.isDemo {
                    Divider()
                    Toggle("100% 满载示例", isOn: Binding(get: { model.demoMaximum }, set: { value in model.setDemoMaximum(value) }))
                }
                Divider()
                Button("监控坞设置…", action: session.showSettings)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 9, weight: .medium)).frame(width: 14, height: 24)
                    .overlay(alignment: .topTrailing) {
                        if alerts > 0 { Circle().fill(MonitorColor.copper).frame(width: 3, height: 3).padding(.top, 3) }
                    }
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("服务器切换，当前第 \(position) 台，共 \(session.ids.count) 台")
                .help("第 \(position)/\(session.ids.count) 台 · 切换服务器或更多设置")
        }.padding(.horizontal, 9).frame(maxWidth: .infinity, maxHeight: .infinity).monospacedDigit()
            .onHover { session.hover(state.server.id, entered: $0) }
    }

    private func capsuleMetric(_ title: String, value: Double?) -> some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 8)).foregroundStyle(MonitorColor.secondary).fixedSize().frame(width: 17, alignment: .leading)
            Text(value.map { String(format: "%.0f%%", $0) } ?? "—")
                .font(.system(size: 10, weight: .medium)).monospacedDigit().lineLimit(1)
                .fixedSize(horizontal: true, vertical: false).frame(width: 29, alignment: .trailing)
        }.frame(width: 48)
    }
}
