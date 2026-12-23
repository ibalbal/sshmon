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

    @State private var isLiveStreaming = false
    @State private var liveStreamStatus = "按需建立加密实时流查看容器与进程"
    @State private var liveStreamError: String?
    @State private var liveStreamDenial: AirTTYConnError?
    @State private var liveMetrics: LinuxMetricsSnapshot?
    @State private var liveStreamTask: Task<Void, Never>?
    @State private var showingConfigureSSH = false
    private struct SheetAction: Identifiable {
        let id = UUID()
        let target: FleetStore.ConnectionTarget
    }
    @State private var sftpAction: SheetAction?
    @State private var forwardAction: SheetAction?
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

    private var metricsTarget: FleetConfigurationStore.Endpoint? {
        fleetStore.configuration.endpoint(for: hostID, daemonStatus: authStore.daemonStatus, purpose: .metrics)
    }

    private var terminalTarget: FleetConfigurationStore.Endpoint? {
        fleetStore.configuration.endpoint(for: hostID, daemonStatus: authStore.daemonStatus, purpose: .terminal)
    }

    private func terminalAction() -> SheetAction? {
        fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus).map { SheetAction(target: $0) }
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

                RouteBadgeView(source: model.routeSource(for: hostID), destination: host.name)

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

                AirTTYWaitingForAuthentication(owner: hostID)
                if let liveStreamDenial {
                    AirTTYConnectionStatusView(
                        state: .streamDenied(liveStreamDenial.reason ?? .notPermitted, .fleet),
                        host: host.name, denialDetail: liveStreamDenial.detail
                    )
                } else if let liveStreamError {
                    Label(liveStreamError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .serverCard()
                }

                HostDetailOperationsCard(
                    liveMetrics: liveMetrics,
                    isLiveStreaming: isLiveStreaming,
                    liveStreamStatus: liveStreamStatus,
                    hasConnectionTarget: terminalTarget != nil || metricsTarget != nil,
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
                onOpenSFTP: { sftpAction = terminalAction() },
                onOpenPortForwards: { forwardAction = terminalAction() },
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
        .sheet(isPresented: $showingConfigureSSH) {
            ServerEditorSheet(existing: localServer, prefillID: hostID, prefillName: host.name)
        }
        .sheet(item: $sftpAction) { action in
            MobileSFTPBrowserSheet(
                title: action.target.title,
                target: action.target.connectionTarget,
                credentialSource: action.target.credentialSource
            )
        }
        .sheet(item: $forwardAction) { action in
            MobilePortForwardSheet(
                defaults: model.dataRoot.defaults,
                title: action.target.title,
                target: action.target.connectionTarget,
                credentialSource: action.target.credentialSource
            )
        }
        .sheet(item: $sharingText) { item in
            ActivityShareSheet(items: [item.text]).presentationDetents([.medium, .large])
        }
        .confirmationDialog("确认删除此主机？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
            Button("删除主机、凭据和本机历史", role: .destructive) {
                Task {
                    do {
                        try await model.deleteServer(id: hostID)
                        dismiss()
                    } catch {
                        fleetStore.setPollError(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Toolbar Menu

    private var moreActionsMenu: some View {
        Menu {
            if terminalTarget != nil {
                Button { sftpAction = terminalAction() } label: {
                    Label("SFTP 文件浏览与传输", systemImage: "folder")
                }
                Button { forwardAction = terminalAction() } label: {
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
        guard liveStreamTask == nil else { return }
        guard let target = fleetStore.resolveConnectionTarget(for: hostID, daemonStatus: authStore.daemonStatus, purpose: .metrics) else { return }
        isLiveStreaming = true
        liveStreamError = nil
        liveStreamDenial = nil
        liveStreamStatus = String(localized: "正在启动实时采集…")
        let hostName = host.name
        let monitorID = UUID()
        liveStreamTask = Task {
            let lifecycle = MobileLifecycleCoordinator.shared
            let demand = target.connectionTarget.peerNodeID == nil ? nil : lifecycle.acquireMeshDemand()
            defer {
                fleetStore.activeStreams.removeValue(forKey: monitorID)
                if let demand { lifecycle.releaseMeshDemand(demand) }
                if !Task.isCancelled {
                    isLiveStreaming = false
                    liveStreamTask = nil
                }
            }
            do {
                let runner = AirTTYMonitorStreamRunner(
                    service: try MobileBridgeClient.connectionClient(), detailInitiallyActive: true, defaults: model.dataRoot.defaults
                )
                let context = AirTTYConnectionRequestContext(source: .foreground, owner: hostID)
                try await runner.run(
                    target: target.connectionTarget,
                    interactive: true,
                    credentialSource: target.credentialSource,
                    requestContext: context,
                    onOpen: {
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            fleetStore.activeStreams[monitorID] = .init(
                                hostID: hostID, peerID: target.connectionTarget.destinationPeerID
                            )
                            liveStreamStatus = "已连接，正在等待采样…"
                        }
                    },
                    onSessionState: { _ in },
                    onSessionSnapshot: { session in
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            fleetStore.activeStreams[monitorID]?.snapshot = session
                        }
                    },
                    onSnapshot: { sample in
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            liveMetrics = sample
                            liveStreamStatus = "实时采集中"
                            fleetStore.recordLocalLiveMetrics(hostID: hostID, name: hostName, metrics: sample)
                        }
                    }
                )
                if !Task.isCancelled { liveStreamStatus = "实时采集已结束" }
            } catch {
                guard !Task.isCancelled else { return }
                liveStreamStatus = "实时采集已停止"
                if let ended = error as? AirTTYMonitorStreamRunner.AccessEnded {
                    liveStreamDenial = ended.denial
                } else {
                    if let failure = error as? AirTTYConnError {
                        AirTTYConnectionPresentation.shared.reportOpenFailure(
                            failure, host: hostName, username: target.connectionTarget.username, owner: hostID
                        )
                    }
                    liveStreamError = error.localizedDescription
                }
            }
        }
    }

    private func stopLiveStream() {
        liveStreamTask?.cancel()
        liveStreamTask = nil
        isLiveStreaming = false
        liveStreamStatus = "实时采集已停止"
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
