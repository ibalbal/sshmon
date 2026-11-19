import SwiftUI
import UIKit
import SSHMonShared

struct FleetDashboardView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingQuickAddServer = false
    @State private var showingJumpChannels = false
    @State private var editingServer: ServerDefinition?
    @State private var prefillConfigHost: HostSnapshot?
    @State private var pendingDeleteServer: ServerDefinition?
    @State private var sharingText: ShareTextItem?
    @State private var isSearchExpanded = false
    @FocusState private var searchFocused: Bool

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

                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        topHeader
                        if isSearchExpanded || !model.searchQuery.isEmpty {
                            inlineSearchField
                        }
                        frostedFilterBar
                        if model.isDemoMode && model.authBundle == nil && model.localServers.isEmpty {
                            compactDemoStrip
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 8)

                    if model.filteredHosts.isEmpty {
                        ScrollView(showsIndicators: false) {
                            emptyFleetState
                                .padding(.horizontal, 16)
                                .padding(.top, 6)
                                .padding(.bottom, 24)
                        }
                        .refreshable {
                            await model.refreshSnapshotsOnce()
                        }
                    } else {
                        List {
                            if !spotlightHosts.isEmpty {
                                Section {
                                    ForEach(spotlightHosts) { host in
                                        AnomalySpotlightCard(
                                            host: host,
                                            metadata: model.hostMetadata(host),
                                            onOpenDetail: { model.dashboardPath.append(host.hostID) },
                                            onOpenTerminal: { openTerminalOrConfigure(host) }
                                        )
                                        .listRowBackground(Color.clear)
                                        .listRowSeparator(.hidden)
                                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                            leadingSwipeActions(for: host)
                                        }
                                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                            trailingSwipeActions(for: host)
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
                                                .font(.system(size: 11, weight: .semibold))
                                                .tracking(0.4)
                                                .foregroundStyle(MobilePalette.muted)
                                            Spacer()
                                            Text("CPU 波形  /  实时读数")
                                                .font(.system(size: 10, weight: .medium))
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
                                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                            leadingSwipeActions(for: host)
                                        }
                                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                            trailingSwipeActions(for: host)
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
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .refreshable {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            await model.refreshSnapshotsOnce()
                        }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { hostID in
                MobileHostDetailView(hostID: hostID)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingQuickAddServer) {
                ServerEditorSheet(existing: nil)
                    .environmentObject(model)
            }
            .sheet(isPresented: $showingJumpChannels) {
                JumpChannelsSheet()
                    .environmentObject(model)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditorSheet(existing: srv)
                    .environmentObject(model)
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
                "确认删除此主机配置？",
                isPresented: Binding(
                    get: { pendingDeleteServer != nil },
                    set: { if !$0 { pendingDeleteServer = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteServer
            ) { srv in
                Button("删除「\(srv.displayName)」及钥匙串凭据", role: .destructive) {
                    model.deleteServer(id: srv.id)
                    pendingDeleteServer = nil
                }
                Button("取消", role: .cancel) {
                    pendingDeleteServer = nil
                }
            } message: { _ in
                Text("删除后将移除本机保存的 SSH 连接配置与对应钥匙串密码/私钥。")
            }
        }
    }

    // MARK: - Header & Filter Controls

    private var topHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    MobileSlashMark(color: MobilePalette.pulse)
                        .frame(width: 16, height: 13)
                    Text("服务器")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                }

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
                }
                .font(.system(size: 12))
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSearchExpanded.toggle()
                        if !isSearchExpanded {
                            model.searchQuery = ""
                            searchFocused = false
                        } else {
                            searchFocused = true
                        }
                    }
                } label: {
                    Image(systemName: isSearchExpanded ? "xmark" : "magnifyingglass")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                        .frame(width: 36, height: 36)
                        .background(MobilePalette.surface, in: Circle())
                        .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                }
                .accessibilityLabel("搜索服务器")

                Button {
                    showingJumpChannels = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(MobilePalette.text)
                            .frame(width: 36, height: 36)
                            .background(MobilePalette.surface, in: Circle())
                            .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                        if !model.jumpChannels.isEmpty {
                            Text("\(model.jumpChannels.count)")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundStyle(MobilePalette.ctaForeground)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 15, minHeight: 15)
                                .background(MobilePalette.pulse, in: Capsule())
                                .offset(x: 3, y: -3)
                        }
                    }
                }
                .accessibilityLabel("管理 SSH 跳板通道")

                Button {
                    showingQuickAddServer = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                        .frame(width: 36, height: 36)
                        .background(MobilePalette.surface, in: Circle())
                        .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                }
                .accessibilityLabel("添加服务器")
            }
        }
    }

    private var inlineSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MobilePalette.muted)
            TextField("搜索主机名、IP 或账号", text: $model.searchQuery)
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .foregroundStyle(MobilePalette.text)
            if !model.searchQuery.isEmpty {
                Button {
                    model.searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(MobilePalette.muted)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(MobilePalette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
    }

    private var frostedFilterBar: some View {
        HStack(spacing: 4) {
            ForEach(FleetFilterMode.allCases) { mode in
                let selected = model.filterMode == mode
                let count = model.filterCount(for: mode)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.filterMode = mode
                    }
                } label: {
                    HStack(spacing: 4) {
                        if mode == .attention && count > 0 {
                            Circle()
                                .fill(MobilePalette.amber)
                                .frame(width: 5.5, height: 5.5)
                        }
                        Text("\(mode.rawValue) \(count)")
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(selected ? MobilePalette.elevated : Color.clear, in: Capsule())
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
                Circle()
                    .fill(MobilePalette.cyan)
                    .frame(width: 6, height: 6)
                Text("当前展示演示监控舰队 · 登录账号或添加主机即可接入真实服务器")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(MobilePalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var emptyFleetState: some View {
        MobileGlassCard(cornerRadius: 20, padding: 24) {
            VStack(spacing: 12) {
                MobileSlashMark(color: MobilePalette.pulse)
                    .frame(width: 24, height: 18)
                Text(model.mergedHosts.isEmpty ? "尚未接入监控主机" : "无匹配筛选结果")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                Text(model.mergedHosts.isEmpty
                     ? "登录组网账号自动同步全部主机，或点击右上角 + 添加本地 SSH 服务器。"
                     : "可切换上方筛选条件或清空搜索关键词查看全部主机。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MobilePalette.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 10) {
                    if model.mergedHosts.isEmpty {
                        Button {
                            showingQuickAddServer = true
                        } label: {
                            Text("添加 SSH 主机")
                                .font(.system(size: 13, weight: .bold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(MobilePalette.ctaFill, in: Capsule())
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(.plain)

                        Button {
                            model.isDemoMode = true
                        } label: {
                            Text("预览演示舰队")
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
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
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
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
            Text("右滑直连终端 / 分享 · 左滑编辑 / 删除")
                .font(.system(size: 11))
                .foregroundStyle(MobilePalette.muted)
            Spacer()
            if let last = model.lastPollAt {
                Text("\(MobileFormat.shortTime(last)) 同步")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Actions, Swipe Gestures & Context Menu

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
    private func leadingSwipeActions(for host: HostSnapshot) -> some View {
        Button {
            openTerminalOrConfigure(host)
        } label: {
            Label("终端", systemImage: "terminal.fill")
        }
        .tint(MobilePalette.pulse)

        Button {
            shareHost(host)
        } label: {
            Label("分享", systemImage: "square.and.arrow.up")
        }
        .tint(MobilePalette.cyan)
    }

    @ViewBuilder
    private func trailingSwipeActions(for host: HostSnapshot) -> some View {
        if let existing = model.localServers.first(where: { $0.id == host.hostID }) {
            Button(role: .destructive) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                pendingDeleteServer = existing
            } label: {
                Label("删除", systemImage: "trash")
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                editingServer = existing
            } label: {
                Label("编辑", systemImage: "slider.horizontal.3")
            }
            .tint(.indigo)
        } else {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                prefillConfigHost = host
            } label: {
                Label("绑定 SSH", systemImage: "key.fill")
            }
            .tint(.indigo)
        }
    }

    @ViewBuilder
    private func hostContextMenu(for host: HostSnapshot) -> some View {
        Button {
            openTerminalOrConfigure(host)
        } label: {
            Label("打开排障终端", systemImage: "terminal")
        }

        Button {
            model.dashboardPath.append(host.hostID)
        } label: {
            Label("查看监控仪表", systemImage: "gauge.with.dots.needle.33percent")
        }

        Button {
            shareHost(host)
        } label: {
            Label("分享连接信息", systemImage: "square.and.arrow.up")
        }

        if let existing = model.localServers.first(where: { $0.id == host.hostID }) {
            Button {
                editingServer = existing
            } label: {
                Label("编辑连接配置", systemImage: "slider.horizontal.3")
            }

            Divider()

            Button(role: .destructive) {
                pendingDeleteServer = existing
            } label: {
                Label("删除此主机…", systemImage: "trash")
            }
        } else {
            Button {
                prefillConfigHost = host
            } label: {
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

// MARK: - Tier 1: Anomaly Spotlight Card (Amber Focus Card)

private struct AnomalySpotlightCard: View {
    let host: HostSnapshot
    let metadata: (endpoint: String, tag: String?)
    let onOpenDetail: () -> Void
    let onOpenTerminal: () -> Void

    private var primaryAnomalyLabel: (badge: String, value: Double?) {
        let cpu = host.cpuPercent ?? 0
        let mem = host.memoryPercent ?? 0
        let disk = host.diskPercent ?? 0
        if cpu >= mem && cpu >= disk {
            return ("CPU 持续偏高", host.cpuPercent)
        } else if mem >= disk {
            return ("内存高水位", host.memoryPercent)
        } else {
            return ("磁盘高水位", host.diskPercent)
        }
    }

    var body: some View {
        MobileGlassCard(cornerRadius: 19, tintGlow: MobilePalette.amber, padding: 13) {
            VStack(spacing: 10) {
                Button(action: onOpenDetail) {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(MobilePalette.amber)
                                Text(host.name)
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                    .lineLimit(1)
                                Text(primaryAnomalyLabel.badge)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(MobilePalette.amber.opacity(0.18), in: Capsule())
                                    .foregroundStyle(MobilePalette.amber)
                                    .fixedSize()
                            }
                            Text("\(metadata.endpoint) · 内存 \(MobileFormat.percent(host.memoryPercent)) · 盘 \(MobileFormat.percent(host.diskPercent))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Text(MobileFormat.percent(primaryAnomalyLabel.value))
                            .font(.system(size: 27, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.amber)
                            .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 12) {
                    Button(action: onOpenDetail) {
                        MobileStocksWaveform(
                            points: host.cpuHistory.isEmpty ? host.memoryHistory : host.cpuHistory,
                            color: MobilePalette.amber
                        )
                        .frame(height: 28)
                    }
                    .buttonStyle(.plain)

                    Button(action: onOpenTerminal) {
                        HStack(spacing: 4) {
                            Image(systemName: "terminal.fill")
                                .font(.system(size: 10))
                            Text("一键排障")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6.5)
                        .background(MobilePalette.warningFill, in: Capsule())
                        .foregroundStyle(MobilePalette.warningForeground)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Tier 2: Apple Stocks-Style 3-Zone Live Telemetry Card

private struct StocksFleetHostCard: View {
    let host: HostSnapshot
    let metadata: (endpoint: String, tag: String?)
    let isOffline: Bool

    var body: some View {
        MobileGlassCard(cornerRadius: 17, tintGlow: isOffline ? MobilePalette.coral : nil, padding: 12) {
            HStack(spacing: 8) {
                // Zone 1: Host Identity & Monospaced Endpoint
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 5.5) {
                        Circle()
                            .fill(isOffline ? MobilePalette.coral : MobilePalette.mint)
                            .frame(width: 6.5, height: 6.5)
                        Text(host.name)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(MobilePalette.text)
                            .lineLimit(1)
                        if isOffline {
                            Text("离线")
                                .font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(MobilePalette.coral.opacity(0.14), in: Capsule())
                                .foregroundStyle(MobilePalette.coral)
                                .fixedSize()
                        }
                    }

                    let lineTwo = (!isOffline && metadata.tag != nil) ? "\(metadata.tag!) · \(metadata.endpoint)" : metadata.endpoint
                    Text(lineTwo)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(isOffline ? MobilePalette.coral.opacity(0.88) : MobilePalette.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Zone 2: Auto-Scaled Smooth Area Waveform
                if !isOffline {
                    MobileStocksWaveform(
                        points: host.cpuHistory,
                        color: MobilePalette.mint
                    )
                    .frame(width: 58, height: 26)
                }

                // Zone 3: Rounded Hero CPU + Secondary M/D Readout
                VStack(alignment: .trailing, spacing: 3) {
                    Text(isOffline ? "—" : MobileFormat.percent(host.cpuPercent))
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isOffline ? MobilePalette.muted : MobilePalette.text)

                    if isOffline {
                        Text("查看诊断 ›")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MobilePalette.secondary)
                    } else {
                        HStack(spacing: 5) {
                            Text("M \(MobileFormat.percent(host.memoryPercent))")
                            Text("D \(MobileFormat.percent(host.diskPercent))")
                        }
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MobilePalette.secondary)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

// MARK: - Single-Host Precision Bento Detail View (Screen 2)

struct MobileHostDetailView: View {
    private enum TrendWindow: String, CaseIterable, Identifiable {
        case live60s = "60s"
        case hour1 = "1h"
        case hour24 = "24h"
        var id: String { rawValue }
    }

    private enum WorkloadTab: String, CaseIterable, Identifiable {
        case containers = "容器"
        case processes = "进程"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID

    @State private var trendWindow: TrendWindow = .live60s
    @State private var historySamples: [BasicHistorySample] = []
    @State private var workloadTab: WorkloadTab = .containers

    @State private var isLiveStreaming = false
    @State private var liveStreamStatus = "按需建立加密实时流查看容器与进程"
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var livePrompt: MobilePromptEvent?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false
    @State private var showingDeleteConfirm = false

    private var host: HostSnapshot {
        model.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "目标服务器", status: .disconnected, sampledAt: nil)
    }

    private var localServer: ServerDefinition? {
        model.localServers.first(where: { $0.id == hostID })
    }

    private var connectionTarget: (
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig,
        peerNodeID: String?
    )? {
        model.resolveConnectionTarget(for: hostID)
    }

    private var isStaleOrOffline: Bool {
        model.isHostOffline(host)
    }

    private var isHighLoad: Bool {
        model.isHostHighLoad(host)
    }

    var body: some View {
        ZStack {
            MobileAmbientCanvas(ambientTint: isHighLoad ? MobilePalette.amber : (isStaleOrOffline ? MobilePalette.coral : MobilePalette.pulse))

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                        deepLinkAlertBanner(banner)
                    }

                    identityHeader
                    heroTrendCard
                    bentoMetricsGrid
                    workloadsBentoCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 8) {
                    Button {
                        if !model.openTerminalForHost(hostID) {
                            showingConfigureSSH = true
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "terminal.fill")
                                .font(.system(size: 10.5))
                            Text("排障终端")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(MobilePalette.ctaFill, in: Capsule())
                        .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button {
                            showingConfigureSSH = true
                        } label: {
                            Label(localServer == nil ? "绑定本机 SSH 凭据" : "编辑连接配置", systemImage: "slider.horizontal.3")
                        }

                        if connectionTarget != nil {
                            Button {
                                isLiveStreaming ? stopLiveStream() : startLiveStream()
                            } label: {
                                Label(isLiveStreaming ? "停止深度采集流" : "开启深度采集流",
                                      systemImage: isLiveStreaming ? "stop.circle" : "waveform.path.ecg")
                            }
                        }

                        Button {
                            Task { await reloadHistory() }
                        } label: {
                            Label("刷新历史采样", systemImage: "arrow.clockwise")
                        }

                        if localServer != nil {
                            Divider()
                            Button(role: .destructive) {
                                showingDeleteConfirm = true
                            } label: {
                                Label("删除此主机…", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(MobilePalette.text)
                            .frame(width: 30, height: 30)
                            .background(MobilePalette.surface, in: Circle())
                            .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                    }
                }
            }
        }
        .task(id: trendWindow) {
            if trendWindow != .live60s {
                await reloadHistory()
            }
        }
        .onAppear {
            if model.isDemoMode && liveMetrics == nil && connectionTarget == nil {
                loadDemoDeepSnapshot()
            }
        }
        .onDisappear {
            stopLiveStream()
        }
        .sheet(item: $livePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
                livePrompt = nil
            }
        }
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: localServer, prefillID: hostID, prefillName: host.name)
                .environmentObject(model)
        }
        .confirmationDialog("确认删除此主机？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("删除主机与凭据", role: .destructive) {
                model.deleteServer(id: hostID)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func reloadHistory() async {
        let hours: Double = trendWindow == .hour24 ? 24.0 : 1.0
        historySamples = await model.queryHistory(hostID: hostID, hours: hours)
    }

    // MARK: - Floating Atmospheric Identity Header

    private var identityHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    MobileSlashMark(color: isHighLoad ? MobilePalette.amber : MobilePalette.pulse)
                        .frame(width: 14, height: 11)
                    Text(host.name)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                }

                Text(identitySubtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                Circle()
                    .fill(MobilePalette.statusColor(host))
                    .frame(width: 6, height: 6)
                Text(liveStatusBadgeText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MobilePalette.statusColor(host))
            }
            .fixedSize()
        }
        .padding(.horizontal, 2)
    }

    private var identitySubtitle: String {
        if let info = liveMetrics?.host {
            var parts: [String] = []
            if !info.operatingSystem.isEmpty { parts.append(info.operatingSystem) }
            if info.coreCount > 0 { parts.append("\(info.coreCount) vCPU") }
            if let up = liveMetrics?.serverUptime { parts.append(MobileFormat.uptime(up)) }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        let meta = model.hostMetadata(host)
        return "\(meta.endpoint) · 采样 \(MobileFormat.relativeAge(host.sampledAt))"
    }

    private var liveStatusBadgeText: String {
        if isLiveStreaming { return "实时流" }
        if isStaleOrOffline { return host.status == .disconnected ? "已离线" : "快照陈旧" }
        if isHighLoad { return "高负载" }
        return "3s 实时"
    }

    // MARK: - Module 1: Unified Hero Dual-Spline Chart Card (60s | 1h | 24h)

    private var heroTrendCard: some View {
        let cpuSeries: [SnapshotPoint] = trendWindow == .live60s
            ? host.cpuHistory
            : historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.cpuPercent) }
        let memSeries: [SnapshotPoint] = trendWindow == .live60s
            ? host.memoryHistory
            : historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.memoryPercent) }
        let windowSecs: TimeInterval = {
            switch trendWindow {
            case .live60s: return 60
            case .hour1: return 3600
            case .hour24: return 86_400
            }
        }()

        let cpuAccent = MobilePalette.metricColor(host.cpuPercent, primaryTint: MobilePalette.pulse, stale: isStaleOrOffline)
        let peakVal = cpuSeries.compactMap(\.value).max()

        return MobileGlassCard(cornerRadius: 20, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        MobileBentoHeader(icon: "cpu", title: "CPU & 内存趋势")

                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                                Text(MobileFormat.numberPart(host.cpuPercent, decimals: 1))
                                    .font(.system(size: 33, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                if host.cpuPercent != nil {
                                    Text("%")
                                        .font(.system(size: 17, weight: .bold, design: .rounded))
                                }
                            }
                            .foregroundStyle(cpuAccent)
                            .fixedSize()

                            if let load = liveMetrics?.cpu?.loadAverages.first {
                                Text(String(format: "Load %.2f", load))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .fixedSize()
                            } else if trendWindow != .live60s, !cpuSeries.isEmpty {
                                let vals = cpuSeries.compactMap(\.value)
                                if !vals.isEmpty {
                                    Text(String(format: "均值 %.1f%%", vals.reduce(0, +) / Double(vals.count)))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(MobilePalette.secondary)
                                        .fixedSize()
                                }
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 2) {
                        ForEach(TrendWindow.allCases) { item in
                            let on = trendWindow == item
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    trendWindow = item
                                }
                            } label: {
                                Text(item.rawValue)
                                    .font(.system(size: 10.5, weight: on ? .bold : .medium, design: .monospaced))
                                    .padding(.horizontal, 8.5)
                                    .padding(.vertical, 4)
                                    .background(on ? MobilePalette.elevated : Color.clear, in: Capsule())
                                    .foregroundStyle(on ? MobilePalette.text : MobilePalette.muted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2.5)
                    .background(MobilePalette.background.opacity(0.65), in: Capsule())
                }

                if cpuSeries.isEmpty && memSeries.isEmpty {
                    Text("正在积累采样点（每 3 秒自动归档）…")
                        .font(.system(size: 12))
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(maxWidth: .infinity, minHeight: 76, alignment: .center)
                } else {
                    HStack(spacing: 6) {
                        MobileDualSparkline(
                            cpuPoints: cpuSeries,
                            memoryPoints: memSeries,
                            windowSeconds: windowSecs,
                            stale: isStaleOrOffline,
                            cpuTint: cpuAccent
                        )
                        .frame(height: 76)

                        VStack {
                            Text("100%")
                            Spacer()
                            Text("50%")
                            Spacer()
                            Text("0%")
                        }
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(MobilePalette.muted)
                        .frame(height: 76)
                    }
                }

                HStack(spacing: 14) {
                    chartLegend(color: cpuAccent, dashed: false, label: "CPU \(MobileFormat.percent(host.cpuPercent, decimals: 1))")
                    chartLegend(color: MobilePalette.cyan, dashed: true, label: "内存 \(MobileFormat.percent(host.memoryPercent, decimals: 1))")
                    Spacer(minLength: 4)
                    if let peakVal {
                        Text(String(format: "峰值 %.1f%%", peakVal))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(MobilePalette.muted)
                    }
                }
            }
        }
    }

    private func chartLegend(color: Color, dashed: Bool, label: String) -> some View {
        HStack(spacing: 5) {
            if dashed {
                HStack(spacing: 1.5) {
                    Rectangle().fill(color).frame(width: 4, height: 2)
                    Rectangle().fill(color).frame(width: 4, height: 2)
                }
            } else {
                Capsule().fill(color).frame(width: 9, height: 2.5)
            }
            Text(label)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MobilePalette.secondary)
        }
    }

    // MARK: - Module 2: Apple Weather 2x2 Precision Bento Grid

    private var bentoMetricsGrid: some View {
        let memDetail: String = {
            if let mem = liveMetrics?.memory {
                return "\(MobileFormat.bytes(mem.usedBytes, compact: true))/\(MobileFormat.bytes(mem.totalBytes, compact: true))"
            }
            return "RAM"
        }()

        let diskDetail: String = {
            if let vol = liveMetrics?.volumes.first {
                return vol.mountPoint
            }
            return "根分区"
        }()

        let memTint = MobilePalette.metricColor(host.memoryPercent, primaryTint: MobilePalette.text, stale: isStaleOrOffline)
        let diskTint = MobilePalette.metricColor(host.diskPercent, primaryTint: MobilePalette.text, stale: isStaleOrOffline)

        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                // Tile 1: Memory
                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 7) {
                        MobileBentoHeader(icon: "memorychip", title: "内存占用")
                        HStack(alignment: .firstTextBaseline) {
                            Text(MobileFormat.percent(host.memoryPercent))
                                .font(.system(size: 25, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(memTint)
                            Spacer(minLength: 4)
                            Text(memDetail)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                        MobileGaugeRail(
                            value: host.memoryPercent,
                            tint: memTint,
                            showTicks: true,
                            showKnob: true
                        )
                        .frame(height: 13)
                    }
                }

                // Tile 2: Disk
                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 7) {
                        MobileBentoHeader(icon: "internaldrive", title: "磁盘容量")
                        HStack(alignment: .firstTextBaseline) {
                            Text(MobileFormat.percent(host.diskPercent))
                                .font(.system(size: 25, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(diskTint)
                            Spacer(minLength: 4)
                            Text(diskDetail)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                        MobileGaugeRail(
                            value: host.diskPercent,
                            tint: diskTint,
                            showTicks: true,
                            showKnob: true
                        )
                        .frame(height: 13)
                    }
                }
            }

            HStack(spacing: 10) {
                // Tile 3: Network Throughput
                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 6) {
                        MobileBentoHeader(icon: "arrow.up.arrow.down", title: "网络吞吐")
                        HStack(spacing: 4) {
                            Text("↓")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(MobilePalette.cyan)
                            Text(MobileFormat.rate(host.receiveBytesPerSecond))
                                .font(.system(size: 16, weight: .bold, design: .monospaced))
                                .foregroundStyle(MobilePalette.text)
                                .lineLimit(1)
                        }
                        HStack(spacing: 4) {
                            Text("↑")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MobilePalette.secondary)
                            Text(MobileFormat.rate(host.sendBytesPerSecond))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(MobilePalette.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Tile 4: Thermal & Link Channel
                MobileGlassCard(cornerRadius: 18, padding: 13) {
                    VStack(alignment: .leading, spacing: 6) {
                        MobileBentoHeader(icon: "thermometer.medium", title: "温度与链路")
                        HStack(alignment: .firstTextBaseline) {
                            Text(MobileFormat.temperature(host.temperatureCelsius))
                                .font(.system(size: 23, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle((host.temperatureCelsius ?? 0) >= 80 ? MobilePalette.amber : MobilePalette.text)
                            Spacer(minLength: 4)
                            if let temp = host.temperatureCelsius {
                                Text(temp >= 80 ? "偏高" : "正常")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(temp >= 80 ? MobilePalette.amber : MobilePalette.mint)
                            }
                        }
                        Text(connectionTarget?.transport.shortBadge ?? "云端快照同步")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    // MARK: - Module 3: Segmented Workloads Bento Card (Docker & Top Processes)

    private var workloadsBentoCard: some View {
        MobileGlassCard(cornerRadius: 18, padding: 14) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    // Segmented switcher: Containers | Processes
                    HStack(spacing: 2) {
                        ForEach(WorkloadTab.allCases) { tab in
                            let selected = workloadTab == tab
                            let countLabel: String = {
                                guard let snap = liveMetrics else { return tab.rawValue }
                                switch tab {
                                case .containers: return "容器 \(snap.containers.count)"
                                case .processes: return "进程 \(min(8, snap.processes.count))"
                                }
                            }()
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    workloadTab = tab
                                }
                            } label: {
                                Text(countLabel)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(selected ? MobilePalette.elevated : Color.clear, in: Capsule())
                                    .foregroundStyle(selected ? MobilePalette.text : MobilePalette.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2.5)
                    .background(MobilePalette.background.opacity(0.65), in: Capsule())

                    Spacer(minLength: 4)

                    workloadActionPill
                }

                if let snap = liveMetrics {
                    if workloadTab == .containers {
                        if snap.containers.isEmpty {
                            Text("当前无运行中容器或未启用 Docker")
                                .font(.system(size: 12))
                                .foregroundStyle(MobilePalette.muted)
                                .padding(.vertical, 6)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(snap.containers.prefix(8)) { c in
                                    workloadMetricRow(
                                        dotColor: c.state == "running" ? MobilePalette.mint : MobilePalette.amber,
                                        name: c.name,
                                        meta: c.status.isEmpty ? c.state : c.status,
                                        cpu: c.cpuPercent,
                                        memoryText: MobileFormat.bytes(c.memoryBytes, compact: true)
                                    )
                                }
                            }
                        }
                    } else {
                        if snap.processes.isEmpty {
                            Text("正在计算进程 CPU 时间片增量…")
                                .font(.system(size: 12))
                                .foregroundStyle(MobilePalette.muted)
                                .padding(.vertical, 6)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(snap.processes.prefix(8)) { p in
                                    workloadMetricRow(
                                        dotColor: MobilePalette.metricColor(p.cpuPercent, primaryTint: MobilePalette.mint),
                                        name: p.name,
                                        meta: "#\(p.pid)",
                                        cpu: p.cpuPercent,
                                        memoryText: MobileFormat.bytes(p.residentBytes, compact: true)
                                    )
                                }
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 13))
                            .foregroundStyle(MobilePalette.muted)
                        Text(liveStreamStatus)
                            .font(.system(size: 12))
                            .foregroundStyle(MobilePalette.secondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    @ViewBuilder
    private var workloadActionPill: some View {
        if isLiveStreaming {
            Button("停止采集") { stopLiveStream() }
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(MobilePalette.coral.opacity(0.15), in: Capsule())
                .foregroundStyle(MobilePalette.coral)
                .buttonStyle(.plain)
        } else if connectionTarget != nil {
            Button("实时采集") { startLiveStream() }
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(MobilePalette.pulse.opacity(0.16), in: Capsule())
                .foregroundStyle(MobilePalette.pulse)
                .buttonStyle(.plain)
        } else if model.isDemoMode {
            Button("演示视图") { loadDemoDeepSnapshot() }
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(MobilePalette.elevated, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(.plain)
        } else {
            Button("绑定凭据") { showingConfigureSSH = true }
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(MobilePalette.elevated, in: Capsule())
                .foregroundStyle(MobilePalette.text)
                .buttonStyle(.plain)
        }
    }

    private func workloadMetricRow(
        dotColor: Color,
        name: String,
        meta: String,
        cpu: Double?,
        memoryText: String
    ) -> some View {
        let barFrac = CGFloat(min(1.0, max(0.04, (cpu ?? 0) / 100.0)))
        let barColor = MobilePalette.metricColor(cpu, primaryTint: MobilePalette.pulse)
        return HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 5.5, height: 5.5)
            Text(name)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Text(meta)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(MobilePalette.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            Capsule()
                .fill(MobilePalette.line)
                .frame(width: 32, height: 4)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(barColor)
                        .frame(width: 32 * barFrac, height: 4)
                }
            Text(MobileFormat.percent(cpu, decimals: 1))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(MobilePalette.text)
                .frame(width: 44, alignment: .trailing)
            Text(memoryText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MobilePalette.secondary)
                .frame(width: 40, alignment: .trailing)
        }
    }

    private func deepLinkAlertBanner(_ banner: DeepLinkAlertPayload) -> some View {
        MobileGlassCard(cornerRadius: 16, tintGlow: MobilePalette.coral, padding: 12) {
            HStack(spacing: 10) {
                Image(systemName: "bell.and.waves.left.and.right.fill")
                    .foregroundStyle(MobilePalette.coral)
                VStack(alignment: .leading, spacing: 2) {
                    Text("推送告警直达 · \(banner.metric.uppercased())")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                    Text("点击右上角「排障终端」可立即介入处理")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MobilePalette.secondary)
                }
                Spacer()
                Button {
                    model.activeDeepLinkBanner = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(MobilePalette.muted)
                }
            }
        }
    }

    // MARK: - Live Collector Stream

    private func startLiveStream() {
        stopLiveStream()
        guard let target = connectionTarget else { return }
        isLiveStreaming = true
        liveStreamStatus = "正在建立 \(target.transport.shortBadge) 采集通道…"

        let hostName = host.name
        liveStreamTask = Task {
            let stream = MobileBridgeClient.shared.streamLiveMetrics(
                transport: target.transport,
                sshConfig: target.sshConfig,
                peerNodeID: target.peerNodeID,
                includeSlow: true
            )
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .connecting:
                    liveStreamStatus = "正在握手认证…"
                case .prompt(let p):
                    livePrompt = p
                    liveStreamStatus = "请确认服务器主机密钥指纹"
                case .snapshot(let snap):
                    liveMetrics = snap
                    liveStreamStatus = "实时采集中 · #\(snap.sequence)"
                    model.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: snap)
                case .error(let msg):
                    liveStreamStatus = "采集停止：\(msg)"
                    isLiveStreaming = false
                case .stopped:
                    liveStreamStatus = "实时采集已结束"
                    isLiveStreaming = false
                }
            }
            isLiveStreaming = false
        }
    }

    private func stopLiveStream() {
        liveStreamTask?.cancel()
        liveStreamTask = nil
        isLiveStreaming = false
    }

    private func loadDemoDeepSnapshot() {
        liveStreamStatus = "演示快照 · 容器与进程实时视图"
        liveMetrics = LinuxMetricsSnapshot(
            receivedAt: Date(),
            serverUptime: 3_680_400,
            sequence: 18,
            host: LinuxHostInfo(hostname: host.name, operatingSystem: "Ubuntu 24.04", kernel: "6.8.0-45-generic", coreCount: 8),
            cpu: LinuxCPUUsage(overallPercent: host.cpuPercent, perCore: [:], loadAverages: [1.42, 1.18, 0.96]),
            memory: LinuxMemoryUsage(
                totalBytes: 16 * 1_073_741_824,
                availableBytes: 6 * 1_073_741_824,
                usedBytes: 10 * 1_073_741_824,
                swapTotalBytes: 0,
                swapUsedBytes: 0,
                cachedBytes: 2 * 1_073_741_824
            ),
            networks: [],
            disks: [],
            volumes: [
                LinuxVolumeUsage(filesystem: "/dev/vda1", mountPoint: "/", totalBytes: 200 * 1_073_741_824, usedBytes: 96 * 1_073_741_824, availableBytes: 104 * 1_073_741_824, capacityPercent: host.diskPercent ?? 48)
            ],
            temperatures: [],
            processes: [
                LinuxProcessUsage(pid: 4120, startTimeTicks: 1, name: "nginx", cpuPercent: 18.4, residentBytes: 412_000_000, state: "R"),
                LinuxProcessUsage(pid: 1892, startTimeTicks: 2, name: "postgres", cpuPercent: 12.1, residentBytes: 2_480_000_000, state: "S"),
                LinuxProcessUsage(pid: 992, startTimeTicks: 3, name: "sshmon-netd", cpuPercent: 0.8, residentBytes: 28_000_000, state: "S"),
            ],
            containers: [
                LinuxContainerUsage(id: "c1", name: "api-gateway", state: "running", status: "Up 9d", cpuPercent: 14.2, memoryBytes: 680_000_000, memoryLimitBytes: 2_147_483_648, memoryPercent: 31.6),
                LinuxContainerUsage(id: "c2", name: "postgres-16", state: "running", status: "Up 21d", cpuPercent: 6.8, memoryBytes: 2_576_980_377, memoryLimitBytes: 8_589_934_592, memoryPercent: 30.0),
                LinuxContainerUsage(id: "c3", name: "redis-cache", state: "running", status: "Up 21d", cpuPercent: 1.1, memoryBytes: 201_326_592, memoryLimitBytes: 1_073_741_824, memoryPercent: 18.7),
            ],
            modules: ["containers": LinuxModuleStatus(.available), "processes": LinuxModuleStatus(.available)]
        )
    }
}
