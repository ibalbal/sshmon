import SwiftUI
import SSHMonShared

@MainActor
private final class WatchHomeUIState: ObservableObject {
    @Published var showSyncSheet = false
    @Published var path: [UUID] = []
    @Published var jumpFeedbackTrigger = 0
}

struct WatchHomeView: View {
    @ObservedObject var model: WatchModel
    @ObservedObject private var link = WatchLink.shared
    @StateObject private var ui = WatchHomeUIState()

    private var orderedHosts: [HostSnapshot] {
        model.orderedHosts
    }

    private func counts(at now: Date) -> (normal: Int, attention: Int, offline: Int, topAttention: HostSnapshot?) {
        var normal = 0
        var attention = 0
        var offline = 0
        var firstAttention: HostSnapshot?
        for host in orderedHosts {
            switch WatchHostHealth.evaluate(host, at: now, failed: model.refreshFailed) {
            case .normal:
                normal += 1
            case .attention:
                attention += 1
                if firstAttention == nil { firstAttention = host }
            case .offline:
                offline += 1
                if firstAttention == nil { firstAttention = host }
            }
        }
        return (normal, attention, offline, firstAttention)
    }

    private func statusTint(for stats: (normal: Int, attention: Int, offline: Int, topAttention: HostSnapshot?)) -> Color {
        if stats.normal == 0 && stats.attention == 0 && stats.offline > 0 { return WatchPalette.critical }
        if stats.attention > 0 { return WatchPalette.warning }
        if stats.offline > 0 { return WatchPalette.critical }
        return WatchPalette.opsGreen
    }

    private var shortChannelName: String {
        switch model.activeChannel {
        case .iphoneBluetooth: return "iPhone"
        case .cloudServer: return "云端"
        case .cached: return "缓存"
        }
    }

    var body: some View {
        NavigationStack(path: $ui.path) {
            Group {
                if !model.configured && !model.isDemo {
                    unpairedGuideView
                } else {
                    pairedFleetListView
                }
            }
            .navigationTitle("服务器")
            .navigationDestination(for: UUID.self) { id in
                WatchHostDetailView(model: model, hostID: id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ui.showSyncSheet = true
                    } label: {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    }
                    .accessibilityLabel("同步状态")
                }
            }
            .sheet(isPresented: $ui.showSyncSheet) {
                WatchSyncView(model: model)
            }
            .onOpenURL { url in
                guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parts.scheme == "sshmon-watch", parts.user == nil, parts.password == nil else { return }
                if parts.host == "settings" {
                    ui.showSyncSheet = true
                    return
                }
                guard parts.host == "host",
                      let id = UUID(uuidString: String(parts.path.dropFirst())) else { return }
                if model.hosts.contains(where: { $0.hostID == id }) {
                    ui.path = [id]
                }
                Task {
                    await model.refresh()
                    if model.hosts.contains(where: { $0.hostID == id }) {
                        ui.path = [id]
                    }
                }
            }
        }
    }

    // MARK: - Unpaired Onboarding View

    private var unpairedGuideView: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.title2)
                    .foregroundStyle(WatchPalette.opsBlueText)
                    .padding(.top, 6)

                Text("在 iPhone 上打开 SSH Mon 并登录")
                    .font(.headline)
                    .foregroundStyle(WatchPalette.text)
                    .multilineTextAlignment(.center)

                Text("手表将自动同步服务器列表与状态")
                    .font(.footnote)
                    .foregroundStyle(WatchPalette.secondary)
                    .multilineTextAlignment(.center)

                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.footnote)
                        .foregroundStyle(WatchPalette.warning)
                        .multilineTextAlignment(.center)
                }

                Button {
                    Task { await model.syncNow() }
                } label: {
                    Text(model.isSyncingManually ? "同步中…" : "从 iPhone 同步")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(WatchPalette.opsBlue, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.isSyncingManually)
                .padding(.top, 4)

                Button {
                    model.showDemo()
                } label: {
                    Text("体验演示")
                        .font(.footnote)
                        .foregroundStyle(WatchPalette.secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 12)
        }
        .containerBackground(for: .navigation) { Color.black }
    }

    // MARK: - Pure OLED Server Ops List

    private var pairedFleetListView: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let stats = counts(at: context.date)
            let tint = statusTint(for: stats)
            ScrollViewReader { proxy in
                List {
                    if model.isDemo {
                        Section {
                            HStack {
                                Text("演示数据")
                                    .font(.footnote)
                                    .foregroundStyle(WatchPalette.warning)
                                Spacer()
                                Button("退出") { model.endDemo() }
                                    .font(.footnote)
                            }
                            .listRowBackground(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(WatchPalette.card)
                            )
                        }
                    }

                    // Section 1: Compact Server Ops Status Strip (Tap to jump to top alert host)
                    Section {
                        Button {
                            if let target = stats.topAttention {
                                ui.jumpFeedbackTrigger += 1
                                withAnimation(WatchMotion.content) {
                                    proxy.scrollTo(target.hostID, anchor: .top)
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(tint)
                                    .frame(width: 7, height: 7)
                                Text(summaryHeadline(stats: stats))
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(tint)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Spacer(minLength: 4)
                                Text("\(stats.normal + stats.attention)/\(stats.normal + stats.attention + stats.offline)")
                                    .font(.system(.footnote, design: .monospaced).bold())
                                    .foregroundStyle(WatchPalette.text)
                                    .contentTransition(.numericText())
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(WatchPalette.card)
                            )
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 4, trailing: 0))
                    }

                    // Section 2: Clean OLED Graphite Host Cards
                    Section {
                        if orderedHosts.isEmpty {
                            Text(model.isLoading ? "正在同步服务器…" : "暂无服务器")
                                .font(.footnote)
                                .foregroundStyle(WatchPalette.secondary)
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(WatchPalette.card)
                                )
                        } else {
                            ForEach(orderedHosts) { host in
                                NavigationLink(value: host.hostID) {
                                    WatchHomeHostRow(
                                        host: host,
                                        now: context.date,
                                        failed: model.refreshFailed
                                    )
                                }
                                .id(host.hostID)
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .fill(WatchPalette.card)
                                )
                            }
                        }
                    } footer: {
                        footerStatusLine(at: context.date)
                    }
                }
                .sensoryFeedback(.selection, trigger: ui.jumpFeedbackTrigger)
                .refreshable {
                    await model.syncNow()
                }
            }
            .containerBackground(for: .navigation) { Color.black }
        }
    }

    private func summaryHeadline(stats: (normal: Int, attention: Int, offline: Int, topAttention: HostSnapshot?)) -> String {
        let total = stats.normal + stats.attention + stats.offline
        if total == 0 { return "暂无主机" }
        if stats.normal == 0 && stats.attention == 0 && stats.offline > 0 { return "全部离线" }
        if stats.attention > 0 && stats.offline > 0 { return "\(stats.attention) 高载 · \(stats.offline) 离线" }
        if stats.attention > 0 { return "\(stats.attention) 台高负载" }
        if stats.offline > 0 { return "\(stats.offline) 台离线" }
        return "全部在线"
    }

    private func footerStatusLine(at now: Date) -> some View {
        let isStale = model.refreshFailed || (model.effectiveCacheUpdatedAt.map { now.timeIntervalSince($0) > WatchDisplayPolicy.maximumAge } ?? false)
        return HStack(spacing: 4) {
            if model.isSyncingIndicatorVisible {
                Text("同步中…")
                    .foregroundStyle(WatchPalette.opsBlueText)
            } else if model.isDemo {
                Text("演示预览 · 4 台")
                    .foregroundStyle(WatchPalette.secondary)
            } else {
                Text("\(WatchFormat.time(model.effectiveCacheUpdatedAt)) · \(shortChannelName)")
                    .foregroundStyle(WatchPalette.secondary)
                if isStale {
                    Text("· 数据过期")
                        .foregroundStyle(WatchPalette.warning)
                }
            }
        }
        .font(.system(.caption2, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 4)
    }
}

/// Clean OLED Server Ops Host Card: monospace primary CPU readout + single focused load bar.
struct WatchHomeHostRow: View {
    let host: HostSnapshot
    var now: Date = Date()
    var failed: Bool = false

    private var health: WatchHostHealth {
        WatchHostHealth.evaluate(host, at: now, failed: failed)
    }

    private var isOffline: Bool {
        health == .offline
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(host.name)
                    .font(.headline)
                    .foregroundStyle(isOffline ? WatchPalette.secondary : WatchPalette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if isOffline {
                    Text("离线")
                        .font(.system(.caption2, design: .monospaced).bold())
                        .foregroundStyle(WatchPalette.critical)
                        .fixedSize()
                } else {
                    Text(WatchFormat.percent(host.cpuPercent))
                        .font(.system(.footnote, design: .monospaced).bold())
                        .foregroundStyle(health == .attention ? WatchPalette.warning : WatchPalette.text)
                        .contentTransition(.numericText())
                        .fixedSize()
                }
            }

            if !isOffline {
                WatchMetricCapsuleBar(
                    value: host.cpuPercent,
                    primaryTint: WatchPalette.opsBlueText,
                    height: 3.5
                )
            }
        }
        .padding(.vertical, 3)
        .frame(minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if isOffline { return "\(host.name)，已离线" }
        return "\(host.name)，CPU \(WatchFormat.percent(host.cpuPercent))，内存 \(WatchFormat.percent(host.memoryPercent))，磁盘 \(WatchFormat.percent(host.diskPercent))"
    }
}

#if DEBUG
@MainActor
private enum WatchHomePreviewFixtures {
    static func makeHost(index: Int, name: String, cpu: Double?, mem: Double?, disk: Double?, status: SnapshotConnectionStatus = .connected, age: TimeInterval = 0) -> HostSnapshot {
        let sampled = Date().addingTimeInterval(-age)
        return HostSnapshot(
            hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
            name: name, status: status, sampledAt: sampled,
            cpuPercent: cpu, memoryPercent: mem, temperatureCelsius: 52,
            receiveBytesPerSecond: 2_400_000, sendBytesPerSecond: 186_000, diskPercent: disk
        )
    }
    static var normalHosts: [HostSnapshot] {
        [
            makeHost(index: 0, name: "prod-01", cpu: 94, mem: 42, disk: 63),
            makeHost(index: 1, name: "mysql-01", cpu: 12, mem: 78, disk: 40),
            makeHost(index: 2, name: "worker-01", cpu: 37, mem: 51, disk: 22),
            makeHost(index: 3, name: "staging", cpu: nil, mem: nil, disk: nil, status: .disconnected, age: 300),
        ]
    }
}

#Preview("Watch Home · Server Ops") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.normalHosts))
}
#endif
