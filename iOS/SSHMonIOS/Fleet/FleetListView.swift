import SwiftUI
import UIKit
import SSHMonShared

struct FleetDashboardView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingQuickAddServer = false
    @State private var editingServer: ServerDefinition?
    @State private var prefillConfigHost: HostSnapshot?
    @State private var moreActionsHost: HostSnapshot?
    @State private var sharingText: ShareTextItem?

    private var summary: (online: Int, attention: Int, offline: Int) {
        model.fleetSummary
    }

    private var ambientColor: Color {
        if summary.attention > 0 { return MobilePalette.amber }
        if summary.offline > 0 && summary.online == 0 { return MobilePalette.coral }
        return MobilePalette.pulse
    }

    private var spotlightHosts: [HostSnapshot] {
        guard model.filterMode == .all || model.filterMode == .attention else { return [] }
        let now = Date()
        return model.filteredHosts.filter { model.isHostHighLoad($0, now: now) }
    }

    private var regularHosts: [HostSnapshot] {
        let spotlightIDs = Set(spotlightHosts.map(\.hostID))
        return model.filteredHosts.filter { !spotlightIDs.contains($0.hostID) }
    }

    var body: some View {
        NavigationStack(path: $model.dashboardPath) {
            ZStack {
                MobileAmbientCanvas(ambientTint: ambientColor)

                List {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            fleetStatusSummaryRow
                            frostedFilterBar
                            if model.isDemoMode && model.authBundle == nil && model.localServers.isEmpty {
                                compactDemoStrip
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                    }

                    if model.filteredHosts.isEmpty {
                        Section {
                            emptyFleetState
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 24, trailing: 16))
                        }
                    } else {
                        if !spotlightHosts.isEmpty {
                            Section {
                                ForEach(spotlightHosts) { host in
                                    Button {
                                        model.dashboardPath.append(host.hostID)
                                    } label: {
                                        AnomalySpotlightCard(host: host, metadata: model.hostMetadata(host))
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        hostSwipeActions(for: host)
                                    }
                                    .contextMenu { hostContextMenu(for: host) }
                                }
                            }
                        }

                        if !regularHosts.isEmpty {
                            Section {
                                if !spotlightHosts.isEmpty {
                                    HStack {
                                        Text("运行与监控队列")
                                            .font(MobileType.captionStrong)
                                            .tracking(0.4)
                                            .foregroundStyle(MobilePalette.muted)
                                        Spacer()
                                        Text("CPU 波形 / 实时读数")
                                            .font(MobileType.micro)
                                            .foregroundStyle(MobilePalette.muted)
                                    }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 2, trailing: 20))
                                }

                                ForEach(regularHosts) { host in
                                    Button {
                                        model.dashboardPath.append(host.hostID)
                                    } label: {
                                        StocksFleetHostCard(
                                            host: host,
                                            metadata: model.hostMetadata(host),
                                            isOffline: model.isHostOffline(host)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 4.5, leading: 16, bottom: 4.5, trailing: 16))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        hostSwipeActions(for: host)
                                    }
                                    .contextMenu { hostContextMenu(for: host) }
                                }
                            }
                        }

                        Section {
                            fleetFooterCaption
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 20, trailing: 20))
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    await model.refreshSnapshotsOnce()
                }
            }
            .navigationTitle("服务器")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $model.searchQuery,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索主机名、IP 或账号"
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingQuickAddServer = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.subheadlineStrong)
                    }
                    .accessibilityLabel("添加服务器")
                }
            }
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingQuickAddServer) {
                ServerEditorSheet(existing: nil).environmentObject(model)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditorSheet(existing: srv).environmentObject(model)
            }
            .sheet(item: $prefillConfigHost) { host in
                ServerEditorSheet(existing: nil, prefillID: host.hostID, prefillName: host.name)
                    .environmentObject(model)
            }
            .sheet(item: $sharingText) { item in
                ActivityShareSheet(items: [item.text])
                    .presentationDetents([.medium, .large])
            }
            .confirmationDialog(
                moreActionsHost?.name ?? "主机操作",
                isPresented: Binding(
                    get: { moreActionsHost != nil },
                    set: { if !$0 { moreActionsHost = nil } }
                ),
                titleVisibility: .visible,
                presenting: moreActionsHost
            ) { host in
                Button("打开终端") {
                    moreActionsHost = nil
                    openTerminalOrConfigure(host)
                }
                Button("查看监控详情") {
                    moreActionsHost = nil
                    model.dashboardPath.append(host.hostID)
                }
                Button("分享连接摘要") {
                    moreActionsHost = nil
                    shareHost(host)
                }
                if let existing = model.localServers.first(where: { $0.id == host.hostID }) {
                    Button("编辑 SSH 配置") {
                        moreActionsHost = nil
                        editingServer = existing
                    }
                } else {
                    Button("绑定本机 SSH 凭据") {
                        moreActionsHost = nil
                        prefillConfigHost = host
                    }
                }
                Button("取消", role: .cancel) { moreActionsHost = nil }
            }
        }
    }

    private var fleetStatusSummaryRow: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(summary.online > 0 ? MobilePalette.mint : MobilePalette.muted)
                .frame(width: 6, height: 6)
            Text("\(summary.online) 台在线")
                .foregroundStyle(MobilePalette.secondary)

            if summary.attention > 0 {
                Text("·").foregroundStyle(MobilePalette.muted)
                Text("\(summary.attention) 台高负载")
                    .fontWeight(.semibold)
                    .foregroundStyle(MobilePalette.amber)
            }

            if summary.offline > 0 {
                Text("·").foregroundStyle(MobilePalette.muted)
                Text("\(summary.offline) 台离线")
                    .fontWeight(.medium)
                    .foregroundStyle(MobilePalette.coral)
            }

            Spacer(minLength: 4)
            if let last = model.lastPollAt {
                Text(MobileFormat.shortTime(last))
                    .font(MobileType.monoCaption)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .font(MobileType.footnote)
        .monospacedDigit()
        .padding(.horizontal, 2)
    }

    private var frostedFilterBar: some View {
        HStack(spacing: 4) {
            ForEach(FleetFilterMode.allCases) { mode in
                let selected = model.filterMode == mode
                let count = model.filterCount(for: mode)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { model.filterMode = mode }
                } label: {
                    HStack(spacing: 4) {
                        if mode == .attention && count > 0 {
                            Circle().fill(MobilePalette.amber).frame(width: 5.5, height: 5.5)
                        }
                        Text("\(mode.rawValue) \(count)")
                            .font(selected ? MobileType.captionStrong : MobileType.captionMedium)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(selected ? MobilePalette.elevated : Color.clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3.5)
        .background(MobilePalette.surface.opacity(0.85), in: Capsule())
        .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
    }

    private var compactDemoStrip: some View {
        Button {
            model.selectedTab = .settings
        } label: {
            HStack(spacing: 8) {
                Circle().fill(MobilePalette.cyan).frame(width: 6, height: 6)
                Text("当前展示演示监控舰队 · 登录账号或添加主机即可接入真实服务器")
                    .font(MobileType.captionMedium)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .background(MobilePalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var emptyFleetState: some View {
        MobileGlassCard(cornerRadius: 20, padding: 24) {
            VStack(spacing: 12) {
                MobileSlashMark(color: MobilePalette.pulse)
                    .frame(width: 24, height: 18)
                Text(model.mergedHosts.isEmpty ? "尚未接入监控主机" : "无匹配筛选结果")
                    .font(MobileType.headline)
                    .foregroundStyle(MobilePalette.text)
                Text(model.mergedHosts.isEmpty
                     ? "登录组网账号自动同步全部主机，或点击右上角 + 添加本地 SSH 服务器。"
                     : "可切换上方筛选条件或清空搜索关键词查看全部主机。")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 10) {
                    if model.mergedHosts.isEmpty {
                        Button { showingQuickAddServer = true } label: {
                            Text("添加 SSH 主机")
                                .font(MobileType.footnoteBold)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(MobilePalette.ctaFill, in: Capsule())
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(.plain)

                        Button { model.isDemoMode = true } label: {
                            Text("预览演示舰队")
                                .font(MobileType.footnoteStrong)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(MobilePalette.elevated, in: Capsule())
                                .foregroundStyle(MobilePalette.text)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            model.filterMode = .all
                            model.searchQuery = ""
                        } label: {
                            Text("重置筛选")
                                .font(MobileType.footnoteStrong)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(MobilePalette.elevated, in: Capsule())
                                .foregroundStyle(MobilePalette.text)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var fleetFooterCaption: some View {
        HStack {
            Text("点按查看详情 · 右滑或长按打开终端与更多操作")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
            Spacer()
        }
        .padding(.top, 2)
    }

    private func openTerminalOrConfigure(_ host: HostSnapshot) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if !model.openTerminalForHost(host.hostID) {
            prefillConfigHost = host
        }
    }

    private func shareHost(_ host: HostSnapshot) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        sharingText = ShareTextItem(text: model.shareSummary(for: host))
    }

    @ViewBuilder
    private func hostSwipeActions(for host: HostSnapshot) -> some View {
        Button {
            moreActionsHost = host
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        .tint(MobilePalette.cyan)

        Button {
            openTerminalOrConfigure(host)
        } label: {
            Label("终端", systemImage: "terminal.fill")
        }
        .tint(MobilePalette.pulse)
    }

    @ViewBuilder
    private func hostContextMenu(for host: HostSnapshot) -> some View {
        Button { openTerminalOrConfigure(host) } label: {
            Label("打开终端", systemImage: "terminal")
        }
        Button { model.dashboardPath.append(host.hostID) } label: {
            Label("查看监控详情", systemImage: "gauge.with.dots.needle.33percent")
        }
        Button { shareHost(host) } label: {
            Label("分享连接摘要", systemImage: "square.and.arrow.up")
        }
        if let existing = model.localServers.first(where: { $0.id == host.hostID }) {
            Button { editingServer = existing } label: {
                Label("编辑 SSH 配置", systemImage: "slider.horizontal.3")
            }
        } else {
            Button { prefillConfigHost = host } label: {
                Label("绑定本机 SSH 凭据", systemImage: "key")
            }
        }
    }
}

struct ShareTextItem: Identifiable {
    let id = UUID()
    let text: String
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
