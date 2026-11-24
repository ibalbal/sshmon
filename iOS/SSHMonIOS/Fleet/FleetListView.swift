import SwiftUI
import UIKit
import SSHMonShared

struct FleetDashboardView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @SceneStorage("ios.fleet.filter.v1") private var savedFilterRaw: String = FleetFilterMode.all.rawValue
    @Namespace private var chipNamespace
    @Namespace private var zoomNamespace

    @State private var showingQuickAddServer = false
    @State private var showingLoginSheet = false
    @State private var editingServer: ServerDefinition?
    @State private var prefillConfigHost: HostSnapshot?
    @State private var moreActionsHost: HostSnapshot?
    @State private var pendingDeleteHost: HostSnapshot?
    @State private var sharingText: ShareTextItem?
    @State private var refreshSuccessTrigger = 0
    @State private var refreshErrorTrigger = 0
    @State private var lastAttentionMemberIDs: [UUID] = []

    private var summary: (online: Int, attention: Int, offline: Int) {
        fleetStore.fleetSummary
    }

    private var ambientColor: Color {
        if summary.attention > 0 { return MobilePalette.amber }
        if summary.offline > 0 && summary.online == 0 { return MobilePalette.coral }
        return MobilePalette.pulse
    }

    private var isSearching: Bool {
        !fleetStore.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isShowingInitialSkeleton: Bool {
        authStore.authBundle != nil
            && !fleetStore.hasCompletedInitialPoll
            && fleetStore.mergedHosts.isEmpty
            && !fleetStore.isDemoMode
    }

    private var attentionHosts: [HostSnapshot] {
        guard !isSearching, fleetStore.filterMode != .offline else { return [] }
        let now = Date()
        return fleetStore.filteredHosts.filter { fleetStore.isHostHighLoad($0, now: now) }
    }

    private var regularHosts: [HostSnapshot] {
        if isSearching {
            return fleetStore.filteredHosts.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        if fleetStore.filterMode == .attention {
            return []
        }
        let attentionIDs = Set(attentionHosts.map(\.hostID))
        return fleetStore.filteredHosts.filter { !attentionIDs.contains($0.hostID) }
    }

    var body: some View {
        @Bindable var bindableModel = model
        @Bindable var bindableFleet = fleetStore

        NavigationStack(path: $bindableModel.dashboardPath) {
            ZStack {
                MobileAmbientCanvas(ambientTint: ambientColor)

                List {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            filterChipBar

                            if !fleetStore.pollError.isEmpty && !fleetStore.isDemoMode {
                                pollErrorBanner
                                    .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
                            }

                            if fleetStore.isDemoMode && authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                                demoModeBanner
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: MobileMetrics.horizontalPadding, bottom: 6, trailing: MobileMetrics.horizontalPadding))
                    }

                    if isShowingInitialSkeleton {
                        skeletonSection
                    } else if fleetStore.filteredHosts.isEmpty {
                        Section {
                            emptyStateView
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 12, leading: MobileMetrics.horizontalPadding, bottom: 24, trailing: MobileMetrics.horizontalPadding))
                        }
                    } else {
                        if !attentionHosts.isEmpty {
                            Section {
                                ForEach(attentionHosts) { host in
                                    hostRowButton(host, inAttentionGroup: true)
                                }
                            } header: {
                                Text("需要关注")
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(MobilePalette.amber)
                                    .textCase(nil)
                                    .padding(.leading, 4)
                            }
                            .motionAwareTransition(.opacity.combined(with: .move(edge: .top)))
                        }

                        if !regularHosts.isEmpty {
                            Section {
                                ForEach(regularHosts) { host in
                                    hostRowButton(host, inAttentionGroup: false)
                                }
                            } header: {
                                Text(isSearching ? "搜索结果" : (fleetStore.filterMode == .offline ? "离线" : "全部"))
                                    .font(MobileType.footnoteStrong)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .textCase(nil)
                                    .padding(.leading, 4)
                            }
                            .motionAwareTransition(.opacity.combined(with: .move(edge: .top)))
                        }

                        Section {
                            footerView
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 6, leading: MobileMetrics.horizontalPadding, bottom: 20, trailing: MobileMetrics.horizontalPadding))
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(14)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await model.refreshSnapshotsOnce()
                    if fleetStore.pollError.isEmpty {
                        refreshSuccessTrigger += 1
                    } else {
                        refreshErrorTrigger += 1
                    }
                }
                .sensoryFeedback(.success, trigger: refreshSuccessTrigger)
                .sensoryFeedback(.error, trigger: refreshErrorTrigger)
            }
            .navigationTitle("服务器")
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $bindableFleet.searchQuery,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索主机名、地址或标签"
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingQuickAddServer = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("添加主机")
                }
            }
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
                    .zoomTransitionDestination(sourceID: hostID, in: zoomNamespace)
            }
            .onAppear {
                if let restored = FleetFilterMode(rawValue: savedFilterRaw) {
                    fleetStore.filterMode = restored
                }
                lastAttentionMemberIDs = attentionHosts.map(\.hostID)
            }
            .onChange(of: attentionHosts.map(\.hostID)) { oldIDs, newIDs in
                guard oldIDs != newIDs else { return }
                let anim = MobileMotion.animation(for: .content, reduceMotion: reduceMotion)
                withAnimation(anim) {
                    lastAttentionMemberIDs = newIDs
                }
            }
            .sheet(isPresented: $showingQuickAddServer) {
                ServerEditorSheet(existing: nil)
            }
            .sheet(isPresented: $showingLoginSheet) {
                CloudAccountSheet()
            }
            .sheet(item: $editingServer) { srv in
                ServerEditorSheet(existing: srv)
            }
            .sheet(item: $prefillConfigHost) { host in
                ServerEditorSheet(existing: nil, prefillID: host.hostID, prefillName: host.name)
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
                Button("查看详情") {
                    moreActionsHost = nil
                    model.dashboardPath.append(host.hostID)
                }
                Button("复制地址") {
                    moreActionsHost = nil
                    copyHostAddress(host)
                }
                if let existing = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
                    Button("编辑 SSH 配置") {
                        moreActionsHost = nil
                        editingServer = existing
                    }
                    Button("删除主机", role: .destructive) {
                        moreActionsHost = nil
                        pendingDeleteHost = host
                    }
                } else {
                    Button("配置 SSH 凭据") {
                        moreActionsHost = nil
                        prefillConfigHost = host
                    }
                }
                Button("取消", role: .cancel) { moreActionsHost = nil }
            }
            .confirmationDialog(
                "确认删除此主机？",
                isPresented: Binding(
                    get: { pendingDeleteHost != nil },
                    set: { if !$0 { pendingDeleteHost = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteHost
            ) { host in
                Button("删除「\(host.name)」及凭据", role: .destructive) {
                    model.deleteServer(id: host.hostID)
                    pendingDeleteHost = nil
                }
                Button("取消", role: .cancel) { pendingDeleteHost = nil }
            }
        }
    }

    // MARK: - Filter Chips

    private var filterChipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(FleetFilterMode.allCases) { mode in
                    let selected = fleetStore.filterMode == mode
                    let count = fleetStore.filterCount(for: mode)
                    Button {
                        let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
                        withAnimation(anim) {
                            fleetStore.filterMode = mode
                            savedFilterRaw = mode.rawValue
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(mode.rawValue)
                            Text("\(count)")
                                .monospacedDigit()
                                .opacity(0.85)
                                .contentTransition(.numericText(value: Double(count)))
                                .motionAware(MobileMotion.value, value: count)
                        }
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(selected ? MobilePalette.background : MobilePalette.text)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(MobilePalette.text)
                                    .matchedGeometryEffect(id: "chipBG", in: chipNamespace)
                            } else {
                                Capsule()
                                    .fill(MobilePalette.surface)
                                    .overlay(
                                        Capsule().strokeBorder(MobilePalette.line, lineWidth: 0.5)
                                    )
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        }
        .sensoryFeedback(.selection, trigger: fleetStore.filterMode)
    }

    // MARK: - Host Row

    private func hostRowButton(_ host: HostSnapshot, inAttentionGroup: Bool) -> some View {
        let health = fleetStore.hostHealth(host)
        return Button {
            model.dashboardPath.append(host.hostID)
        } label: {
            FleetHostRow(host: host, health: health)
                .padding(.leading, 14)
        }
        .buttonStyle(.plain)
        .zoomTransitionSource(id: host.hostID, in: zoomNamespace)
        .listRowBackground(inAttentionGroup ? MobilePalette.attentionFill : MobilePalette.surface)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
        .listRowSeparatorTint(MobilePalette.line)
        .motionAwareTransition(.opacity.combined(with: .move(edge: .top)))
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                openTerminalOrConfigure(host)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            .tint(MobilePalette.pulse)

            Button {
                moreActionsHost = host
            } label: {
                Label("更多", systemImage: "ellipsis")
            }
            .tint(MobilePalette.muted)
        }
        .contextMenu {
            hostContextMenu(for: host)
        } preview: {
            HostRowContextPreview(host: host, health: health)
        }
    }

    // MARK: - Banners, Skeleton, Empty & Footer

    private var pollErrorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.amber)
            Text(fleetStore.pollError)
                .font(MobileType.footnote)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button("重试") {
                Task { await model.refreshSnapshotsOnce() }
            }
            .font(MobileType.footnoteStrong)
            .foregroundStyle(MobilePalette.pulse)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(MobilePalette.attentionFill, in: RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: MobileMetrics.groupCornerRadius, style: .continuous)
                .strokeBorder(MobilePalette.amber.opacity(0.35), lineWidth: 0.5)
        )
    }

    private var demoModeBanner: some View {
        Button {
            showingLoginSheet = true
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(MobilePalette.cyan)
                    .frame(width: 6, height: 6)
                Text("当前为演示数据 · 登录账号或添加主机以接入真实服务器")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(MobilePalette.line, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var skeletonSection: some View {
        Section {
            ForEach(0..<4, id: \.self) { index in
                FleetHostRow(
                    host: HostSnapshot(
                        hostID: UUID(),
                        name: "production-server-0\(index + 1)",
                        status: .connected,
                        sampledAt: Date(),
                        cpuPercent: 42,
                        memoryPercent: 60,
                        diskPercent: 50
                    ),
                    health: .normal
                )
                .padding(.leading, 14)
                .redacted(reason: .placeholder)
                .skeletonBreathing()
                .listRowBackground(MobilePalette.surface)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            }
        } header: {
            Text("正在加载")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.secondary)
                .textCase(nil)
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if fleetStore.mergedHosts.isEmpty {
            if authStore.authBundle == nil {
                ContentUnavailableView {
                    Label {
                        Text("尚未接入服务器")
                    } icon: {
                        Image(systemName: "server.rack")
                            .foregroundStyle(MobilePalette.pulse)
                            .symbolEffect(.pulse, isActive: !reduceMotion)
                    }
                } description: {
                    Text("登录组网账号同步全部云端主机，添加本地 SSH 主机，或先体验演示数据。")
                } actions: {
                    VStack(spacing: 10) {
                        Button {
                            showingLoginSheet = true
                        } label: {
                            Text("登录账号")
                                .font(MobileType.subheadlineStrong)
                                .frame(maxWidth: 220, minHeight: MobileMetrics.minTapSize)
                                .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(PressableButtonStyle())

                        HStack(spacing: 10) {
                            Button {
                                showingQuickAddServer = true
                            } label: {
                                Text("添加 SSH 主机")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MobilePalette.line, lineWidth: 0.5))
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(PressableButtonStyle())

                            Button {
                                fleetStore.isDemoMode = true
                            } label: {
                                Text("体验演示")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(MobilePalette.line, lineWidth: 0.5))
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(PressableButtonStyle())
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("暂无服务器", systemImage: "server.rack")
                } description: {
                    Text("当前账号下尚未上报节点，可添加一台本地 SSH 主机或在远端部署 sshmon-netd。")
                } actions: {
                    Button {
                        showingQuickAddServer = true
                    } label: {
                        Text("添加 SSH 主机")
                            .font(MobileType.subheadlineStrong)
                            .padding(.horizontal, 20)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        } else {
            ContentUnavailableView {
                Label("无匹配服务器", systemImage: "magnifyingglass")
            } description: {
                Text("尝试更换搜索关键词或切换上方筛选条件。")
            } actions: {
                Button("重置筛选") {
                    let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        fleetStore.filterMode = .all
                        savedFilterRaw = FleetFilterMode.all.rawValue
                        fleetStore.searchQuery = ""
                    }
                }
                .buttonStyle(.bordered)
                .tint(MobilePalette.pulse)
            }
        }
    }

    private var footerView: some View {
        let timeText = fleetStore.lastPollAt.map { MobileFormat.clockTime($0) } ?? MobileFormat.clockTime(Date())
        let sourceText: String = {
            if fleetStore.isDemoMode && authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                return "演示数据"
            }
            if let bundle = authStore.authBundle {
                let host = WatchEndpoint.displayHost(from: bundle.serverUrl)
                return host.isEmpty ? "云端" : "云端 \(host)"
            }
            return "本地主机"
        }()

        return Text("上次更新 \(timeText) · \(sourceText)")
            .font(MobileType.caption)
            .monospacedDigit()
            .foregroundStyle(MobilePalette.muted)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    // MARK: - Actions & Context Menu

    private func openTerminalOrConfigure(_ host: HostSnapshot) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if !model.openTerminalForHost(host.hostID) {
            prefillConfigHost = host
        }
    }

    private func copyHostAddress(_ host: HostSnapshot) {
        let address: String
        if let srv = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
            address = srv.host.isEmpty ? host.name : "\(srv.username)@\(srv.host):\(srv.port)"
        } else {
            address = host.name
        }
        UIPasteboard.general.string = address
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    @ViewBuilder
    private func hostContextMenu(for host: HostSnapshot) -> some View {
        Button { openTerminalOrConfigure(host) } label: {
            Label("打开终端", systemImage: "terminal")
        }
        Button { model.dashboardPath.append(host.hostID) } label: {
            Label("查看详情", systemImage: "chart.xyaxis.line")
        }
        Button { copyHostAddress(host) } label: {
            Label("复制地址", systemImage: "doc.on.doc")
        }
        if let existing = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
            Button { editingServer = existing } label: {
                Label("编辑 SSH 配置", systemImage: "slider.horizontal.3")
            }
            Divider()
            Button(role: .destructive) { pendingDeleteHost = host } label: {
                Label("删除", systemImage: "trash")
            }
        } else {
            Button { prefillConfigHost = host } label: {
                Label("配置 SSH 凭据", systemImage: "key")
            }
        }
    }
}

private struct HostRowContextPreview: View {
    let host: HostSnapshot
    let health: HostHealth

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StatusDotView(health: health)
                Text(host.name)
                    .font(MobileType.headline)
                    .foregroundStyle(MobilePalette.text)
                Spacer()
                Text(health == .offline ? "离线" : (health == .attention ? "需要关注" : "在线"))
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(health.color)
            }

            if health != .offline && health != .noData {
                HStack(spacing: 10) {
                    previewStat("CPU", host.cpuPercent)
                    previewStat("内存", host.memoryPercent)
                    previewStat("磁盘", host.diskPercent)
                }

                HStack {
                    Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond))")
                        .foregroundStyle(MobilePalette.cyan)
                    Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond))")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text(MobileFormat.temperature(host.temperatureCelsius))
                        .foregroundStyle(MobilePalette.text)
                }
                .font(MobileType.footnote)
                .monospacedDigit()
            } else {
                Text(health == .offline ? FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt) : "等待数据上报")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(16)
        .frame(width: 300)
        .background(MobilePalette.surface)
    }

    private func previewStat(_ title: String, _ value: Double?) -> some View {
        let hot = HostHealth.isMetricAttention(value)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
            Text(MobileFormat.percent(value))
                .font(MobileType.tileMetric)
                .monospacedDigit()
                .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(hot ? MobilePalette.attentionFill : MobilePalette.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: All Fleet List States, Dark & Light)

#if DEBUG
@MainActor
private struct FleetListPreviewHost: View {
    let model: MobileAppModel

    init(
        hosts: [HostSnapshot] = FleetStore.demoFleetSnapshots(),
        loggedIn: Bool = true,
        isDemo: Bool = false,
        hasPolled: Bool = true,
        pollError: String = "",
        searchQuery: String = ""
    ) {
        let m = MobileAppModel(autoBootstrap: false)
        if loggedIn {
            m.authStore.configureForPreview(serverURL: "https://api.sshmon.com", username: "y")
        }
        m.fleetStore.configureForPreview(
            cloudHosts: hosts,
            isDemoMode: isDemo,
            hasCompletedInitialPoll: hasPolled,
            pollError: pollError,
            lastPollAt: Date(),
            searchQuery: searchQuery
        )
        self.model = m
    }

    var body: some View {
        FleetDashboardView()
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.watchBridge)
    }
}

@MainActor
private enum FleetListPreviewFixtures {
    static var normalWithoutAttention: [HostSnapshot] {
        FleetStore.demoFleetSnapshots().filter { !HostHealth.isMetricAttention($0.cpuPercent) }
    }

    static var offlineOnly: [HostSnapshot] {
        FleetStore.demoFleetSnapshots().filter { $0.status == .disconnected }
    }

    static var twoHundredHosts: [HostSnapshot] {
        let now = Date()
        return (1...200).map { idx in
            let cpu = idx <= 4 ? Double(90 + idx % 8) : Double((idx * 17) % 80 + 5)
            return HostSnapshot(
                hostID: UUID(),
                name: String(format: "cluster-node-%03d", idx),
                status: idx % 25 == 0 ? .disconnected : .connected,
                sampledAt: idx % 25 == 0 ? now.addingTimeInterval(-600) : now,
                cpuPercent: cpu,
                memoryPercent: Double((idx * 23) % 85 + 10),
                diskPercent: Double((idx * 13) % 80 + 12),
                cpuHistory: [SnapshotPoint(sampledAt: now.addingTimeInterval(-10), value: cpu - 4), SnapshotPoint(sampledAt: now, value: cpu)]
            )
        }
    }
}

#Preview("服务器 · 正常有关注 深色") { FleetListPreviewHost().preferredColorScheme(.dark) }
#Preview("服务器 · 正常有关注 浅色") { FleetListPreviewHost().preferredColorScheme(.light) }
#Preview("服务器 · 正常无关注 深色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.normalWithoutAttention).preferredColorScheme(.dark) }
#Preview("服务器 · 正常无关注 浅色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.normalWithoutAttention).preferredColorScheme(.light) }
#Preview("服务器 · 首次加载骨架 深色") { FleetListPreviewHost(hosts: [], hasPolled: false).preferredColorScheme(.dark) }
#Preview("服务器 · 首次加载骨架 浅色") { FleetListPreviewHost(hosts: [], hasPolled: false).preferredColorScheme(.light) }
#Preview("服务器 · 只有离线 深色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.offlineOnly).preferredColorScheme(.dark) }
#Preview("服务器 · 只有离线 浅色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.offlineOnly).preferredColorScheme(.light) }
#Preview("服务器 · 0台未登录 深色") { FleetListPreviewHost(hosts: [], loggedIn: false).preferredColorScheme(.dark) }
#Preview("服务器 · 0台未登录 浅色") { FleetListPreviewHost(hosts: [], loggedIn: false).preferredColorScheme(.light) }
#Preview("服务器 · 0台已登录 深色") { FleetListPreviewHost(hosts: [], loggedIn: true).preferredColorScheme(.dark) }
#Preview("服务器 · 0台已登录 浅色") { FleetListPreviewHost(hosts: [], loggedIn: true).preferredColorScheme(.light) }
#Preview("服务器 · 200台 深色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.twoHundredHosts).preferredColorScheme(.dark) }
#Preview("服务器 · 200台 浅色") { FleetListPreviewHost(hosts: FleetListPreviewFixtures.twoHundredHosts).preferredColorScheme(.light) }
#Preview("服务器 · 搜索无结果 深色") { FleetListPreviewHost(searchQuery: "nonexistent-host").preferredColorScheme(.dark) }
#Preview("服务器 · 搜索无结果 浅色") { FleetListPreviewHost(searchQuery: "nonexistent-host").preferredColorScheme(.light) }
#Preview("服务器 · 网络错误横幅 深色") { FleetListPreviewHost(pollError: "连接服务器超时，请检查网络或服务器状态。").preferredColorScheme(.dark) }
#Preview("服务器 · 网络错误横幅 浅色") { FleetListPreviewHost(pollError: "连接服务器超时，请检查网络或服务器状态。").preferredColorScheme(.light) }
#Preview("服务器 · 演示模式 深色") { FleetListPreviewHost(hosts: [], loggedIn: false, isDemo: true).preferredColorScheme(.dark) }
#Preview("服务器 · 演示模式 浅色") { FleetListPreviewHost(hosts: [], loggedIn: false, isDemo: true).preferredColorScheme(.light) }
#Preview("服务器 · AX3 深色") { FleetListPreviewHost().environment(\.dynamicTypeSize, .accessibility3).preferredColorScheme(.dark) }
#Preview("服务器 · AX3 浅色") { FleetListPreviewHost().environment(\.dynamicTypeSize, .accessibility3).preferredColorScheme(.light) }
#endif
