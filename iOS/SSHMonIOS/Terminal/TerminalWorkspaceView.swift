import SwiftUI
import UIKit

struct MobileTerminalWorkspaceView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingNewConnectionSheet = false
    @State private var pendingPresentAfterSheet = false

    private var ptyPeers: [MeshPeerRuntimeStatus] {
        model.daemonStatus.peers.filter { $0.node.online && $0.node.allowHostPTY }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                List {
                    if !model.terminalSessions.isEmpty {
                        Section {
                            ForEach(model.terminalSessions) { sess in
                                MobileGlassCard(cornerRadius: 16, padding: 0) {
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        model.selectedTerminalID = sess.id
                                        model.isPresentingTerminal = true
                                    } label: {
                                        HStack(spacing: 11) {
                                            Circle()
                                                .fill(phaseDotColor(sess.phase))
                                                .frame(width: 8, height: 8)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(sess.dynamicTitle.isEmpty ? sess.title : sess.dynamicTitle)
                                                    .font(MobileType.cardTitle)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                Text("\(sess.subtitle) · \(phaseStatusText(sess.phase))")
                                                    .font(MobileType.monoCaption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.pulse)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .frame(minHeight: 48)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        model.closeTerminal(id: sess.id)
                                    } label: {
                                        Label("关闭", systemImage: "xmark.circle")
                                    }
                                    Button {
                                        sess.reconnect()
                                        model.selectedTerminalID = sess.id
                                        model.isPresentingTerminal = true
                                    } label: {
                                        Label("重连", systemImage: "arrow.clockwise")
                                    }
                                    .tint(MobilePalette.cyan)
                                }
                            }
                        } header: {
                            sectionTitle("活跃终端会话")
                        }
                    }

                    if model.terminalSessions.isEmpty && model.localServers.isEmpty && ptyPeers.isEmpty {
                        Section {
                            MobileGlassCard(cornerRadius: 20, padding: 24) {
                                VStack(spacing: 12) {
                                    Image(systemName: "apple.terminal")
                                        .font(MobileType.tileMetric)
                                        .foregroundStyle(MobilePalette.pulse)
                                    Text("快速开启排障会话")
                                        .font(MobileType.headline)
                                        .foregroundStyle(MobilePalette.text)
                                    Text("点击右上角「新建」输入主机地址或选择组网节点，即可进入全屏交互式终端。")
                                        .font(MobileType.footnote)
                                        .foregroundStyle(MobilePalette.secondary)
                                        .multilineTextAlignment(.center)
                                    Button {
                                        showingNewConnectionSheet = true
                                    } label: {
                                        Text("立即新建终端会话")
                                            .font(MobileType.footnoteBold)
                                            .padding(.horizontal, 16)
                                            .frame(minHeight: 44)
                                            .background(MobilePalette.ctaFill, in: Capsule())
                                            .foregroundStyle(MobilePalette.ctaForeground)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.top, 2)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        }
                    }

                    if !model.localServers.isEmpty {
                        Section {
                            ForEach(model.localServers) { srv in
                                MobileGlassCard(cornerRadius: 16, padding: 0) {
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        _ = model.openTerminalForHost(srv.id)
                                    } label: {
                                        HStack(spacing: 11) {
                                            Image(systemName: "terminal")
                                                .font(MobileType.footnoteStrong)
                                                .foregroundStyle(MobilePalette.pulse)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(srv.displayName)
                                                    .font(MobileType.cardTitle)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                Text(srv.isPeerSelfHost ? "直连（免 SSHD）· \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                                    .font(MobileType.monoCaption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            Image(systemName: "arrow.up.right")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.muted)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .frame(minHeight: 48)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            }
                        } header: {
                            sectionTitle("已保存主机")
                        }
                    }

                    if !ptyPeers.isEmpty {
                        Section {
                            ForEach(ptyPeers, id: \.node.id) { peer in
                                MobileGlassCard(cornerRadius: 16, padding: 0) {
                                    Button {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                        _ = model.openTerminalForHost(uuid)
                                    } label: {
                                        HStack(spacing: 11) {
                                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                                .font(MobileType.footnoteStrong)
                                                .foregroundStyle(MobilePalette.cyan)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                                                    .font(MobileType.cardTitle)
                                                    .foregroundStyle(MobilePalette.text)
                                                    .lineLimit(1)
                                                let linkName = peer.linkType == .direct ? "点对点直连 (P2P)" : "云端中转 (Relay)"
                                                Text("\(peer.node.osType) · \(linkName)")
                                                    .font(MobileType.monoCaption)
                                                    .foregroundStyle(MobilePalette.secondary)
                                            }
                                            Spacer()
                                            Image(systemName: "bolt.fill")
                                                .font(MobileType.captionStrong)
                                                .foregroundStyle(MobilePalette.cyan)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .frame(minHeight: 48)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                            }
                        } header: {
                            sectionTitle("在线组网节点 · 加密直连（免 SSHD）")
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("终端")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        Label("新建", systemImage: "plus")
                            .font(MobileType.subheadlineStrong)
                    }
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
                .environmentObject(model)
            }
        }
    }

    private func phaseDotColor(_ phase: MobileTerminalSessionController.ConnectionPhase) -> SwiftUI.Color {
        switch phase {
        case .connected: return MobilePalette.mint
        case .connecting, .awaitingHostTrust: return MobilePalette.amber
        case .exited: return MobilePalette.muted
        case .failed: return MobilePalette.coral
        }
    }

    private func phaseStatusText(_ phase: MobileTerminalSessionController.ConnectionPhase) -> String {
        switch phase {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .awaitingHostTrust: return "待确认指纹"
        case .exited(let code): return "退出 (\(code))"
        case .failed: return "连接异常"
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(MobileType.captionStrong)
            .tracking(0.4)
            .foregroundStyle(MobilePalette.muted)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }
}

struct MobileFullScreenTerminalView: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewConnectionSheet = false

    private var activeSession: MobileTerminalSessionController? {
        if let id = model.selectedTerminalID,
           let found = model.terminalSessions.first(where: { $0.id == id }) {
            return found
        }
        return model.terminalSessions.last
    }

    private var selectionBinding: Binding<UUID> {
        Binding(
            get: { activeSession?.id ?? UUID() },
            set: { newID in
                guard model.selectedTerminalID != newID else { return }
                let hadKeyboard = activeSession?.terminalView.isFirstResponder == true
                model.selectedTerminalID = newID
                if hadKeyboard, let next = model.terminalSessions.first(where: { $0.id == newID }) {
                    DispatchQueue.main.async {
                        _ = next.terminalView.becomeFirstResponder()
                    }
                }
            }
        )
    }

    var body: some View {
        Group {
            if let session = activeSession {
                VStack(spacing: 0) {
                    TerminalTopStrip(
                        sessions: model.terminalSessions,
                        activeSession: session,
                        onDismissCover: {
                            session.terminalView.resignFirstResponder()
                            model.isPresentingTerminal = false
                            dismiss()
                        },
                        onSelectSession: { selectionBinding.wrappedValue = $0 },
                        onNewSession: { showingNewConnectionSheet = true },
                        onCloseSession: { model.closeTerminal(id: $0) }
                    )

                    TabView(selection: selectionBinding) {
                        ForEach(model.terminalSessions) { item in
                            TerminalSessionPage(session: item, isActive: item.id == session.id)
                                .tag(item.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
                .background(MobilePalette.background.ignoresSafeArea())
            } else {
                Color.clear.onAppear {
                    model.isPresentingTerminal = false
                    dismiss()
                }
            }
        }
        .sheet(isPresented: $showingNewConnectionSheet) {
            NewTerminalSessionSheet(hostedInsideCover: true, onConnected: nil)
                .environmentObject(model)
        }
    }
}

struct TerminalSessionPage: View {
    @ObservedObject var session: MobileTerminalSessionController
    let isActive: Bool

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
                    .frame(minHeight: 44)
                    .background(MobilePalette.surface.opacity(0.95), in: Capsule())
                    .foregroundStyle(MobilePalette.amber)
                    .overlay(Capsule().strokeBorder(MobilePalette.amber.opacity(0.45), lineWidth: 1))
                }
                .padding(12)
            }
        }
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
