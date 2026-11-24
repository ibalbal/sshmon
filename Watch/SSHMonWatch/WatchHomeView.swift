import SwiftUI
import SSHMonShared

@MainActor
private final class WatchHomeUIState: ObservableObject {
    @Published var showSyncSheet = false
    @Published var path: [UUID] = []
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
                ResourceMark(color: WatchPalette.accent)
                    .frame(width: 28, height: 18)
                    .padding(.top, 6)

                Text("在 iPhone 上打开 SSH Mon 并登录")
                    .font(.headline)
                    .foregroundStyle(WatchPalette.text)
                    .multilineTextAlignment(.center)

                Text("手表将通过蓝牙自动配对并同步全部服务器")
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
                        .foregroundStyle(WatchPalette.accentInk)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(WatchPalette.accent, in: Capsule())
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
    }

    // MARK: - Paired Fleet List

    private var pairedFleetListView: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let stats = counts(at: context.date)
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
                        }
                    }

                    // Section 1: Overview Ring + Highlighted Attention Summary
                    Section {
                        Button {
                            if let target = stats.topAttention {
                                withAnimation(WatchMotion.content) {
                                    proxy.scrollTo(target.hostID, anchor: .top)
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                WatchOverviewRing(
                                    normalCount: stats.normal,
                                    attentionCount: stats.attention,
                                    offlineCount: stats.offline,
                                    size: 56,
                                    lineWidth: 6
                                )
                                overviewRightColumn(stats: stats)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 2, leading: 2, bottom: 4, trailing: 2))
                    }

                    // Section 2: Hosts with 3 Mini Rings
                    Section {
                        if orderedHosts.isEmpty {
                            Text(model.isLoading ? "正在同步服务器…" : "暂无服务器")
                                .font(.footnote)
                                .foregroundStyle(WatchPalette.secondary)
                                .listRowBackground(WatchPalette.surface)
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
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(WatchPalette.surface)
                                )
                            }
                        }
                    } footer: {
                        footerStatusLine(at: context.date)
                    }
                }
                .refreshable {
                    await model.syncNow()
                }
            }
        }
    }

    @ViewBuilder
    private func overviewRightColumn(
        stats: (normal: Int, attention: Int, offline: Int, topAttention: HostSnapshot?)
    ) -> some View {
        let total = stats.normal + stats.attention + stats.offline
        let issueCount = stats.attention + stats.offline
        if total == 0 {
            VStack(alignment: .leading, spacing: 2) {
                Text("暂无主机")
                    .font(.headline)
                    .foregroundStyle(WatchPalette.secondary)
                Text("下拉刷新同步")
                    .font(.footnote)
                    .foregroundStyle(WatchPalette.secondary)
            }
        } else if stats.normal == 0 && stats.attention == 0 && stats.offline > 0 {
            VStack(alignment: .leading, spacing: 2) {
                Text("全部离线")
                    .font(.headline)
                    .foregroundStyle(WatchPalette.critical)
                Text("\(stats.offline) 台待恢复")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(WatchPalette.secondary)
            }
        } else if issueCount > 0, let top = stats.topAttention {
            let isOffline = WatchHostHealth.evaluate(top, failed: model.refreshFailed) == .offline
            VStack(alignment: .leading, spacing: 1) {
                Text("需关注 \(issueCount)")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isOffline && stats.attention == 0 ? WatchPalette.critical : WatchPalette.warning)

                Text(top.name)
                    .font(.headline)
                    .foregroundStyle(WatchPalette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isOffline {
                    Text("已离线")
                        .font(.footnote)
                        .foregroundStyle(WatchPalette.critical)
                } else if let hot = WatchHostHealth.hotMetricSummary(top) {
                    Text("\(hot.label) \(Int(hot.value.rounded()))%")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(WatchPalette.warning)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text("全部正常")
                    .font(.headline)
                    .foregroundStyle(WatchPalette.accent)
                Text("\(total) 台运行平稳")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(WatchPalette.secondary)
            }
        }
    }

    private func footerStatusLine(at now: Date) -> some View {
        let isStale = model.refreshFailed || (model.effectiveCacheUpdatedAt.map { now.timeIntervalSince($0) > WatchDisplayPolicy.maximumAge } ?? false)
        return HStack(spacing: 4) {
            if model.isSyncingIndicatorVisible {
                Text("同步中…")
                    .foregroundStyle(WatchPalette.accent)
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
        .font(.caption2)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 4)
    }
}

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
        HStack(spacing: 6) {
            Text(host.name)
                .font(.headline)
                .foregroundStyle(isOffline ? WatchPalette.secondary : WatchPalette.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isOffline {
                Text("离线")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(WatchPalette.critical)
                    .fixedSize()
            } else {
                HStack(spacing: 4) {
                    WatchRing(value: host.cpuPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                    WatchRing(value: host.memoryPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                    WatchRing(value: host.diskPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                }
                .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if isOffline {
            return "\(host.name)，已离线"
        }
        return "\(host.name)，CPU \(WatchFormat.percent(host.cpuPercent))，内存 \(WatchFormat.percent(host.memoryPercent))，磁盘 \(WatchFormat.percent(host.diskPercent))"
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All 6 Watch Home States)

#if DEBUG
@MainActor
private enum WatchHomePreviewFixtures {
    static func makeHost(
        index: Int,
        name: String,
        cpu: Double?,
        mem: Double?,
        disk: Double?,
        status: SnapshotConnectionStatus = .connected,
        age: TimeInterval = 0
    ) -> HostSnapshot {
        let sampled = Date().addingTimeInterval(-age)
        let curve: [SnapshotPoint] = cpu.map { c in
            (0..<20).map { i in
                SnapshotPoint(sampledAt: sampled.addingTimeInterval(Double(i - 19) * 3), value: min(100, max(0, c - 15 + Double(i) * 0.8)))
            }
        } ?? []
        return HostSnapshot(
            hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
            name: name,
            status: status,
            sampledAt: sampled,
            cpuPercent: cpu,
            memoryPercent: mem,
            temperatureCelsius: 52,
            receiveBytesPerSecond: 2_400_000,
            sendBytesPerSecond: 186_000,
            diskPercent: disk,
            cpuHistory: curve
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

    static var allNormalHosts: [HostSnapshot] {
        [
            makeHost(index: 0, name: "prod-01", cpu: 24, mem: 42, disk: 63),
            makeHost(index: 1, name: "mysql-01", cpu: 12, mem: 78, disk: 40),
            makeHost(index: 2, name: "worker-01", cpu: 37, mem: 51, disk: 22),
        ]
    }

    static var allOfflineHosts: [HostSnapshot] {
        [
            makeHost(index: 0, name: "prod-01", cpu: nil, mem: nil, disk: nil, status: .disconnected, age: 420),
            makeHost(index: 1, name: "mysql-01", cpu: nil, mem: nil, disk: nil, status: .disconnected, age: 420),
        ]
    }

    static var thirtyHosts: [HostSnapshot] {
        (0..<30).map { i in
            let hot = i < 2
            let offline = i == 29
            return makeHost(
                index: i,
                name: String(format: "node-%02d", i + 1),
                cpu: offline ? nil : (hot ? 93 : Double((i * 11) % 75 + 8)),
                mem: offline ? nil : Double((i * 17) % 80 + 10),
                disk: offline ? nil : Double((i * 13) % 75 + 15),
                status: offline ? .disconnected : .connected,
                age: offline ? 600 : 0
            )
        }
    }

    static var staleHosts: [HostSnapshot] {
        [
            makeHost(index: 0, name: "prod-01", cpu: 44, mem: 58, disk: 63, age: 2_400),
            makeHost(index: 1, name: "mysql-01", cpu: 18, mem: 71, disk: 40, age: 2_400),
        ]
    }
}

#Preview("手表首页 · 未配对") {
    WatchHomeView(model: .makePreview(hosts: [], configured: false))
}

#Preview("手表首页 · 正常") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.normalHosts))
}

#Preview("手表首页 · 全部正常") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.allNormalHosts))
}

#Preview("手表首页 · 全部离线") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.allOfflineHosts))
}

#Preview("手表首页 · 30 台") {
    WatchHomeView(model: .makePreview(hosts: WatchHomePreviewFixtures.thirtyHosts))
}

#Preview("手表首页 · 数据过期") {
    WatchHomeView(model: .makePreview(
        hosts: WatchHomePreviewFixtures.staleHosts,
        activeChannel: .cached,
        lastReceived: Date().addingTimeInterval(-2_400),
        refreshFailed: true
    ))
}
#endif
