import SwiftUI
import SwiftTerm
import UIKit

struct MobileTerminalWorkspaceView: View {
    @EnvironmentObject private var model: MobileAppModel
    @State private var showingNewConnectionSheet = false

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
                MobilePalette.background.ignoresSafeArea()

                if let session = activeSession {
                    ActiveTerminalContainer(session: session) {
                        model.closeTerminal(id: session.id)
                    }
                    .id(session.id)
                } else {
                    emptyTerminalLauncher
                }
            }
            .navigationTitle("紧急排障终端")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !model.terminalSessions.isEmpty {
                        sessionPickerMenu
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewConnectionSheet = true
                    } label: {
                        Label("新建会话", systemImage: "plus.rectangle.on.rectangle")
                            .foregroundStyle(MobilePalette.mint)
                    }
                }
            }
            .sheet(isPresented: $showingNewConnectionSheet) {
                NewTerminalSessionSheet()
                    .environmentObject(model)
            }
        }
    }

    private var sessionPickerMenu: some View {
        Menu {
            ForEach(model.terminalSessions) { sess in
                Button {
                    model.selectedTerminalID = sess.id
                } label: {
                    HStack {
                        Text("\(sess.title) (\(sess.transport.shortBadge))")
                        if sess.id == activeSession?.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.stack.fill")
                Text("\(model.terminalSessions.count)")
                    .monospacedDigit()
            }
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(MobilePalette.cyan)
        }
    }

    private var emptyTerminalLauncher: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(MobilePalette.mint.opacity(0.14))
                            .frame(width: 64, height: 64)
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(MobilePalette.mint)
                    }
                    Text("全通道触控排障终端")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(MobilePalette.text)
                    Text("原生支持 SSH 直连、单跳 SSH 跳板、组网免 SSHD (PEER_PTY) 与组网内网穿透 (SUBNET_TCP)，配备双排触控快捷键与多行粘贴二次确认。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MobilePalette.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 16)

                Button {
                    showingNewConnectionSheet = true
                } label: {
                    Label("新建终端连接…", systemImage: "bolt.horizontal.circle.fill")
                        .font(.system(size: 15, weight: .bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(MobilePalette.mint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)

                if !model.localServers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("快速连接已保存主机")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MobilePalette.secondary)

                        ForEach(model.localServers) { srv in
                            Button {
                                _ = model.openTerminalForHost(srv.id)
                            } label: {
                                HStack {
                                    Image(systemName: "server.rack")
                                        .foregroundStyle(MobilePalette.mint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(srv.displayName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(MobilePalette.text)
                                        Text(srv.isPeerSelfHost ? "组网免 SSHD · \(srv.peerNodeID ?? "")" : "\(srv.username)@\(srv.host):\(srv.port)")
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(MobilePalette.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(MobilePalette.mint)
                                }
                                .padding(12)
                                .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                let ptyPeers = model.daemonStatus.peers.filter { $0.node.online && $0.node.allowHostPTY }
                if !ptyPeers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("在线组网节点 · 免 SSHD 直连终端")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MobilePalette.cyan)

                        ForEach(ptyPeers, id: \.node.id) { peer in
                            Button {
                                let uuid = DeterministicNodeUUID.uuid(forNodeID: peer.node.id)
                                _ = model.openTerminalForHost(uuid)
                            } label: {
                                HStack {
                                    Image(systemName: "point.3.connected.trianglepath.dotted")
                                        .foregroundStyle(MobilePalette.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.node.name.isEmpty ? peer.node.hostname : peer.node.name)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(MobilePalette.text)
                                        Text("PEER_PTY · \(peer.node.osType) · \(peer.linkType.rawValue.uppercased())")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(MobilePalette.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "bolt.fill")
                                        .foregroundStyle(MobilePalette.cyan)
                                }
                                .padding(12)
                                .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MobilePalette.line, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(16)
        }
    }
}

private struct ActiveTerminalContainer: View {
    @ObservedObject var session: MobileTerminalSessionController
    let onClose: () -> Void

    @State private var showingMultilinePasteAlert = false

    private var activePrompt: Binding<MobilePromptEvent?> {
        Binding(
            get: {
                if case .awaitingHostTrust(let p) = session.phase { return p }
                return nil
            },
            set: { newVal in
                if newVal == nil, case .awaitingHostTrust = session.phase {
                    session.respondHostTrust(approved: false)
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            terminalTopStatusBar

            ZStack(alignment: .bottomTrailing) {
                MobileTerminalRepresentable(session: session) { text, count in
                    session.pendingMultilinePaste = (text, count)
                    showingMultilinePasteAlert = true
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if session.scrolledLinesFromBottom > 0 || session.isScrollLocked {
                    Button {
                        session.attachedTerminalView?.scrollToBottom()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.to.line.compact")
                            Text(session.scrolledLinesFromBottom > 0 ? "回到底部 (-\(session.scrolledLinesFromBottom)行)" : "解除滚屏锁定")
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MobilePalette.elevated.opacity(0.95), in: Capsule())
                        .foregroundStyle(MobilePalette.amber)
                        .overlay(Capsule().stroke(MobilePalette.amber.opacity(0.45), lineWidth: 1))
                    }
                    .padding(12)
                }
            }
        }
        .sheet(item: activePrompt) { prompt in
            HostKeyVerificationModal(prompt: prompt) { approved in
                session.respondHostTrust(approved: approved)
            }
        }
        .alert(
            "确认粘贴多行命令？",
            isPresented: $showingMultilinePasteAlert,
            presenting: session.pendingMultilinePaste
        ) { pending in
            Button("取消", role: .cancel) {
                session.pendingMultilinePaste = nil
            }
            Button("确认发送 (\(pending.lineCount) 行)", role: .destructive) {
                session.attachedTerminalView?.confirmPaste(pending.text)
                session.pendingMultilinePaste = nil
            }
        } message: { pending in
            let preview = String(pending.text.prefix(180))
            Text("多行文本包含换行符，粘贴至 Shell 可能立即执行其中的命令：\n\n\(preview)")
        }
    }

    private var terminalTopStatusBar: some View {
        HStack(spacing: 8) {
            phaseDot
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(session.dynamicTitle.isEmpty ? session.title : session.dynamicTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Text(session.transport.shortBadge)
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(MobilePalette.cyan.opacity(0.16), in: Capsule())
                        .foregroundStyle(MobilePalette.cyan)
                }
                Text("\(session.subtitle) · \(session.currentCols)×\(session.currentRows)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Quick Terminal Controls Menu (Font zoom, Scrollback Lock, Copy/Paste, Reconnect, Close)
            Menu {
                Button {
                    session.attachedTerminalView?.stepFontSize(delta: 1.5)
                } label: {
                    Label("放大字号", systemImage: "textformat.size.larger")
                }
                Button {
                    session.attachedTerminalView?.stepFontSize(delta: -1.5)
                } label: {
                    Label("缩小字号", systemImage: "textformat.size.smaller")
                }
                Button {
                    session.attachedTerminalView?.isScrollbackLocked.toggle()
                } label: {
                    Label(session.isScrollLocked ? "解除滚屏锁定" : "锁定历史滚屏", systemImage: session.isScrollLocked ? "lock.open" : "lock")
                }
                Divider()
                Button {
                    _ = session.attachedTerminalView?.copySelectionOrScreen()
                } label: {
                    Label("复制选区 / 当前屏显", systemImage: "doc.on.doc")
                }
                Button {
                    session.attachedTerminalView?.requestPasteFromClipboard()
                } label: {
                    Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                }
                Divider()
                Button {
                    session.reconnect()
                } label: {
                    Label("重新连接会话", systemImage: "arrow.clockwise")
                }
                Button(role: .destructive) {
                    onClose()
                } label: {
                    Label("断开并关闭标签", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(7)
                    .background(MobilePalette.elevated, in: Circle())
                    .foregroundStyle(MobilePalette.text)
            }

            Button {
                if let tv = session.attachedTerminalView {
                    if tv.isFirstResponder {
                        tv.resignFirstResponder()
                    } else {
                        _ = tv.becomeFirstResponder()
                    }
                }
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(7)
                    .background(MobilePalette.elevated, in: Circle())
                    .foregroundStyle(MobilePalette.mint)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }

    private var phaseDot: some View {
        let color: SwiftUI.Color
        switch session.phase {
        case .connected: color = MobilePalette.mint
        case .connecting, .awaitingHostTrust: color = MobilePalette.amber
        case .exited: color = MobilePalette.secondary
        case .failed: color = MobilePalette.coral
        }
        return Circle().fill(color).frame(width: 8, height: 8)
    }
}

struct MobileTerminalRepresentable: UIViewRepresentable {
    @ObservedObject var session: MobileTerminalSessionController
    let onMultilinePaste: @MainActor (String, Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, onMultilinePaste: onMultilinePaste)
    }

    func makeUIView(context: Context) -> MobileTerminalView {
        let view = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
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
                MobilePalette.background.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            Image(systemName: prompt.check.changed ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(prompt.check.changed ? MobilePalette.coral : MobilePalette.amber)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(prompt.check.changed ? "警告：服务器主机密钥已变更！" : "首次连接 · 请确认主机密钥指纹")
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(MobilePalette.text)
                                Text(prompt.check.isJumpHost ? "跳板机身份核验 · \(prompt.check.target)" : "目标主机身份核验 · \(prompt.check.target)")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        }

                        if prompt.check.changed {
                            Text("远端返回的公钥指纹与本机此前信任的记录不一致！如果服务器未重装系统或更换密钥，可能存在中间人拦截风险，请务必线下核实后再决定。")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MobilePalette.coral)
                                .padding(12)
                                .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("当前公钥算法：\(prompt.check.keyType)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MobilePalette.secondary)

                            Text(prompt.check.fingerprint)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MobilePalette.mint)
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(MobilePalette.strongLine, lineWidth: 1))

                            if let prev = prompt.check.previousFingerprint, !prev.isEmpty {
                                Text("历史已信任指纹：")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(MobilePalette.secondary)
                                    .padding(.top, 4)
                                Text(prev)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(MobilePalette.amber)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }

                        HStack(spacing: 12) {
                            Button(role: .cancel) {
                                onDecision(false)
                            } label: {
                                Text("拒绝并断开")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(MobilePalette.text)
                            }

                            Button {
                                onDecision(true)
                            } label: {
                                Text(prompt.check.changed ? "更新信任并继续" : "信任指纹并连接")
                                    .font(.system(size: 14, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(prompt.check.changed ? MobilePalette.coral : MobilePalette.mint,
                                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(prompt.check.changed ? .white : .black)
                            }
                        }
                        .padding(.top, 8)
                    }
                    .padding(18)
                }
            }
            .navigationTitle("SSH 主机身份验证")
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
                Section("通道模式（支持全部 4 种连接路径）") {
                    Picker("连接通道", selection: $transport) {
                        ForEach(MobileChannelTransport.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }

                if transport == .meshPeer || transport == .meshSubnet {
                    Section("组网目标 / 出口节点") {
                        if model.daemonStatus.peers.isEmpty {
                            Text("当前暂无在线组网节点。请先在「协同与设置」页登录组网账号。")
                                .font(.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("组网节点", selection: $selectedPeerID) {
                                Text("请选择节点…").tag("")
                                ForEach(model.daemonStatus.peers, id: \.node.id) { p in
                                    let title = p.node.name.isEmpty ? p.node.hostname : p.node.name
                                    Text("\(title) (\(p.node.online ? "在线" : "离线"))").tag(p.node.id)
                                }
                            }
                        }
                        TextField("或手动输入节点 ID", text: $selectedPeerID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if transport == .jump {
                    Section("SSH 跳板机") {
                        if model.jumpChannels.isEmpty {
                            Text("请先在「协同与设置」中添加跳板机通道。")
                                .font(.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("跳板通道", selection: $selectedJumpID) {
                                Text("请选择跳板机…").tag(UUID?.none)
                                ForEach(model.jumpChannels) { j in
                                    Text("\(j.displayName) (\(j.username)@\(j.host))").tag(UUID?.some(j.id))
                                }
                            }
                        }
                    }
                }

                if transport != .meshPeer {
                    Section("目标 SSH 主机") {
                        TextField("备注名称（可选）", text: $aliasName)
                        TextField("主机 IP 或域名", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("SSH 端口", text: $port)
                            .keyboardType(.numberPad)
                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("认证方式（严格保存在本机钥匙串）") {
                        Picker("认证", selection: $authKind) {
                            Text("账号密码").tag("password")
                            Text("SSH 私钥 (PEM/OpenSSH)").tag("privateKey")
                        }
                        .pickerStyle(.segmented)

                        if authKind == "password" {
                            SecureField("SSH 登录密码", text: $password)
                        } else {
                            TextEditor(text: $privateKeyPEM)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(minHeight: 110)
                            SecureField("私钥口令 Passphrase（若无留空）", text: $passphrase)
                        }
                        Toggle("同时保存至本地主机列表", isOn: $saveToServers)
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
                    Button("立即连接") { connectNow() }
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
                subtitle: "组网免 SSHD · \(pid)",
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
