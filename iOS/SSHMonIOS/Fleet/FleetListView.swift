import SwiftUI
import UIKit
import SSHMonShared

struct FleetDashboardView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @SceneStorage("ios.fleet.filter.v1") private var savedFilterRaw: String = FleetFilterMode.all.rawValue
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
    @State private var resumeTerminalTrigger = 0
    @State private var lastAttentionMemberIDs: [UUID] = []

    private var summary: (online: Int, attention: Int, offline: Int) {
        fleetStore.fleetSummary
    }

    private var totalHostsCount: Int {
        fleetStore.mergedHosts.count
    }

    private var aggregateInboundBytesPerSec: Double? {
        let rates = fleetStore.mergedHosts
            .filter { !fleetStore.isHostOffline($0) }
            .compactMap(\.receiveBytesPerSecond)
            .filter { $0.isFinite && $0 >= 0 }
        guard !rates.isEmpty else { return nil }
        return rates.reduce(0, +)
    }

    private var quickResumeTarget: (title: String, sessionID: UUID?, host: HostSnapshot?, isLiveSession: Bool)? {
        if let activeID = terminalStore.selectedSessionID,
           let session = terminalStore.sessions.first(where: { $0.id == activeID }) {
            return (session.title, session.id, nil, true)
        }
        if let firstSession = terminalStore.sessions.first {
            return (firstSession.title, firstSession.id, nil, true)
        }
        if let primaryHost = fleetStore.mergedHosts.first(where: { !fleetStore.isHostOffline($0) }) ?? fleetStore.mergedHosts.first {
            return (primaryHost.name, nil, primaryHost, false)
        }
        return nil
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

        NavigationStack(path: $bindableModel.dashboardPath) {
            fleetListCore
                .modifier(LegacyFleetSearchModifier())
                .navigationTitle("服务器")
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showingQuickAddServer = true
                        } label: {
                            Image(systemName: "plus")
                                .font(MobileType.headline)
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
                    let anim = MobileMotion.resolved(MobileMotion.springInteractive, reduceMotion: reduceMotion)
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

    // MARK: - Main Apple Native Inset-Grouped Fleet List

    private var fleetListCore: some View {
        List {
            if !isShowingInitialSkeleton && totalHostsCount > 0 {
                Section {
                    serverOpsSummaryCard
                        .staggeredAppear(index: 0)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(MobilePalette.surface)
                }
            }

            if !fleetStore.pollError.isEmpty && !fleetStore.isDemoMode {
                Section {
                    pollErrorBanner
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
            }

            if fleetStore.isDemoMode && authStore.authBundle == nil && fleetStore.localServers.isEmpty {
                Section {
                    demoModeBanner
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(MobilePalette.surface)
                }
            }

            if isShowingInitialSkeleton {
                skeletonSection
            } else if fleetStore.filteredHosts.isEmpty {
                Section {
                    emptyStateView
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 24, trailing: 0))
                }
            } else {
                if !attentionHosts.isEmpty {
                    Section {
                        ForEach(attentionHosts) { host in
                            hostRowCell(host)
                        }
                    } header: {
                        HStack {
                            Text("需要关注 · \(attentionHosts.count)")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.amber)
                            Spacer()
                            Text("CPU / SSH")
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.muted)
                        }
                        .textCase(nil)
                    }
                }

                if !regularHosts.isEmpty {
                    Section {
                        ForEach(regularHosts) { host in
                            hostRowCell(host)
                        }
                    } header: {
                        HStack {
                            Text(regularSectionTitle)
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.secondary)
                            Spacer()
                            filterPickerMenu
                        }
                        .textCase(nil)
                    }
                }

                Section {
                    EmptyView()
                } footer: {
                    footerView
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(16)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.background.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: fleetStore.filterMode)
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

    private var regularSectionTitle: String {
        if isSearching { return "搜索结果 · \(regularHosts.count)" }
        switch fleetStore.filterMode {
        case .all: return "节点列表 · \(regularHosts.count)"
        case .attention: return "高负载节点 · \(regularHosts.count)"
        case .offline: return "离线节点 · \(regularHosts.count)"
        }
    }

    // MARK: - Top Server Ops Summary Card (Online Count + 1-Tap SSH Resume + 3-Col Ops Strip)

    private var serverOpsSummaryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(summary.online)")
                            .font(.system(.title, design: .monospaced, weight: .bold))
                            .foregroundStyle(MobilePalette.text)
                            .contentTransition(.numericText(value: Double(summary.online)))
                            .motionAware(MobileMotion.value, value: summary.online)
                        Text("/\(totalHostsCount)")
                            .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                            .foregroundStyle(MobilePalette.muted)
                    }
                    Text("在线节点")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.secondary)
                }

                Spacer(minLength: 8)

                if let target = quickResumeTarget, !dynamicTypeSize.isAccessibilitySize {
                    Button {
                        resumeTerminalTrigger += 1
                        if let sid = target.sessionID {
                            terminalStore.selectedSessionID = sid
                            model.isPresentingTerminal = true
                        } else if let host = target.host {
                            openTerminalOrConfigure(host)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(target.isLiveSession ? MobilePalette.pulse : MobilePalette.accentText)
                                .frame(width: 6, height: 6)
                            Text(">_ \(target.title)")
                                .font(MobileType.monoCaptionStrong)
                                .foregroundStyle(MobilePalette.accentText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .sensoryFeedback(.impact(weight: .medium), trigger: resumeTerminalTrigger)
                    .accessibilityLabel("快速进入 \(target.title) 终端")
                }
            }

            Divider().overlay(MobilePalette.line)

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    opsMetricButton(
                        title: "异常负载",
                        value: summary.attention > 0 ? "\(summary.attention) 台 ≥90%" : "0 台",
                        valueColor: summary.attention > 0 ? MobilePalette.amber : MobilePalette.text,
                        selected: fleetStore.filterMode == .attention,
                        alignment: .leading
                    ) {
                        selectFilter(fleetStore.filterMode == .attention ? .all : .attention)
                    }
                    opsMetricButton(
                        title: "离线节点",
                        value: summary.offline > 0 ? "\(summary.offline) 台中断" : "0 台",
                        valueColor: summary.offline > 0 ? MobilePalette.coral : MobilePalette.text,
                        selected: fleetStore.filterMode == .offline,
                        alignment: .leading
                    ) {
                        selectFilter(fleetStore.filterMode == .offline ? .all : .offline)
                    }
                    opsMetricButton(
                        title: "聚合下行",
                        value: aggregateInboundBytesPerSec.map { "↓ \(MobileFormat.rate($0, compact: true))" } ?? "—",
                        valueColor: MobilePalette.text,
                        selected: fleetStore.filterMode == .all,
                        alignment: .leading
                    ) {
                        selectFilter(.all)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    opsMetricButton(
                        title: "异常负载",
                        value: summary.attention > 0 ? "\(summary.attention) 台 ≥90%" : "0 台平稳",
                        valueColor: summary.attention > 0 ? MobilePalette.amber : MobilePalette.text,
                        selected: fleetStore.filterMode == .attention,
                        alignment: .leading
                    ) {
                        selectFilter(fleetStore.filterMode == .attention ? .all : .attention)
                    }

                    opsMetricButton(
                        title: "离线节点",
                        value: summary.offline > 0 ? "\(summary.offline) 台中断" : "全部在线",
                        valueColor: summary.offline > 0 ? MobilePalette.coral : MobilePalette.pulse,
                        selected: fleetStore.filterMode == .offline,
                        alignment: .leading
                    ) {
                        selectFilter(fleetStore.filterMode == .offline ? .all : .offline)
                    }

                    opsMetricButton(
                        title: "聚合下行",
                        value: aggregateInboundBytesPerSec.map { "↓ \(MobileFormat.rate($0, compact: true))" } ?? "—",
                        valueColor: MobilePalette.text,
                        selected: false,
                        alignment: .trailing
                    ) {
                        selectFilter(.all)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func opsMetricButton(
        title: String,
        value: String,
        valueColor: Color,
        selected: Bool,
        alignment: HorizontalAlignment,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: alignment, spacing: 3) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(MobileType.micro)
                        .foregroundStyle(selected ? MobilePalette.accentText : MobilePalette.muted)
                    if selected {
                        Circle()
                            .fill(MobilePalette.accentText)
                            .frame(width: 4.5, height: 4.5)
                    }
                }
                Text(value)
                    .font(MobileType.monoFootnoteStrong)
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity, alignment: alignment == .trailing ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }

    private var filterPickerMenu: some View {
        Menu {
            ForEach(FleetFilterMode.allCases) { mode in
                Button {
                    selectFilter(mode)
                } label: {
                    let count = fleetStore.filterCount(for: mode)
                    if fleetStore.filterMode == mode {
                        Label("\(mode.rawValue) (\(count))", systemImage: "checkmark")
                    } else {
                        Text("\(mode.rawValue) (\(count))")
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(fleetStore.filterMode.rawValue)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .font(MobileType.captionStrong)
            .foregroundStyle(MobilePalette.accentText)
        }
    }

    private func selectFilter(_ mode: FleetFilterMode) {
        let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
        withAnimation(anim) {
            fleetStore.filterMode = mode
            savedFilterRaw = mode.rawValue
        }
    }

    // MARK: - Host Cell inside Native InsetGrouped Card

    private func hostRowCell(_ host: HostSnapshot) -> some View {
        let health = fleetStore.hostHealth(host)
        let endpoint = conciseEndpoint(for: host)

        return FleetHostRow(
            host: host,
            health: health,
            endpointLabel: endpoint,
            onOpenDetail: {
                model.dashboardPath.append(host.hostID)
            },
            onQuickTerminal: {
                openTerminalOrConfigure(host)
            }
        )
        .zoomTransitionSource(id: host.hostID, in: zoomNamespace)
        .listRowBackground(MobilePalette.surface)
        .listRowInsets(EdgeInsets())
        .listRowSeparatorTint(MobilePalette.line)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
        .motionAwareTransition(.opacity.combined(with: .move(edge: .top)))
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                openTerminalOrConfigure(host)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            .tint(MobilePalette.accent)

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
            HostRowContextPreview(host: host, health: health, endpoint: endpoint)
        }
    }

    private func conciseEndpoint(for host: HostSnapshot) -> String {
        if let srv = fleetStore.localServers.first(where: { $0.id == host.hostID }) {
            if srv.isPeerSelfHost { return "组网直连" }
            if !srv.host.isEmpty { return srv.host }
        }
        if authStore.daemonStatus.peers.contains(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == host.hostID }) {
            return "组网直连"
        }
        if let rx = host.receiveBytesPerSecond, !fleetStore.isHostOffline(host) {
            return "↓\(MobileFormat.rate(rx, compact: true))"
        }
        return "云端节点"
    }

    // MARK: - Banners, Skeleton, Empty & Footer

    private var pollErrorBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .font(MobileType.subheadlineStrong)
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
            .foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .serverCard(fill: MobilePalette.surface, border: MobilePalette.amber.opacity(0.30))
    }

    private var demoModeBanner: some View {
        Button {
            showingLoginSheet = true
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(MobilePalette.accentText)
                    .frame(width: 6, height: 6)
                Text("当前为演示数据 · 登录账号或添加 SSH 主机")
                    .font(MobileType.captionMedium)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
        }
        .buttonStyle(.plain)
    }

    private var skeletonSection: some View {
        Section {
            ForEach(0..<4, id: \.self) { index in
                FleetHostRow(
                    host: HostSnapshot(
                        hostID: UUID(),
                        name: "prod-node-0\(index + 1)",
                        status: .connected,
                        sampledAt: Date(),
                        cpuPercent: 42,
                        memoryPercent: 60,
                        diskPercent: 50
                    ),
                    health: .normal,
                    endpointLabel: "10.0.0.1\(index)"
                )
                .redacted(reason: .placeholder)
                .skeletonBreathing()
                .listRowBackground(MobilePalette.surface)
                .listRowInsets(EdgeInsets())
            }
        } header: {
            Text("正在同步节点")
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
                            .foregroundStyle(MobilePalette.accentText)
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
                                .background(MobilePalette.ctaFill, in: Capsule())
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(PressableButtonStyle())

                        HStack(spacing: 10) {
                            Button {
                                showingQuickAddServer = true
                            } label: {
                                Text("添加 SSH 主机")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .serverCard(cornerRadius: 999)
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(PressableButtonStyle())

                            Button {
                                fleetStore.isDemoMode = true
                            } label: {
                                Text("体验演示")
                                    .font(MobileType.footnoteStrong)
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: MobileMetrics.minTapSize)
                                    .serverCard(cornerRadius: 999)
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
                            .padding(.horizontal, 22)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.ctaFill, in: Capsule())
                            .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
        } else {
            ContentUnavailableView {
                Label("无匹配服务器", systemImage: "magnifyingglass")
            } description: {
                Text("尝试更换搜索关键词或切换筛选条件。")
            } actions: {
                Button("重置筛选") {
                    selectFilter(.all)
                    fleetStore.searchQuery = ""
                }
                .buttonStyle(.bordered)
                .tint(MobilePalette.accentText)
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
                return host.isEmpty ? "云端" : host
            }
            return "本地 SSH"
        }()

        return Text("更新于 \(timeText) · \(sourceText) · 右滑或点 >_ 直达终端")
            .font(MobileType.monoMicro)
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

/// On iOS 17–25, keeps the navigation-bar drawer `.searchable` on FleetDashboardView.
/// On iOS 26+, search lives in the detached Liquid Glass Search Orb (`FleetSearchTabView`).
private struct LegacyFleetSearchModifier: ViewModifier {
    @Environment(FleetStore.self) private var fleetStore

    func body(content: Content) -> some View {
        @Bindable var bindableFleet = fleetStore
        if #available(iOS 26.0, *) {
            content
        } else {
            content.searchable(
                text: $bindableFleet.searchQuery,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索主机名、IP 或用户名"
            )
        }
    }
}

/// Dedicated Search tab for iOS 26+ detached Liquid Glass Search Orb (`Tab(role: .search)`).
struct FleetSearchTabView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore

    @State private var query: String = ""
    @State private var searchPath: [UUID] = []
    @State private var prefillConfigHost: HostSnapshot?

    private var matchingHosts: [HostSnapshot] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = fleetStore.mergedHosts
        guard !trimmed.isEmpty else { return all }
        return all.filter { host in
            let srvMatch = fleetStore.localServers.first(where: { $0.id == host.hostID }).map {
                $0.host.lowercased().contains(trimmed) || $0.username.lowercased().contains(trimmed)
            } ?? false
            return host.name.lowercased().contains(trimmed)
                || host.hostID.uuidString.lowercased().contains(trimmed)
                || srvMatch
        }
    }

    var body: some View {
        NavigationStack(path: $searchPath) {
            Group {
                if matchingHosts.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(MobilePalette.background.ignoresSafeArea())
                } else {
                    List {
                        Section {
                            ForEach(matchingHosts) { host in
                                let health = fleetStore.hostHealth(host)
                                let ep = fleetStore.localServers.first(where: { $0.id == host.hostID })?.host ?? "云端节点"
                                FleetHostRow(
                                    host: host,
                                    health: health,
                                    endpointLabel: ep,
                                    onOpenDetail: { searchPath.append(host.hostID) },
                                    onQuickTerminal: {
                                        if !model.openTerminalForHost(host.hostID) {
                                            prefillConfigHost = host
                                        }
                                    }
                                )
                                .listRowBackground(MobilePalette.surface)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparatorTint(MobilePalette.line)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
                            }
                        } header: {
                            Text(query.isEmpty ? "全部可搜索节点（\(matchingHosts.count)）" : "匹配结果（\(matchingHosts.count)）")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.secondary)
                                .textCase(nil)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.background.ignoresSafeArea())
                }
            }
            .navigationTitle("搜索服务器")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: "搜索主机名、IP 或用户名")
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
            }
            .sheet(item: $prefillConfigHost) { host in
                ServerEditorSheet(existing: nil, prefillID: host.hostID, prefillName: host.name)
            }
        }
    }
}

private struct HostRowContextPreview: View {
    let host: HostSnapshot
    let health: HostHealth
    let endpoint: String

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                HardwareLEDBadge(code: FleetHostRow.inferRoleCode(name: host.name), health: health)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                    Text(endpoint)
                        .font(MobileType.monoCaption)
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer()
                Text(health == .offline ? "离线" : (health == .attention ? "高负载" : "在线"))
                    .font(MobileType.monoCaptionStrong)
                    .foregroundStyle(health.color)
            }

            if health != .offline && health != .noData {
                HStack(spacing: 12) {
                    previewStat("CPU", host.cpuPercent)
                    previewStat("MEM", host.memoryPercent)
                    previewStat("DISK", host.diskPercent)
                }
                HStack {
                    Text("↓ \(MobileFormat.rate(host.receiveBytesPerSecond))")
                    Text("↑ \(MobileFormat.rate(host.sendBytesPerSecond))")
                    Spacer()
                    Text(MobileFormat.temperature(host.temperatureCelsius))
                }
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.secondary)
            } else {
                Text(health == .offline ? FleetHostRow.offlineDurationLabel(sampledAt: host.sampledAt) : "等待数据上报")
                    .font(MobileType.footnote)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(16)
        .frame(width: 304)
        .background(MobilePalette.surface)
    }

    private func previewStat(_ title: String, _ value: Double?) -> some View {
        let hot = HostHealth.isMetricAttention(value)
        return VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.muted)
            Text(MobileFormat.percent(value))
                .font(.system(.headline, design: .monospaced, weight: .bold))
                .foregroundStyle(hot ? MobilePalette.amber : MobilePalette.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

// MARK: - Previews (All Fleet List States, Dark & Light + AX3)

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

#Preview("服务器 · 深色") { FleetListPreviewHost().preferredColorScheme(.dark) }
#Preview("服务器 · 浅色") { FleetListPreviewHost().preferredColorScheme(.light) }
#Preview("服务器 · AX3") { FleetListPreviewHost().environment(\.dynamicTypeSize, .accessibility3).preferredColorScheme(.dark) }
#endif
