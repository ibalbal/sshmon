import SSHMonCore
import SwiftUI
import UIKit
import SSHMonPersistence
import SSHMonShared

struct MobileHostDetailView: View {
    enum TimeRange: String, CaseIterable, Identifiable {
        case hour1 = "1h"
        case hour24 = "24h"
        var id: String { rawValue }
        var hours: Double { self == .hour1 ? 1.0 : 24.0 }
    }

    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss

    let hostID: UUID
    var previewForceNoHistory: Bool = false

    @State private var selectedRange: TimeRange = .hour1
    @State private var historySamples: [BasicHistorySample] = []
    @State private var scrubbedDate: Date?

    private enum LiveStreamPromptModal: Identifiable {
        case hostKey(MobilePromptEvent), interactive(MobileSSHPromptItem)
        var id: String {
            switch self {
            case .hostKey(let p): return "host:\(p.id)"
            case .interactive(let item): return "ssh:\(item.promptId)"
            }
        }
    }

    @State private var isLiveStreaming = false
    @State private var liveStreamStatus = "按需建立加密实时流查看容器与进程"
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var livePromptModal: LiveStreamPromptModal?
    @State private var lastLivePromptDismissedAt: Date?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false
    @State private var showingSFTPSheet = false
    @State private var showingPortForwardSheet = false
    @State private var showingDeleteConfirm = false
    @State private var sharingText: ShareTextItem?
    @State private var isManualRefreshing = false

    private var host: HostSnapshot {
        fleetStore.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "目标服务器", status: .disconnected, sampledAt: nil)
    }

    private var localServer: ServerDefinition? {
        fleetStore.localServers.first(where: { $0.id == hostID })
    }

    private var metricsTarget: (
        title: String, subtitle: String, transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig, peerNodeID: String?
    )? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus, purpose: .metrics)
    }

    private var terminalTarget: (
        title: String, subtitle: String, transport: MobileChannelTransport,
        sshConfig: MobileBridgeSSHConfig, peerNodeID: String?
    )? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus, purpose: .terminal)
    }

    private var health: HostHealth {
        fleetStore.hostHealth(host)
    }

    private var isOffline: Bool {
        health == .offline
    }

    private var endpointDisplay: String {
        if let srv = localServer, !srv.host.isEmpty, !srv.usesPeerHostSSH {
            let user = srv.username.isEmpty ? "" : "\(srv.username)@"
            return "\(user)\(srv.host):\(srv.port)"
        }
        return terminalTarget?.subtitle ?? metricsTarget?.subtitle ?? "云端监控节点"
    }

    private var cpuLinePoints: [SnapshotPoint] {
        guard !previewForceNoHistory else { return [] }
        if !historySamples.isEmpty {
            let pts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.cpuPercent) }
            return selectedRange == .hour24 ? Self.downsample(pts, maxPoints: 300) : pts
        }
        return selectedRange == .hour1 ? host.cpuHistory : []
    }

    private var memoryLinePoints: [SnapshotPoint] {
        guard !previewForceNoHistory else { return [] }
        if !historySamples.isEmpty {
            let pts = historySamples.map { SnapshotPoint(sampledAt: $0.sampledAt, value: $0.memoryPercent) }
            return selectedRange == .hour24 ? Self.downsample(pts, maxPoints: 300) : pts
        }
        return selectedRange == .hour1 ? host.memoryHistory : []
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if let banner = model.activeDeepLinkBanner, banner.hostID == hostID {
                    HostDetailDeepLinkBanner(banner: banner) {
                        model.activeDeepLinkBanner = nil
                    }
                }

                HostDetailEnvironmentStrip(host: host, health: health, liveMetrics: liveMetrics)
                    .staggeredAppear(index: 0)

                HostDetailTelemetryChartCard(
                    selectedRange: $selectedRange,
                    scrubbedDate: $scrubbedDate,
                    host: host,
                    isOffline: isOffline,
                    liveMetrics: liveMetrics,
                    cpuLinePoints: cpuLinePoints,
                    memoryLinePoints: memoryLinePoints
                )
                .staggeredAppear(index: 1)

                HostDetailHardwareSpecGrid(host: host, liveMetrics: liveMetrics, isOffline: isOffline)
                    .opacity(isOffline ? 0.55 : 1.0)
                    .staggeredAppear(index: 2)

                HostDetailOperationsCard(
                    liveMetrics: liveMetrics,
                    isLiveStreaming: isLiveStreaming,
                    liveStreamStatus: liveStreamStatus,
                    transport: terminalTarget?.transport ?? metricsTarget?.transport,
                    canStreamMetrics: metricsTarget != nil,
                    configurationError: fleetStore.connectionConfigurationError(for: hostID),
                    isDemoMode: fleetStore.isDemoMode,
                    onStartStream: startLiveStream,
                    onStopStream: stopLiveStream,
                    onLoadDemo: loadDemoDeepSnapshot,
                    onConfigureSSH: { showingConfigureSSH = true }
                )
                .staggeredAppear(index: 3)
            }
            .padding(.horizontal, MobileMetrics.horizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 22)
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .refreshable {
            await refreshHostNow()
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom) {
            HostDetailBottomOpsBar(
                canConnect: terminalTarget != nil,
                isManualRefreshing: isManualRefreshing,
                onOpenTerminal: { _ = model.openTerminalForHost(hostID) },
                onOpenSFTP: { showingSFTPSheet = true },
                onOpenPortForwards: { showingPortForwardSheet = true },
                onConfigureSSH: { showingConfigureSSH = true },
                onRefresh: { Task { await refreshHostNow() } }
            )
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(endpointDisplay)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(1)
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                moreActionsMenu
            }
        }
        .task(id: selectedRange) {
            scrubbedDate = nil
            await reloadHistory()
        }
        .onAppear {
            model.setHostDetailVisible(true)
            if fleetStore.isDemoMode && liveMetrics == nil && metricsTarget == nil && terminalTarget == nil {
                loadDemoDeepSnapshot()
            }
        }
        .onDisappear {
            model.setHostDetailVisible(false)
            stopLiveStream()
        }
        .sheet(item: $livePromptModal) { modal in
            switch modal {
            case .hostKey(let prompt):
                HostKeyVerificationModal(prompt: prompt) { approved in
                    MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
                    lastLivePromptDismissedAt = Date(); livePromptModal = nil
                }
            case .interactive(let item):
                TwoFactorPromptModal(
                    prompt: item,
                    onSubmit: { respondLiveSSHPrompt(item, accepted: true, secret: $0) },
                    onCancel: { respondLiveSSHPrompt(item, accepted: false, secret: "") }
                )
            }
        }
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: localServer, prefillID: hostID, prefillName: host.name)
        }
        .sheet(isPresented: $showingSFTPSheet) {
            if let target = terminalTarget {
                MobileSFTPBrowserSheet(
                    title: host.name,
                    transport: target.transport,
                    sshConfig: target.sshConfig,
                    peerNodeID: target.peerNodeID
                )
            }
        }
        .sheet(isPresented: $showingPortForwardSheet) {
            if let target = terminalTarget {
                MobilePortForwardSheet(
                    title: host.name,
                    transport: target.transport,
                    sshConfig: target.sshConfig,
                    peerNodeID: target.peerNodeID
                )
            }
        }
        .sheet(item: $sharingText) { item in
            ActivityShareSheet(items: [item.text]).presentationDetents([.medium, .large])
        }
        .confirmationDialog("确认删除此主机？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("删除主机与凭据", role: .destructive) {
                model.deleteServer(id: hostID)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Toolbar Menu

    private var moreActionsMenu: some View {
        Menu {
            if terminalTarget != nil {
                Button { showingSFTPSheet = true } label: {
                    Label("SFTP 文件浏览与传输", systemImage: "folder")
                }
                Button { showingPortForwardSheet = true } label: {
                    Label("端口转发与本地 Web 预览", systemImage: "globe")
                }
                Divider()
            }

            Button { showingConfigureSSH = true } label: {
                Label(localServer == nil ? "配置 SSH 凭据" : "编辑 SSH 配置", systemImage: "slider.horizontal.3")
            }

            Button { copyHostAddress() } label: {
                Label("复制地址", systemImage: "doc.on.doc")
            }

            Button { sharingText = ShareTextItem(text: fleetStore.shareSummary(for: host)) } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }

            if metricsTarget != nil {
                Button { isLiveStreaming ? stopLiveStream() : startLiveStream() } label: {
                    Label(
                        isLiveStreaming ? "停止实时采集" : "开启进程与容器采集",
                        systemImage: isLiveStreaming ? "stop.circle" : "waveform.path.ecg"
                    )
                }
            }

            if localServer != nil {
                Divider()
                Button(role: .destructive) { showingDeleteConfirm = true } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(MobileType.headline)
        }
        .accessibilityLabel("更多主机操作")
    }

    // MARK: - Helpers & Streaming

    private func refreshHostNow() async {
        guard !isManualRefreshing else { return }
        isManualRefreshing = true
        await model.refreshSnapshotsOnce()
        await reloadHistory()
        isManualRefreshing = false
    }

    private func reloadHistory() async {
        guard !previewForceNoHistory else {
            historySamples = []
            return
        }
        historySamples = await fleetStore.queryHistory(hostID: hostID, hours: selectedRange.hours)
    }

    private func copyHostAddress() {
        let text: String
        if let srv = localServer {
            text = (srv.host.isEmpty || srv.usesPeerHostSSH) ? host.name : "\(srv.username)@\(srv.host):\(srv.port)"
        } else {
            text = host.name
        }
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func startLiveStream() {
        stopLiveStream()
        guard let target = metricsTarget else { return }
        isLiveStreaming = true
        liveStreamStatus = "正在建立 \(target.transport.shortBadge) 采集通道…"
        let hostName = host.name
        liveStreamTask = Task {
            let stream = MobileBridgeClient.shared.streamLiveMetrics(
                transport: target.transport, sshConfig: target.sshConfig, peerNodeID: target.peerNodeID, includeSlow: true
            )
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .connecting: liveStreamStatus = "正在握手认证…"
                case .prompt(let p): livePromptModal = .hostKey(p); liveStreamStatus = "请确认服务器主机密钥指纹"
                case .sshPrompt(let item):
                    if let dismissed = lastLivePromptDismissedAt {
                        let elapsed = Date().timeIntervalSince(dismissed)
                        if elapsed < 0.4 {
                            try? await Task.sleep(for: .milliseconds(Int((0.4 - elapsed) * 1000)))
                        }
                    }
                    guard !Task.isCancelled else { break }
                    livePromptModal = .interactive(item)
                    liveStreamStatus = item.isOneTimeCode ? "请完成二次验证 (2FA / OTP)" : "请完成交互式身份认证"
                case .snapshot(let snap):
                    liveMetrics = snap
                    liveStreamStatus = "实时采集中 · #\(snap.sequence)"
                    fleetStore.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: snap)
                case .error(let msg): liveStreamStatus = "采集停止：\(msg)"; isLiveStreaming = false
                case .stopped: liveStreamStatus = "实时采集已结束"; isLiveStreaming = false
                }
            }
            isLiveStreaming = false
        }
    }

    private func respondLiveSSHPrompt(_ item: MobileSSHPromptItem, accepted: Bool, secret: String) {
        lastLivePromptDismissedAt = Date(); livePromptModal = nil
        Task { try? await MobileBridgeClient.shared.respondSSHPrompt(promptID: item.promptId, accepted: accepted, secret: secret) }
    }

    private func stopLiveStream() {
        liveStreamTask?.cancel(); liveStreamTask = nil; isLiveStreaming = false
    }

    private func loadDemoDeepSnapshot() {
        liveStreamStatus = "演示快照 · 容器与进程实时视图"
        liveMetrics = HostWorkloadsBentoCard.makeDemoSnapshot(host: host)
    }

    static func downsample(_ points: [SnapshotPoint], maxPoints: Int = 300) -> [SnapshotPoint] {
        guard points.count > maxPoints, maxPoints >= 2 else { return points }
        let strideSize = Double(points.count - 1) / Double(maxPoints - 1)
        var out: [SnapshotPoint] = []
        out.reserveCapacity(maxPoints)
        for i in 0..<maxPoints {
            let idx = min(points.count - 1, Int((Double(i) * strideSize).rounded()))
            out.append(points[idx])
        }
        return out
    }
}
