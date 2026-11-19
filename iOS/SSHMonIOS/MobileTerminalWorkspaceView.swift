import SwiftUI
import SwiftTerm
import UIKit

struct MobileTerminalWorkspaceView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingNewConnectionSheet = false
    @State private var showingJumpChannels = false
    @State private var editingServer: ServerDefinition?
    @State private var pendingDeleteServer: ServerDefinition?
    @State private var sharingText: ShareTextItem?

    private var activeSession: MobileTerminalSessionController? {
        if let id = model.selectedTerminalID,
           let found = model.terminalSessions.first(where: { $0.id == id }) {
            return found
        }
        return model.terminalSessions.last
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if let session = activeSession {
                    ActiveTerminalWorkspace(
                        sessions: model.terminalSessions,
                        activeSession: session,
                        onBackToFleet: { model.selectedTab = .dashboard },
                        onSelectSession: { model.selectedTerminalID = $0 },
                        onNewSession: { showingNewConnectionSheet = true },
                        onCloseSession: { model.closeTerminal(id: $0) }
                    )
                    .toolbar(.hidden, for: .navigationBar)
                    .toolbar(.hidden, for: .tabBar)
                } else {
                    emptyTerminalLauncher
                        .toolbar(.hidden, for: .navigationBar)
                }
            }
            .sheet(isPresented: $showingNewConnectionSheet) {
                NewTerminalSessionSheet()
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
            }
        }
    }

    // MARK: - Calm Launcher (When No Active Session)

    private var emptyTerminalLauncher: some View {
        let ptyPeers = model.daemonStatus.peers.filter { $0.node.online && $0.node.allowHostPTY }
        return ZStack {
            MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            MobileSlashMark(color: MobilePalette.pulse)
                                .frame(width: 16, height: 13)
                            Text("终端")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(MobilePalette.text)
                        }
                        Text("SSH 直连 · 跳板机 · 加密直连（免 SSHD）")
                            .font(.system(size: 12))
                            .foregroundStyle(MobilePalette.secondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        showingJumpChannels = true
                    } label: {
                        Image(systemName: "point.topleft.down.curvedto.point.bottomright.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MobilePalette.text)
                            .frame(width: 34, height: 34)
                            .background(MobilePalette.surface, in: Circle())
                            .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("管理 SSH 跳板通道")

                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 11.5, weight: .bold))
                            Text("新建")
                                .font(.system(size: 12.5, weight: .bold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(MobilePalette.ctaFill, in: Capsule())
                        .foregroundStyle(MobilePalette.ctaForeground)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)

                if model.localServers.isEmpty && ptyPeers.isEmpty {
                    ScrollView(showsIndicators: false) {
                        MobileGlassCard(cornerRadius: 20, padding: 24) {
                            VStack(spacing: 12) {
                                Image(systemName: "apple.terminal")
                                    .font(.system(size: 30, weight: .semibold))
                                    .foregroundStyle(MobilePalette.pulse)
                                Text("快速开启排障会话")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                Text("点击右上角「新建」输入主机地址或选择组网节点，即可进入全屏交互式终端。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .multilineTextAlignment(.center)
                                Button {
                                    showingNewConnectionSheet = true
                                } label: {
                                    Text("立即新建终端会话")
                                        .font(.system(size: 13.5, weight: .bold))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                        .background(MobilePalette.ctaFill, in: Capsule())
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 2)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }
                } else {
                    List {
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
                                                    .font(.system(size: 13, weight: .semibold))
                                                    .foregroundStyle(MobilePalette.pulse)
                                                    .frame(width: 24)
                                                VStack(alignment: .leading, spacing: 2.5) {
                                                    Text(srv.displayName)
                                                        .font(.system(size: 14.5, weight: .semibold))
                                                        .foregroundStyle(MobilePalette.text)
                                                        .lineLimit(1)
                                                    Text(srv.isPeerSelfHost ? "直连（免 SSHD）· \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                                        .font(.system(size: 11, design: .monospaced))
                                                        .foregroundStyle(MobilePalette.secondary)
                                                        .lineLimit(1)
                                                }
                                                Spacer()
                                                Image(systemName: "arrow.up.right")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(MobilePalette.muted)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 12)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            _ = model.openTerminalForHost(srv.id)
                                        } label: {
                                            Label("连接", systemImage: "terminal.fill")
                                        }
                                        .tint(MobilePalette.pulse)

                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            let cmd = srv.isPeerSelfHost
                                                ? "SSH Mon · \(srv.displayName)（加密直连，免 SSHD）"
                                                : "ssh \(srv.username.isEmpty ? "" : "\(srv.username)@")\(srv.host)\(srv.port == 22 ? "" : " -p \(srv.port)")"
                                            sharingText = ShareTextItem(text: cmd)
                                        } label: {
                                            Label("分享", systemImage: "square.and.arrow.up")
                                        }
                                        .tint(MobilePalette.cyan)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button(role: .destructive) {
                                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                            pendingDeleteServer = srv
                                        } label: {
                                            Label("删除", systemImage: "trash")
                                        }

                                        Button {
                                            editingServer = srv
                                        } label: {
                                            Label("编辑", systemImage: "pencil")
                                        }
                                        .tint(.indigo)
                                    }
                                }
                            } header: {
                                sectionTitle("已保存主机 · 左滑编辑/删除 · 右滑直连/分享")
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
                                                    .font(.system(size: 13, weight: .semibold))
                                                    .foregroundStyle(MobilePalette.cyan)
                                                    .frame(width: 24)
                                                VStack(alignment: .leading, spacing: 2.5) {
                                                    Text(peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                                                        .font(.system(size: 14.5, weight: .semibold))
                                                        .foregroundStyle(MobilePalette.text)
                                                        .lineLimit(1)
                                                    let linkName = peer.linkType == .direct ? "点对点直连 (P2P)" : "云端中转 (Relay)"
                                                    Text("\(peer.node.osType) · \(linkName)")
                                                        .font(.system(size: 11, design: .monospaced))
                                                        .foregroundStyle(MobilePalette.secondary)
                                                }
                                                Spacer()
                                                Image(systemName: "bolt.fill")
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(MobilePalette.cyan)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 12)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                            _ = model.openTerminalForHost(uuid)
                                        } label: {
                                            Label("直连", systemImage: "bolt.fill")
                                        }
                                        .tint(MobilePalette.cyan)
                                    }
                                }
                            } header: {
                                sectionTitle("在线组网节点 · 加密直连（免 SSHD）")
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(MobilePalette.muted)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }
}

// MARK: - Full-Viewport Multi-Session Terminal Workspace

private struct ActiveTerminalWorkspace: View {
    let sessions: [MobileTerminalSessionController]
    @ObservedObject var activeSession: MobileTerminalSessionController
    let onBackToFleet: () -> Void
    let onSelectSession: (UUID) -> Void
    let onNewSession: () -> Void
    let onCloseSession: (UUID) -> Void

    @State private var showingMultilinePasteAlert = false

    private var activePrompt: Binding<MobilePromptEvent?> {
        Binding(
            get: {
                if case .awaitingHostTrust(let p) = activeSession.phase { return p }
                return nil
            },
            set: { newVal in
                if newVal == nil, case .awaitingHostTrust = activeSession.phase {
                    activeSession.respondHostTrust(approved: false)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            compactSessionTabStrip

            ZStack(alignment: .bottomTrailing) {
                MobileTerminalRepresentable(session: activeSession) { text, count in
                    activeSession.pendingMultilinePaste = (text, count)
                    showingMultilinePasteAlert = true
                }
                .id(activeSession.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if activeSession.scrolledLinesFromBottom > 0 || activeSession.isScrollLocked {
                    Button {
                        activeSession.attachedTerminalView?.scrollToBottom()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.to.line.compact")
                            Text(activeSession.scrolledLinesFromBottom > 0 ? "回到底部 (-\(activeSession.scrolledLinesFromBottom))" : "解除锁屏")
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.surface.opacity(0.95), in: Capsule())
                        .foregroundStyle(MobilePalette.amber)
                        .overlay(Capsule().strokeBorder(MobilePalette.amber.opacity(0.45), lineWidth: 1))
                    }
                    .padding(12)
                }
            }
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .sheet(item: activePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                activeSession.respondHostTrust(approved: approved)
            }
        }
        .alert(
            "确认粘贴多行命令？",
            isPresented: $showingMultilinePasteAlert,
            presenting: activeSession.pendingMultilinePaste
        ) { pending in
            Button("取消", role: .cancel) {
                activeSession.pendingMultilinePaste = nil
            }
            Button("确认发送 (\(pending.lineCount) 行)", role: .destructive) {
                activeSession.attachedTerminalView?.confirmPaste(pending.text)
                activeSession.pendingMultilinePaste = nil
            }
        } message: { pending in
            let preview = String(pending.text.prefix(180))
            Text("多行文本包含换行符，粘贴至 Shell 可能立即执行：\n\n\(preview)")
        }
    }

    private var compactSessionTabStrip: some View {
        HStack(spacing: 7) {
            Button(action: onBackToFleet) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 28, height: 28)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
            }
            .accessibilityLabel("返回服务器列表")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(sessions) { sess in
                        SessionPillTab(
                            session: sess,
                            isSelected: sess.id == activeSession.id,
                            onSelect: { onSelectSession(sess.id) },
                            onClose: { onCloseSession(sess.id) }
                        )
                    }
                }
            }

            Button {
                if let tv = activeSession.attachedTerminalView {
                    if tv.isFirstResponder { tv.resignFirstResponder() } else { _ = tv.becomeFirstResponder() }
                }
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 28, height: 28)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
            }
            .accessibilityLabel("显示或收起软键盘")

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 28, height: 28)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
            }
            .accessibilityLabel("新建终端会话")

            Menu {
                Section("\(activeSession.subtitle) · \(activeSession.currentCols)×\(activeSession.currentRows)") {
                    Button {
                        activeSession.attachedTerminalView?.stepFontSize(delta: 1.5)
                    } label: {
                        Label("放大字号", systemImage: "textformat.size.larger")
                    }
                    Button {
                        activeSession.attachedTerminalView?.stepFontSize(delta: -1.5)
                    } label: {
                        Label("缩小字号", systemImage: "textformat.size.smaller")
                    }
                    Button {
                        activeSession.attachedTerminalView?.isScrollbackLocked.toggle()
                    } label: {
                        Label(activeSession.isScrollLocked ? "解除滚屏锁定" : "锁定历史滚屏",
                              systemImage: activeSession.isScrollLocked ? "lock.open" : "lock")
                    }
                }

                Section {
                    Button {
                        if let tv = activeSession.attachedTerminalView {
                            if tv.isFirstResponder { tv.resignFirstResponder() } else { _ = tv.becomeFirstResponder() }
                        }
                    } label: {
                        Label("显示 / 收起软键盘", systemImage: "keyboard")
                    }
                    Button {
                        _ = activeSession.attachedTerminalView?.copySelectionOrScreen()
                    } label: {
                        Label("复制选区或当前屏显", systemImage: "doc.on.doc")
                    }
                    Button {
                        activeSession.attachedTerminalView?.requestPasteFromClipboard()
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                }

                Section {
                    Button {
                        activeSession.reconnect()
                    } label: {
                        Label("重新连接当前会话", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        onCloseSession(activeSession.id)
                    } label: {
                        Label("断开并关闭标签", systemImage: "xmark.circle")
                    }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 28, height: 28)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
            }
            .accessibilityLabel("终端会话选项")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(MobilePalette.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }
}

private struct SessionPillTab: View {
    @ObservedObject var session: MobileTerminalSessionController
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    private var dotColor: SwiftUI.Color {
        switch session.phase {
        case .connected: return MobilePalette.mint
        case .connecting, .awaitingHostTrust: return MobilePalette.amber
        case .exited: return MobilePalette.muted
        case .failed: return MobilePalette.coral
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onSelect) {
                HStack(spacing: 5.5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text(session.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? MobilePalette.text : MobilePalette.secondary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            if isSelected {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(MobilePalette.muted)
                        .padding(3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, isSelected ? 7 : 10)
        .padding(.vertical, 5.5)
        .background(isSelected ? MobilePalette.elevated : MobilePalette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(isSelected ? MobilePalette.strongLine : MobilePalette.line, lineWidth: 1))
    }
}

struct MobileTerminalRepresentable: UIViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var session: MobileTerminalSessionController
    let onMultilinePaste: @MainActor (String, Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, onMultilinePaste: onMultilinePaste)
    }

    func makeUIView(context: Context) -> MobileTerminalView {
        let view = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.applyAppearance(isDark: colorScheme == .dark)
        view.mobileDelegate = context.coordinator
        session.bindView(view)
        DispatchQueue.main.async {
            _ = view.becomeFirstResponder()
        }
        return view
    }

    func updateUIView(_ uiView: MobileTerminalView, context: Context) {
        context.coordinator.session = session
        context.coordinator.onMultilinePaste = onMultilinePaste
        uiView.applyAppearance(isDark: colorScheme == .dark)
        if session.attachedTerminalView !== uiView {
            session.bindView(uiView)
        }
    }

    final class Coordinator: NSObject, MobileTerminalViewDelegate, @unchecked Sendable {
        var session: MobileTerminalSessionController
        var onMultilinePaste: @MainActor (String, Int) -> Void

        init(session: MobileTerminalSessionController, onMultilinePaste: @escaping @MainActor (String, Int) -> Void) {
            self.session = session
            self.onMultilinePaste = onMultilinePaste
        }

        func mobileTerminalSend(source: MobileTerminalView, data: Data) {
            Task { @MainActor in
                session.sendData(data)
            }
        }

        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {
            Task { @MainActor in
                session.resize(cols: cols, rows: rows)
            }
        }

        func mobileTerminalSetTitle(source: MobileTerminalView, title: String) {
            Task { @MainActor in
                session.dynamicTitle = title
            }
        }

        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
            Task { @MainActor in
                onMultilinePaste(text, lineCount)
            }
        }

        func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int) {
            Task { @MainActor in
                session.isScrollLocked = isScrollLocked
                session.scrolledLinesFromBottom = scrolledLinesFromBottom
            }
        }

        func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool) {
            Task { @MainActor in
                session.isCtrlActive = isActive
            }
        }
    }
}

// MARK: - Host Key Fingerprint Verification Modal

struct HostKeyVerificationModal: View {
    let prompt: MobilePromptEvent
    let onDecision: (Bool) -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: prompt.check.changed ? MobilePalette.coral : MobilePalette.amber)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            Image(systemName: prompt.check.changed ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(prompt.check.changed ? MobilePalette.coral : MobilePalette.amber)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(prompt.check.changed ? "主机密钥已变更" : "确认首次主机密钥指纹")
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                Text(prompt.check.isJumpHost ? "跳板机 · \(prompt.check.target)" : "目标主机 · \(prompt.check.target)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }

                        if prompt.check.changed {
                            Text("远端返回的公钥指纹与历史信任记录不一致。若服务器未重装或更换密钥，可能存在中间人拦截风险。")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MobilePalette.coral)
                                .padding(12)
                                .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        MobileGlassCard(cornerRadius: 14, padding: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("公钥算法 · \(prompt.check.keyType)")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(MobilePalette.secondary)
                                Text(prompt.check.fingerprint)
                                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(MobilePalette.pulse)
                                    .textSelection(.enabled)

                                if let prev = prompt.check.previousFingerprint, !prev.isEmpty {
                                    Divider().overlay(MobilePalette.line).padding(.vertical, 4)
                                    Text("历史记录指纹")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(MobilePalette.secondary)
                                    Text(prev)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(MobilePalette.amber)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        HStack(spacing: 12) {
                            Button(role: .cancel) {
                                onDecision(false)
                            } label: {
                                Text("拒绝断开")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.text)
                            }
                            .buttonStyle(.plain)

                            Button {
                                onDecision(true)
                            } label: {
                                Text(prompt.check.changed ? "更新信任并继续" : "信任并连接")
                                    .font(.system(size: 14, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(
                                        prompt.check.changed ? MobilePalette.coral : MobilePalette.ctaFill,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .foregroundStyle(prompt.check.changed ? SwiftUI.Color.white : MobilePalette.ctaForeground)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("SSH 身份核验")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - New 4-Channel Terminal Session Sheet

private struct NewTerminalSessionSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var transport: MobileChannelTransport = .direct
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var authKind: String = "password"
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var selectedJumpID: UUID?
    @State private var selectedPeerID: String = ""
    @State private var saveToServers: Bool = true
    @State private var aliasName: String = ""
    @State private var validationError: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("连接通道") {
                    Picker("路径", selection: $transport) {
                        ForEach(MobileChannelTransport.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }

                if transport == .meshPeer || transport == .meshSubnet {
                    Section("组网节点") {
                        if model.daemonStatus.peers.isEmpty {
                            Text("暂无在线组网节点，请先在「设置」登录组网账号。")
                                .font(.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("选择节点", selection: $selectedPeerID) {
                                Text("请选择…").tag("")
                                ForEach(model.daemonStatus.peers, id: \.node.id) { p in
                                    let title = p.node.name.isEmpty ? p.node.hostname : p.node.name
                                    Text("\(title) (\(p.node.online ? "在线" : "离线"))").tag(p.node.id)
                                }
                            }
                        }
                        TextField("或输入节点 ID", text: $selectedPeerID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if transport == .jump {
                    Section("SSH 跳板通道") {
                        if model.jumpChannels.isEmpty {
                            Text("请先在「设置 → SSH 跳板通道」中添加跳板机。")
                                .font(.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("跳板机", selection: $selectedJumpID) {
                                Text("请选择…").tag(UUID?.none)
                                ForEach(model.jumpChannels) { j in
                                    Text("\(j.displayName) (\(j.username)@\(j.host))").tag(UUID?.some(j.id))
                                }
                            }
                        }
                    }
                }

                if transport != .meshPeer {
                    Section("目标主机") {
                        TextField("显示名称（选填）", text: $aliasName)
                        TextField("IP 或域名", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("端口", text: $port)
                            .keyboardType(.numberPad)
                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section {
                        Picker("认证方式", selection: $authKind) {
                            Text("密码").tag("password")
                            Text("SSH 私钥").tag("privateKey")
                        }
                        .pickerStyle(.segmented)

                        if authKind == "password" {
                            SecureField("SSH 登录密码", text: $password)
                        } else {
                            HStack {
                                Text("PEM / OpenSSH 私钥")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("从剪贴板粘贴") {
                                    if let str = UIPasteboard.general.string, !str.isEmpty {
                                        privateKeyPEM = str
                                    }
                                }
                                .font(.caption.weight(.semibold))
                            }
                            TextEditor(text: $privateKeyPEM)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(minHeight: 100)
                            SecureField("私钥口令 Passphrase（选填）", text: $passphrase)
                        }
                        Toggle("保存至本机主机列表", isOn: $saveToServers)
                    } header: {
                        Text("身份认证（加密存储于本机钥匙串）")
                    }
                }

                if !validationError.isEmpty {
                    Section {
                        Text(validationError)
                            .foregroundStyle(MobilePalette.coral)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("新建终端连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("连接") { connectNow() }
                        .fontWeight(.bold)
                }
            }
        }
    }

    private func connectNow() {
        validationError = ""
        if transport == .meshPeer {
            let pid = selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else {
                validationError = "请选择或输入要直连的组网节点 ID。"
                return
            }
            let dummy = MobileBridgeSSHConfig(
                identifier: pid, host: pid, port: 22, timeoutSeconds: 20,
                transport: .meshPeer, auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                jump: nil, peerNodeId: pid
            )
            model.openCustomTerminal(
                title: aliasName.isEmpty ? "节点 \(pid.prefix(8))" : aliasName,
                subtitle: "直连（免 SSHD）· \(pid)",
                transport: .meshPeer,
                peerNodeID: pid,
                sshConfig: dummy
            )
            dismiss()
            return
        }

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portNum = Int(port) ?? 22
        guard !trimmedHost.isEmpty, !trimmedUser.isEmpty, (1...65535).contains(portNum) else {
            validationError = "请填写完整的主机地址、端口与用户名。"
            return
        }

        var jumpEndpoint: MobileBridgeJumpEndpoint?
        if transport == .jump {
            guard let jid = selectedJumpID, let jump = model.jumpChannels.first(where: { $0.id == jid }) else {
                validationError = "请选择一个已配置的跳板机通道。"
                return
            }
            let jSec = MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id)
            jumpEndpoint = MobileBridgeJumpEndpoint(
                id: jump.id.uuidString, host: jump.host, port: jump.port,
                auth: MobileBridgeSSHAuth(
                    method: jump.authentication.rawValue, username: jump.username,
                    password: jSec.password, privateKeyPem: jSec.privateKeyPEM, passphrase: jSec.passphrase
                )
            )
        }

        if transport == .meshSubnet && selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validationError = "请选择作为内网穿透出口的组网节点。"
            return
        }

        if saveToServers {
            let srv = ServerDefinition(
                name: aliasName,
                host: trimmedHost,
                port: portNum,
                username: trimmedUser,
                authentication: authKind == "privateKey" ? .privateKey : .password,
                privateKeyPath: authKind == "privateKey" ? "keychain://inline" : "",
                usesSSHConfig: false,
                connectionTimeoutSeconds: 30,
                jumpChannelID: transport == .jump ? selectedJumpID : nil,
                peerNodeID: transport == .meshSubnet ? selectedPeerID : nil,
                isPeerSelfHost: false
            )
            try? model.upsertServer(
                srv,
                secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase)
            )
            _ = model.openTerminalForHost(srv.id)
            dismiss()
            return
        }

        let cfg = MobileBridgeSSHConfig(
            identifier: UUID().uuidString,
            host: trimmedHost,
            port: portNum,
            timeoutSeconds: 30,
            transport: transport,
            auth: MobileBridgeSSHAuth(
                method: authKind, username: trimmedUser,
                password: password, privateKeyPem: privateKeyPEM, passphrase: passphrase
            ),
            jump: jumpEndpoint,
            peerNodeId: transport == .meshSubnet ? selectedPeerID : nil
        )
        model.openCustomTerminal(
            title: aliasName.isEmpty ? trimmedHost : aliasName,
            subtitle: "\(trimmedUser)@\(trimmedHost):\(portNum)",
            transport: transport,
            peerNodeID: transport == .meshSubnet ? selectedPeerID : nil,
            sshConfig: cfg
        )
        dismiss()
    }
}
