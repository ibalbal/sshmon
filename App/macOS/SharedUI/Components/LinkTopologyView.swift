import AppKit
import SwiftUI
import SSHMonCore

/// Real-time link topology component supporting compact inline route + probe diagnostics
/// (`ServerEditorSheet` & `SSHJumpChannelEditorSheet`) and jump-channel fan-out popovers.
struct LinkTopologyView: View {
    enum Mode {
        case inlineRoute(nodes: [TopologyHopNode], edges: [TopologyHopEdge], isTesting: Bool, liveRTTMillis: Int?,
                         report: SSHConnectionProbeReport?, errorMessage: String?, onRunProbe: (() -> Void)?,
                         onCancelProbe: (() -> Void)?, onEditMiddleHop: (() -> Void)?)
        case jumpFanOut(channel: SSHJumpChannel, identityName: String?, probeState: JumpChannelProbeState,
                        boundServers: [ServerDefinition], serverStatusProvider: (UUID) -> Bool,
                        onProbeChannel: (() -> Void)?, onSelectServer: ((ServerDefinition) -> Void)?)
    }

    let mode: Mode
    @State private var detailsExpanded = false
    @State private var copiedFingerprint = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch mode {
        case .inlineRoute(let nodes, let edges, let isTesting, let liveRTT, let report, let err, let onProbe, let onCancel, let onEdit):
            inlineRouteBody(nodes: nodes, edges: edges, isTesting: isTesting, liveRTTMillis: liveRTT,
                            report: report, errorMessage: err, onRunProbe: onProbe, onCancelProbe: onCancel, onEditMiddleHop: onEdit)
        case .jumpFanOut(let channel, let idName, let state, let servers, let statusFn, let onProbe, let onSelect):
            jumpFanOutBody(channel: channel, identityName: idName, probeState: state, boundServers: servers,
                           serverStatusProvider: statusFn, onProbeChannel: onProbe, onSelectServer: onSelect)
        }
    }

    private func inlineRouteBody(
        nodes: [TopologyHopNode], edges: [TopologyHopEdge], isTesting: Bool, liveRTTMillis: Int?,
        report: SSHConnectionProbeReport?, errorMessage: String?,
        onRunProbe: (() -> Void)?, onCancelProbe: (() -> Void)?, onEditMiddleHop: (() -> Void)?
    ) -> some View {
        let tint = headerStatusTint(isTesting: isTesting, report: report, errorMessage: errorMessage, liveRTTMillis: liveRTTMillis)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                    Text("实时链路拓扑").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                }
                if let badge = headerBadgeText(isTesting: isTesting, report: report, errorMessage: errorMessage, liveRTTMillis: liveRTTMillis) {
                    SettingsTagPill(text: badge, tint: tint)
                }
                Spacer(minLength: 4)
                if report != nil {
                    Button {
                        if reduceMotion { detailsExpanded.toggle() }
                        else { withAnimation(.easeOut(duration: 0.14)) { detailsExpanded.toggle() } }
                    } label: {
                        HStack(spacing: 3) {
                            Text(detailsExpanded ? "收起阶段" : "阶段详情").font(.system(size: 10.5, weight: .medium))
                            Image(systemName: detailsExpanded ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        }.foregroundStyle(MonitorColor.secondary)
                    }.buttonStyle(.plain).fixedSize()
                }
                if isTesting {
                    Button { onCancelProbe?() } label: {
                        HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("取消") }
                    }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize()
                } else if let onRunProbe {
                    Button(action: onRunProbe) {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.horizontal.fill").font(.system(size: 10, weight: .semibold))
                            Text(report == nil ? "测试连接" : "重新探测")
                        }
                    }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).fixedSize()
                }
            }

            HStack(spacing: 4) {
                ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                    hopNodePill(node, onEditMiddleHop: index == 1 ? onEditMiddleHop : nil)
                    if index < edges.count { hopEdgeConnector(edges[index]) }
                }
            }.frame(maxWidth: .infinity)

            if let fault = localizedFaultSummary(report: report, errorMessage: errorMessage) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(MonitorColor.coral)
                    Text(fault).font(.system(size: 11)).foregroundStyle(MonitorColor.coral).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(MonitorColor.coral.opacity(0.09), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
            } else if let report, (report.ok || report.authenticated), !detailsExpanded {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(MonitorColor.mint)
                    let sys = report.remoteSystemSummary.isEmpty ? report.serverVersion : report.remoteSystemSummary
                    Text("端到端耗时 \(max(1, report.totalMs)) ms\(sys.isEmpty ? "" : " · " + cleanLabel(sys))")
                        .font(.system(size: 11)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }

            if let report, (detailsExpanded || (!report.ok && !report.stages.isEmpty)) {
                Rectangle().fill(SettingsPalette.divider).frame(height: 1)
                stageBreakdownView(report)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(borderTint(isTesting: isTesting, report: report, errorMessage: errorMessage), lineWidth: 1) }
    }

    private func hopNodePill(_ node: TopologyHopNode, onEditMiddleHop: (() -> Void)?) -> some View {
        let tint = nodeTint(node.health)
        return VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4.5) {
                Image(systemName: nodeSymbol(for: node.role, health: node.health))
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tint)
                Text(LocalizedStringKey(cleanLabel(node.title)))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(node.health == .unreachable ? SettingsPalette.tertiaryText : MonitorColor.text)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let onEditMiddleHop {
                    Button(action: onEditMiddleHop) {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                    }.buttonStyle(.plain).help("编辑此通道配置")
                }
            }
            Text(LocalizedStringKey(cleanLabel(node.subtitle)))
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1).truncationMode(.middle)
            if let badge = node.badge, !badge.isEmpty {
                Text(LocalizedStringKey(cleanLabel(badge))).font(.system(size: 9.5, weight: .medium)).foregroundStyle(tint).lineLimit(1)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(nodeBorderTint(node.health), lineWidth: node.health == .failed ? 1.25 : 0.85) }
    }

    private func hopEdgeConnector(_ edge: TopologyHopEdge) -> some View {
        let tint = edgeTint(edge.health)
        return VStack(spacing: 2) {
            if let ms = edge.latencyMs {
                Text("\(max(0, ms)) ms")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(edge.health == .failed ? MonitorColor.coral : (ms < 60 ? MonitorColor.mint : (ms <= 160 ? MonitorColor.copper : MonitorColor.coral)))
            } else {
                Text(edge.protocolLabel).font(.system(size: 9, weight: .medium)).foregroundStyle(tint)
            }
            HStack(spacing: 1.5) {
                Rectangle().fill(tint.opacity(edge.health == .unreachable ? 0.35 : 0.75)).frame(width: 14, height: 1.5)
                Image(systemName: edge.health == .failed ? "xmark.circle.fill" : "arrowtriangle.right.fill")
                    .font(.system(size: edge.health == .failed ? 9.5 : 7.5)).foregroundStyle(edge.health == .failed ? MonitorColor.coral : tint)
            }
            if edge.latencyMs != nil {
                Text(edge.protocolLabel).font(.system(size: 8.5)).foregroundStyle(SettingsPalette.tertiaryText)
            }
        }.padding(.horizontal, 2).fixedSize(horizontal: true, vertical: false)
    }

    private func stageBreakdownView(_ report: SSHConnectionProbeReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(report.stages) { stage in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: stage.status == "ok" ? "checkmark.circle.fill" : (stage.status == "failed" ? "xmark.circle.fill" : "minus.circle"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(stage.status == "ok" ? MonitorColor.mint : (stage.status == "failed" ? MonitorColor.coral : SettingsPalette.tertiaryText))
                        .frame(width: 13)
                    Text(stageTitle(stage)).font(.system(size: 10.5, weight: .medium)).frame(width: 68, alignment: .leading).lineLimit(1)
                    Text(cleanLabel(stage.detail).isEmpty ? stage.status : cleanLabel(stage.detail))
                        .font(.system(size: 10.5)).foregroundStyle(stage.status == "failed" ? MonitorColor.coral : MonitorColor.secondary)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    if stage.status != "skipped" {
                        Text("\(max(0, stage.durationMs)) ms").font(.system(size: 10, design: .monospaced)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
                    }
                }
            }
            if !report.hostKeyFingerprint.isEmpty {
                HStack(spacing: 6) {
                    Text("指纹").font(.system(size: 10, weight: .medium)).foregroundStyle(SettingsPalette.tertiaryText).frame(width: 28, alignment: .leading)
                    Text("\(report.hostKeyAlgorithm) \(report.hostKeyFingerprint)")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(MonitorColor.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(report.hostKeyFingerprint, forType: .string)
                        copiedFingerprint = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copiedFingerprint = false }
                    } label: {
                        Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc").font(.system(size: 10)).foregroundStyle(copiedFingerprint ? MonitorColor.mint : MonitorColor.secondary)
                    }.buttonStyle(.plain)
                }.padding(.top, 2)
            }
        }
    }

    private func jumpFanOutBody(
        channel: SSHJumpChannel, identityName: String?, probeState: JumpChannelProbeState,
        boundServers: [ServerDefinition], serverStatusProvider: @escaping (UUID) -> Bool,
        onProbeChannel: (() -> Void)?, onSelectServer: ((ServerDefinition) -> Void)?
    ) -> some View {
        let jUser = channel.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = jUser.isEmpty ? "\(channel.host):\(channel.port)" : "\(jUser)@\(channel.host):\(channel.port)"
        let badge = identityName.map { "凭证 · \($0)" } ?? (channel.authentication == .password ? "账号密码" : (channel.authentication == .privateKey ? "SSH 私钥" : "SSH 代理"))
        let eHealth: TopologyHopEdge.Health = probeState.isProbing ? .probing : (probeState.rttMilliseconds != nil ? .healthy : ({ if case .failed = probeState { return .failed }; return .neutral }()))
        let nHealth: TopologyHopNode.Health = probeState.isProbing ? .active : (probeState.rttMilliseconds != nil ? .healthy : ({ if case .failed = probeState { return .failed }; return .neutral }()))

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 12, weight: .semibold)).foregroundStyle(MonitorColor.mint)
                Text("跳板扇出链路拓扑").font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 6)
                if let onProbeChannel {
                    Button(action: onProbeChannel) {
                        HStack(spacing: 4) {
                            if probeState.isProbing { ProgressView().controlSize(.mini); Text("探测中…") }
                            else { Image(systemName: "bolt.horizontal.fill").font(.system(size: 10, weight: .semibold)); Text("探测跳板") }
                        }
                    }.buttonStyle(SettingsNeutralButtonStyle(compact: true)).disabled(probeState.isProbing)
                }
            }
            HStack(spacing: 6) {
                hopNodePill(TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: "SSH 发起端", health: .active), onEditMiddleHop: nil)
                hopEdgeConnector(TopologyHopEdge(id: "hop-1", protocolLabel: "SSH", latencyMs: probeState.rttMilliseconds, health: eHealth))
                hopNodePill(TopologyHopNode(id: "jump", role: .jumpBastion, title: channel.displayName, subtitle: endpoint, badge: badge, health: nHealth), onEditMiddleHop: nil)
            }
            Rectangle().fill(SettingsPalette.divider).frame(height: 1)
            Text(boundServers.isEmpty ? "当前暂无内网服务器绑定此跳板通道" : "经此跳板转发的内网服务器（\(boundServers.count) 台）")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
            ForEach(boundServers) { server in
                Button { onSelectServer?(server) } label: {
                    HStack(spacing: 8) {
                        Circle().fill(serverStatusProvider(server.id) ? MonitorColor.mint : SettingsPalette.tertiaryText.opacity(0.55)).frame(width: 6.5, height: 6.5)
                        Text(cleanLabel(server.displayName)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 6)
                        Text("\(server.username.isEmpty ? "ssh" : server.username)@\(server.host):\(server.port)")
                            .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1)
                    }.padding(.horizontal, 9).padding(.vertical, 6).background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }.buttonStyle(.plain)
            }
        }.padding(14).frame(width: 390).background(SettingsPalette.card)
    }

    private func nodeSymbol(for role: TopologyHopNode.Role, health: TopologyHopNode.Health) -> String {
        if health == .failed { return "exclamationmark.octagon.fill" }
        switch role {
        case .localMac: return "laptopcomputer"
        case .jumpBastion: return "shield.lefthalf.filled"
        case .meshGateway: return "network"
        case .targetServer: return "server.rack"
        case .boundTargetsSummary: return "square.stack.3d.up"
        }
    }

    private func nodeTint(_ h: TopologyHopNode.Health) -> Color {
        switch h { case .healthy: MonitorColor.mint; case .active: MonitorColor.blue; case .warning: MonitorColor.copper; case .failed: MonitorColor.coral; case .unreachable: SettingsPalette.tertiaryText; case .neutral: MonitorColor.secondary }
    }
    private func nodeBorderTint(_ h: TopologyHopNode.Health) -> Color {
        switch h { case .healthy: MonitorColor.mint.opacity(0.35); case .active: MonitorColor.blue.opacity(0.28); case .warning: MonitorColor.copper.opacity(0.42); case .failed: MonitorColor.coral.opacity(0.65); default: SettingsPalette.cardBorder }
    }
    private func edgeTint(_ h: TopologyHopEdge.Health) -> Color {
        switch h { case .healthy: MonitorColor.mint; case .probing: MonitorColor.blue; case .warning: MonitorColor.copper; case .failed: MonitorColor.coral; case .unreachable: SettingsPalette.tertiaryText; case .neutral: MonitorColor.secondary }
    }
    private func headerStatusTint(isTesting: Bool, report: SSHConnectionProbeReport?, errorMessage: String?, liveRTTMillis: Int?) -> Color {
        if isTesting { return MonitorColor.blue }
        if errorMessage != nil { return MonitorColor.coral }
        if let report { return (report.ok || report.authenticated) ? MonitorColor.mint : MonitorColor.coral }
        return liveRTTMillis != nil ? MonitorColor.mint : MonitorColor.secondary
    }
    private func headerBadgeText(isTesting: Bool, report: SSHConnectionProbeReport?, errorMessage: String?, liveRTTMillis: Int?) -> String? {
        let lang = AppLanguageStore.shared
        if isTesting { return lang.tr("正在探测…") }
        if errorMessage != nil { return lang.tr("探测未通过") }
        if let report { return (report.ok || report.authenticated) ? lang.trFormat("连通 · %lld ms", max(1, report.totalMs)) : lang.trFormat("阻断 · %@", stageShortLabel(report.failedStageKind)) }
        return liveRTTMillis.flatMap { $0 > 0 ? lang.trFormat("实时 · %lld ms", $0) : nil }
    }
    private func borderTint(isTesting: Bool, report: SSHConnectionProbeReport?, errorMessage: String?) -> Color {
        if isTesting { return MonitorColor.blue.opacity(0.35) }
        if errorMessage != nil { return MonitorColor.coral.opacity(0.38) }
        if let report { return (report.ok || report.authenticated) ? MonitorColor.mint.opacity(0.30) : MonitorColor.coral.opacity(0.38) }
        return SettingsPalette.cardBorder
    }
    private func stageShortLabel(_ kind: SSHProbeStageKind?) -> String {
        let lang = AppLanguageStore.shared
        switch kind { case .tcp: return lang.tr("外层 TCP"); case .jumpAuth: return lang.tr("跳板认证"); case .jumpForward: return lang.tr("内网转发"); case .jump: return lang.tr("跳板链路"); case .handshake: return lang.tr("SSH 握手"); case .hostKey: return lang.tr("指纹校验"); case .auth: return lang.tr("目标认证"); case .probe: return lang.tr("远端环境"); default: return lang.tr("连接异常") }
    }
    private func stageTitle(_ stage: SSHConnectionProbeStage) -> String {
        stage.kind == .unknown ? (stage.label.isEmpty ? stage.name : cleanLabel(stage.label)) : stageShortLabel(stage.kind)
    }
    private func localizedFaultSummary(report: SSHConnectionProbeReport?, errorMessage: String?) -> String? {
        if let errorMessage, !errorMessage.isEmpty { return cleanLabel(errorMessage) }
        guard let report, !report.ok else { return nil }
        let lang = AppLanguageStore.shared
        let err = cleanLabel(report.error)
        switch report.failedStageKind {
        case .tcp: return lang.trFormat("第 1 跳网络不通：%@", err.isEmpty ? lang.tr("无法建立外层 TCP 连接。") : err)
        case .jumpAuth: return lang.trFormat("跳板机认证未通过：%@", err.isEmpty ? lang.tr("跳板机拒绝了凭据或主机指纹。") : err)
        case .jumpForward: return lang.trFormat("第 2 跳内网转发受阻：%@", err.isEmpty ? lang.tr("跳板机已登录，但无法连通内网目标。") : err)
        case .hostKey: return lang.trFormat("主机密钥指纹拦截：%@", err.isEmpty ? lang.tr("目标服务器指纹未获信任或已变更。") : err)
        case .auth: return lang.trFormat("目标服务器认证失败：%@", err.isEmpty ? lang.tr("目标服务器拒绝了当前登录凭据。") : err)
        default: return err.isEmpty ? lang.tr("链路探测未通过。") : err
        }
    }
}

/// Ready-to-mount stateful topology + probe card for `ServerEditorSheet` in Wave 2 integration.
struct ServerLinkTopologySection: View {
    var model: AppModel
    let draft: ServerDefinition
    var password: String = ""
    var onEditMiddleHop: (() -> Void)? = nil

    @State private var isTesting = false
    @State private var report: SSHConnectionProbeReport?
    @State private var errorMessage: String?
    @State private var probeTask: Task<Void, Never>?

    var body: some View {
        let liveRTT = model.states[draft.id]?.liveRTTMillis
        let graph = model.buildServerTopology(draft: draft, report: report, isTesting: isTesting, liveRTTMillis: liveRTT)
        return LinkTopologyView(mode: .inlineRoute(
            nodes: graph.nodes, edges: graph.edges, isTesting: isTesting, liveRTTMillis: liveRTT,
            report: report, errorMessage: errorMessage, onRunProbe: runProbe, onCancelProbe: cancelProbe,
            onEditMiddleHop: (draft.jumpChannelID != nil || draft.peerNodeID != nil) ? onEditMiddleHop : nil
        ))
        .onChange(of: draft.id) { _, _ in cancelProbe(); report = nil; errorMessage = nil }
        .onChange(of: draft.host) { _, _ in if !isTesting { report = nil; errorMessage = nil } }
        .onChange(of: draft.jumpChannelID) { _, _ in if !isTesting { report = nil; errorMessage = nil } }
        .onDisappear { cancelProbe() }
    }

    private func runProbe() {
        probeTask?.cancel(); isTesting = true; errorMessage = nil
        let targetDraft = draft; let pw = password.isEmpty ? nil : password
        probeTask = Task {
            do {
                let res = try await model.testServerConnection(draft: targetDraft, password: pw)
                if !Task.isCancelled { report = res; isTesting = false }
            } catch {
                if !Task.isCancelled { errorMessage = SSHOutputSanitizer.clean(error.localizedDescription); isTesting = false }
            }
        }
    }

    private func cancelProbe() {
        probeTask?.cancel(); probeTask = nil
        model.presenter.cancel(hostID: draft.id); isTesting = false
    }
}
