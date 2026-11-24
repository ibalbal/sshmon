import SwiftUI
import UIKit

struct MobileTerminalWorkspaceView: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(TerminalStore.self) private var terminalStore
    @State private var showingNewConnectionSheet = false
    @State private var pendingPresentAfterSheet = false

    private struct RecentTarget: Identifiable {
        let id: UUID
        let name: String
        let subtitle: String
    }

    private var recentTargets: [RecentTarget] {
        var resolved: [RecentTarget] = []
        for id in terminalStore.recentHostIDs.prefix(5) {
            if let srv = fleetStore.localServers.first(where: { $0.id == id }) {
                let sub = srv.isPeerSelfHost ? "组网直连" : "\(srv.username)@\(srv.host):\(srv.port)"
                resolved.append(RecentTarget(id: id, name: srv.displayName, subtitle: sub))
            } else if let host = fleetStore.mergedHosts.first(where: { $0.hostID == id }) {
                resolved.append(RecentTarget(id: id, name: host.name, subtitle: "监控主机"))
            }
        }
        return resolved
    }

    private var ptyPeers: [MeshPeerRuntimeStatus] {
        authStore.daemonStatus.peers.filter { $0.node.online && $0.node.allowHostPTY }
    }

    var body: some View {
        NavigationStack {
            Group {
                if terminalStore.sessions.isEmpty && recentTargets.isEmpty && ptyPeers.isEmpty && fleetStore.localServers.isEmpty {
                    ContentUnavailableView {
                        Label("暂无终端会话", systemImage: "terminal")
                    } description: {
                        Text("点击右上角 + 输入 SSH 地址，或从服务器页打开任意主机终端。")
                    } actions: {
                        Button {
                            showingNewConnectionSheet = true
                        } label: {
                            Text("新建终端会话")
                                .font(MobileType.subheadlineStrong)
                                .padding(.horizontal, 20)
                                .frame(minHeight: MobileMetrics.minTapSize)
                                .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MobilePalette.groupedBackground.ignoresSafeArea())
                } else {
                    List {
                        if !terminalStore.sessions.isEmpty {
                            Section("活跃会话") {
                                ForEach(terminalStore.sessions) { sess in
                                    Button {
                                        terminalStore.selectedSessionID = sess.id
                                        model.isPresentingTerminal = true
                                    } label: {
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(phaseDotColor(sess.phase))
                                                .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(sess.dynamicTitle.isEmpty ? sess.title : sess.dynamicTitle)
                                                    .font(MobileType.bodyStrong)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                Text(phaseStatusText(sess.phase))
                                                    .font(MobileType.caption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 8)
                                            Text("\(sess.currentCols)×\(sess.currentRows)")
                                                .font(MobileType.footnote)
                                                .monospacedDigit()
                                                .foregroundStyle(MobilePalette.muted)
                                        }
                                        .frame(minHeight: MobileMetrics.minTapSize)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            terminalStore.closeSession(id: sess.id)
                                        } label: {
                                            Label("关闭", systemImage: "xmark.circle")
                                        }
                                    }
                                }
                            }
                        }

                        if !recentTargets.isEmpty {
                            Section("最近连接") {
                                ForEach(recentTargets) { target in
                                    Button {
                                        _ = model.openTerminalForHost(target.id)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "clock")
                                                .font(MobileType.footnoteStrong)
                                                .foregroundStyle(MobilePalette.secondary)
                                                .frame(width: 22)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(target.name)
                                                    .font(MobileType.bodyStrong)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                Text(target.subtitle)
                                                    .font(MobileType.caption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.muted)
                                        }
                                        .frame(minHeight: MobileMetrics.minTapSize)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !ptyPeers.isEmpty {
                            Section("组网节点") {
                                ForEach(ptyPeers, id: \.node.id) { peer in
                                    Button {
                                        let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                        _ = model.openTerminalForHost(uuid)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(MobilePalette.pulse)
                                                .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                                                    .font(MobileType.bodyStrong)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                let linkName = peer.linkType == .direct ? "P2P 直连" : "加密中转"
                                                Text("\(peer.node.osType) · \(linkName)")
                                                    .font(MobileType.caption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.muted)
                                        }
                                        .frame(minHeight: MobileMetrics.minTapSize)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if !fleetStore.localServers.isEmpty {
                            Section("本地 SSH 主机") {
                                ForEach(fleetStore.localServers) { srv in
                                    Button {
                                        _ = model.openTerminalForHost(srv.id)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "terminal")
                                                .font(MobileType.footnoteStrong)
                                                .foregroundStyle(MobilePalette.pulse)
                                                .frame(width: 22)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(srv.displayName)
                                                    .font(MobileType.bodyStrong)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                Text(srv.isPeerSelfHost ? "组网直连 · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                                    .font(MobileType.caption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.muted)
                                        }
                                        .frame(minHeight: MobileMetrics.minTapSize)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .background(MobilePalette.groupedBackground.ignoresSafeArea())
                }
            }
            .navigationTitle("终端")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(MobileType.headline)
                            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("新建会话")
                }
            }
            .sheet(isPresented: $showingNewConnectionSheet, onDismiss: {
                if pendingPresentAfterSheet {
                    pendingPresentAfterSheet = false
                    model.isPresentingTerminal = true
                }
            }) {
                NewTerminalSessionSheet(hostedInsideCover: false) {
                    pendingPresentAfterSheet = true
                }
            }
        }
    }

    private func phaseDotColor(_ phase: MobileTerminalSessionController.ConnectionPhase) -> Color {
        switch phase {
        case .connected: return MobilePalette.pulse
        case .connecting, .awaitingHostTrust: return MobilePalette.amber
        case .exited, .failed: return MobilePalette.coral
        }
    }

    private func phaseStatusText(_ phase: MobileTerminalSessionController.ConnectionPhase) -> String {
        switch phase {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .awaitingHostTrust: return "待确认主机指纹"
        case .exited(let code): return "已断开（退出码 \(code)）"
        case .failed: return "连接已断开"
        }
    }
}

#if DEBUG
@MainActor
enum TerminalRenderDiagnostics {
    static var fullScreenBodyEvaluations: Int = 0
}
#endif

/// Full-screen terminal view: depends strictly on `TerminalStore` ONLY (never reads `FleetStore` or `MobileAppModel`)
/// so 3s/15s fleet snapshot polls trigger 0 body re-evaluations here.
struct MobileFullScreenTerminalView: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewConnectionSheet = false
    var previewShowFontHUD: Bool = false

    private var activeSession: MobileTerminalSessionController? {
        if let id = terminalStore.selectedSessionID,
           let found = terminalStore.sessions.first(where: { $0.id == id }) {
            return found
        }
        return terminalStore.sessions.last
    }

    private var selectionBinding: Binding<UUID> {
        Binding(
            get: { activeSession?.id ?? UUID() },
            set: { newID in
                guard terminalStore.selectedSessionID != newID else { return }
                let hadKeyboard = activeSession?.terminalView.isFirstResponder == true
                terminalStore.selectedSessionID = newID
                if hadKeyboard, let next = terminalStore.sessions.first(where: { $0.id == newID }) {
                    DispatchQueue.main.async {
                        _ = next.terminalView.becomeFirstResponder()
                    }
                }
            }
        )
    }

    var body: some View {
        #if DEBUG
        let _ = {
            TerminalRenderDiagnostics.fullScreenBodyEvaluations += 1
            Self._printChanges()
        }()
        #endif
        Group {
            if let session = activeSession {
                VStack(spacing: 0) {
                    TerminalTopStrip(
                        sessions: terminalStore.sessions,
                        activeSession: session,
                        onDismissCover: {
                            session.terminalView.resignFirstResponder()
                            terminalStore.isPresentingWorkspace = false
                            dismiss()
                        },
                        onSelectSession: { selectionBinding.wrappedValue = $0 },
                        onNewSession: { showingNewConnectionSheet = true },
                        onCloseSession: { terminalStore.closeSession(id: $0) }
                    )

                    TabView(selection: selectionBinding) {
                        ForEach(terminalStore.sessions) { item in
                            TerminalSessionPage(
                                session: item,
                                isActive: item.id == session.id,
                                previewShowFontHUD: previewShowFontHUD && item.id == session.id
                            )
                            .tag(item.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))

                    if terminalStore.sessions.count > 1 {
                        sessionPageIndicators(activeID: session.id)
                    }
                }
                .background(MobilePalette.terminalBackground.ignoresSafeArea())
            } else {
                Color.clear.onAppear {
                    terminalStore.isPresentingWorkspace = false
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $showingNewConnectionSheet) {
            NewTerminalSessionSheet(hostedInsideCover: true, onConnected: nil)
        }
    }

    private func sessionPageIndicators(activeID: UUID) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                ForEach(terminalStore.sessions) { item in
                    let isCurrent = item.id == activeID
                    Capsule()
                        .fill(isCurrent ? MobilePalette.text : MobilePalette.line)
                        .frame(width: isCurrent ? 18 : 5, height: 5)
                        .motionAware(MobileMotion.select, value: isCurrent)
                }
            }
            Text("左右滑动切换会话 · 双指捏合调整字号")
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.muted)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(MobilePalette.terminalBackground)
    }
}

struct TerminalSessionPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var session: MobileTerminalSessionController
    let isActive: Bool
    var previewShowFontHUD: Bool = false

    @State private var showingFontSizeHUD = false
    @State private var fontHUDDismissTask: Task<Void, Never>?
    @State private var disconnectWarningTrigger = 0
    @State private var fontBoundaryTrigger = 0

    private var isDisconnected: Bool {
        switch session.phase {
        case .failed, .exited: return true
        default: return false
        }
    }

    private var activePrompt: Binding<MobilePromptEvent?> {
        Binding(
            get: {
                guard isActive, case .awaitingHostTrust(let p) = session.phase else { return nil }
                return p
            },
            set: { newVal in
                if newVal == nil, case .awaitingHostTrust = session.phase {
                    session.respondHostTrust(approved: false)
                }
            }
        )
    }

    private var multilineAlertPresented: Binding<Bool> {
        Binding(
            get: { isActive && session.pendingMultilinePaste != nil },
            set: { if !$0 { session.pendingMultilinePaste = nil } }
        )
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if session.isAutoReconnectingAfterBackground && !isDisconnected {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.8)
                            .tint(MobilePalette.amber)
                        Text("重新连接中…")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(MobilePalette.attentionFill)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MobilePalette.line).frame(height: 0.5)
                    }
                    .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
                } else if isDisconnected {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(MobilePalette.coral)
                            .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                        Text("连接已断开")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Button {
                            session.reconnect()
                        } label: {
                            Text("重新连接")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.pulse)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(MobilePalette.coral.opacity(0.14))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MobilePalette.coral.opacity(0.3)).frame(height: 0.5)
                    }
                    .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
                }

                ZStack(alignment: .bottomTrailing) {
                    MobileTerminalRepresentable(session: session, isFocusedSession: isActive)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if session.scrolledLinesFromBottom > 0 || session.isScrollLocked {
                        Button {
                            session.terminalView.scrollToBottom()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.to.line.compact")
                                Text(session.scrolledLinesFromBottom > 0 ? "回到底部 (-\(session.scrolledLinesFromBottom))" : "解除锁屏")
                            }
                            .font(MobileType.captionStrong)
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.surface.opacity(0.95), in: Capsule())
                            .foregroundStyle(MobilePalette.amber)
                            .overlay(Capsule().strokeBorder(MobilePalette.amber.opacity(0.45), lineWidth: 1))
                        }
                        .buttonStyle(PressableButtonStyle())
                        .padding(12)
                    }
                }
            }
            .motionAware(MobileMotion.content, value: isDisconnected)
            .motionAware(MobileMotion.content, value: session.isAutoReconnectingAfterBackground)

            if showingFontSizeHUD || previewShowFontHUD {
                Text("\(Int(session.fontSize.rounded())) pt")
                    .font(MobileType.tileMetric)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(MobilePalette.line, lineWidth: 0.5)
                    )
                    .motionAwareTransition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: session.phase) { oldPhase, newPhase in
            let wasDisconnected: Bool
            switch oldPhase {
            case .failed, .exited: wasDisconnected = true
            default: wasDisconnected = false
            }
            if !wasDisconnected && isDisconnected && isActive {
                disconnectWarningTrigger += 1
            }
        }
        .onChange(of: session.fontSize) { oldSize, newSize in
            guard abs(oldSize - newSize) >= 0.25 else { return }
            let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
            withAnimation(anim) { showingFontSizeHUD = true }
            if newSize <= session.terminalView.minFontSize || newSize >= session.terminalView.maxFontSize {
                fontBoundaryTrigger += 1
            }
            fontHUDDismissTask?.cancel()
            fontHUDDismissTask = Task {
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(MobileMotion.animation(for: .select, reduceMotion: reduceMotion)) {
                        showingFontSizeHUD = false
                    }
                }
            }
        }
        .sensoryFeedback(.warning, trigger: disconnectWarningTrigger)
        .sensoryFeedback(.impact(flexibility: .rigid), trigger: fontBoundaryTrigger)
        .sheet(item: activePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                session.respondHostTrust(approved: approved)
            }
        }
        .alert(
            "确认粘贴多行命令？",
            isPresented: multilineAlertPresented,
            presenting: session.pendingMultilinePaste
        ) { pending in
            Button("取消", role: .cancel) { session.pendingMultilinePaste = nil }
            Button("确认发送 (\(pending.lineCount) 行)", role: .destructive) {
                session.terminalView.confirmPaste(pending.text)
                session.pendingMultilinePaste = nil
            }
        } message: { pending in
            let preview = String(pending.text.prefix(180))
            Text("多行文本包含换行符，粘贴至 Shell 可能立即执行：\n\n\(preview)")
        }
    }
}

// MARK: - Previews (IOS-WATCH-EXECUTION.md §4: Terminal Launcher & Full-Screen States, Dark & Light)

#if DEBUG
private enum TerminalPreviewFixtures {
    static let sampleANSI =
        "\u{001B}[32mdeploy@prod-01\u{001B}[0m:\u{001B}[34m~\u{001B}[0m$ top -bn1 | head -12\r\n" +
        "top - 12:03:18 up 12 days,  load: 7.62 6.90 5.41\r\n" +
        "Tasks: 214 total,   3 running\r\n" +
        "%Cpu(s): \u{001B}[33m93.8 us\u{001B}[0m,  3.1 sy,  2.6 id\r\n" +
        "MiB Mem :  16012 total,   6744 used\r\n\r\n" +
        "  PID USER      %CPU %MEM COMMAND\r\n" +
        " 2817 app       \u{001B}[33m71.2\u{001B}[0m  18.4 java\r\n" +
        " 4410 app        9.8   3.1 node\r\n" +
        "  921 root       4.4   1.2 dockerd\r\n" +
        " 3302 postgres   2.1   6.7 postgres\r\n" +
        "\u{001B}[32mdeploy@prod-01\u{001B}[0m:\u{001B}[34m~\u{001B}[0m$ "

    @MainActor
    static func launcherModel(hasSessions: Bool, hasRecent: Bool) -> MobileAppModel {
        let m = MobileAppModel(autoBootstrap: false)
        m.fleetStore.configureForPreview(cloudHosts: FleetStore.demoFleetSnapshots(), isDemoMode: false)
        if hasRecent {
            let srv = ServerDefinition(
                id: FleetStore.demoIDs[0], name: "prod-01", host: "10.0.0.10", port: 22,
                username: "deploy", authentication: .password, privateKeyPath: "",
                usesSSHConfig: false, connectionTimeoutSeconds: 20
            )
            try? m.fleetStore.upsertServer(srv, secrets: .init(password: "", privateKeyPEM: "", passphrase: ""))
        }
        if hasSessions {
            let s1 = MobileTerminalSessionController.makePreviewSession(title: "prod-01", phase: .connected, cols: 120, rows: 40, sampleOutput: sampleANSI)
            let s2 = MobileTerminalSessionController.makePreviewSession(title: "mysql-01", phase: .connecting, cols: 80, rows: 24)
            m.terminalStore.sessions = [s1, s2]
            m.terminalStore.selectedSessionID = s1.id
        }
        return m
    }

    @MainActor
    static func fullScreenStore(
        phase: MobileTerminalSessionController.ConnectionPhase,
        sessionCount: Int = 3
    ) -> TerminalStore {
        let store = TerminalStore()
        let titles = ["prod-01", "mysql-01", "staging", "worker-01"]
        var list: [MobileTerminalSessionController] = []
        for idx in 0..<max(1, sessionCount) {
            let p: MobileTerminalSessionController.ConnectionPhase
            if idx == 0 {
                p = phase
            } else if idx == 1 {
                p = .connecting
            } else if idx == 2 {
                p = .failed("connection reset")
            } else {
                p = .connected
            }
            list.append(
                MobileTerminalSessionController.makePreviewSession(
                    title: titles[idx % titles.count],
                    phase: p,
                    sampleOutput: sampleANSI
                )
            )
        }
        store.sessions = list
        store.selectedSessionID = list.first?.id
        return store
    }
}

@MainActor
private struct TerminalLauncherPreviewHost: View {
    let model: MobileAppModel
    var body: some View {
        MobileTerminalWorkspaceView()
            .environment(model)
            .environment(model.authStore)
            .environment(model.fleetStore)
            .environment(model.terminalStore)
            .environment(model.alertStore)
            .environment(model.watchBridge)
    }
}

#Preview("终端启动页 · 无会话 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: true)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 无会话 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: true)).preferredColorScheme(.light) }
#Preview("终端启动页 · 有会话 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: true, hasRecent: true)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 有会话 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: true, hasRecent: true)).preferredColorScheme(.light) }
#Preview("终端启动页 · 无最近连接 深色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: false)).preferredColorScheme(.dark) }
#Preview("终端启动页 · 无最近连接 浅色") { TerminalLauncherPreviewHost(model: TerminalPreviewFixtures.launcherModel(hasSessions: false, hasRecent: false)).preferredColorScheme(.light) }

#Preview("全屏终端 · 连接中 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connecting)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 连接中 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connecting)).preferredColorScheme(.light) }
#Preview("全屏终端 · 已连接 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 已连接 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.light) }
#Preview("全屏终端 · 断开横幅 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .failed("timeout"))).preferredColorScheme(.dark) }
#Preview("全屏终端 · 断开横幅 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .failed("timeout"))).preferredColorScheme(.light) }
#Preview("全屏终端 · 多标签滚动 深色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected, sessionCount: 4)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 多标签滚动 浅色") { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected, sessionCount: 4)).preferredColorScheme(.light) }
#Preview("全屏终端 · 横屏 深色", traits: .landscapeLeft) { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 横屏 浅色", traits: .landscapeLeft) { MobileFullScreenTerminalView().environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.light) }
#Preview("全屏终端 · 字号浮层 深色") { MobileFullScreenTerminalView(previewShowFontHUD: true).environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.dark) }
#Preview("全屏终端 · 字号浮层 浅色") { MobileFullScreenTerminalView(previewShowFontHUD: true).environment(TerminalPreviewFixtures.fullScreenStore(phase: .connected)).preferredColorScheme(.light) }
#endif
