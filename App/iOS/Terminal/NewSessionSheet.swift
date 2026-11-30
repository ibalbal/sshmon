import SSHMonCore
import SwiftUI
import UIKit

struct NewTerminalSessionSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss

    var hostedInsideCover: Bool = false
    var onConnected: (() -> Void)? = nil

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
    @State private var lastAutoFilledUsername: String? = nil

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

                if transport.requiresPeerNode {
                    Section {
                        if selectablePeers.isEmpty {
                            Text(transport == .meshHostSSH
                                 ? LocalizedStringKey("暂无开放「本机 SSH」的组网节点。请在对端 Mac 的「组网」设置中开启本机 SSH。")
                                 : LocalizedStringKey("暂无在线组网节点，请先在「设置」登录组网账号。"))
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("选择节点", selection: $selectedPeerID) {
                                Text("请选择…").tag("")
                                ForEach(selectablePeers, id: \.node.id) { p in
                                    let title = p.node.name.isEmpty ? p.node.hostname : p.node.name
                                    Text("\(title) (\(p.node.online ? "在线" : "离线"))").tag(p.node.id)
                                }
                            }
                        }
                        TextField("或输入节点 ID", text: $selectedPeerID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("组网节点")
                    } footer: {
                        if transport == .meshHostSSH {
                            Text("经组网加密隧道连接对端 Mac 自身的「远程登录」sshd，需使用对端 Mac 的系统账户登录。")
                        }
                    }
                }

                if transport == .jump {
                    Section("SSH 跳板通道") {
                        if fleetStore.jumpChannels.isEmpty {
                            Text("请先在「设置 → SSH 跳板通道」中添加跳板机。")
                                .font(MobileType.caption)
                                .foregroundStyle(MobilePalette.amber)
                        } else {
                            Picker("跳板机", selection: $selectedJumpID) {
                                Text("请选择…").tag(UUID?.none)
                                ForEach(fleetStore.jumpChannels) { j in
                                    Text("\(j.displayName) (\(j.username)@\(j.host))").tag(UUID?.some(j.id))
                                }
                            }
                        }
                    }
                }

                if transport != .meshPeer {
                    Section("目标主机") {
                        TextField("显示名称（选填）", text: $aliasName)
                        if transport == .meshHostSSH {
                            LabeledContent("远端 sshd 端口") {
                                Text(String(selectedPeerNode?.effectiveHostSSHPort ?? 22))
                                    .monospacedDigit()
                                    .foregroundStyle(MobilePalette.secondary)
                            }
                        } else {
                            TextField("IP 或域名", text: $host)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                            TextField("端口", text: $port)
                                .keyboardType(.numberPad)
                        }
                        TextField(transport == .meshHostSSH ? LocalizedStringKey("对端 Mac 登录用户名") : LocalizedStringKey("用户名"), text: $username)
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
                                    .font(MobileType.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("从剪贴板粘贴") {
                                    if let str = UIPasteboard.general.string, !str.isEmpty {
                                        privateKeyPEM = str
                                    }
                                }
                                .font(MobileType.captionStrong)
                            }
                            TextEditor(text: $privateKeyPEM)
                                .font(MobileType.monoCaption)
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
                            .font(MobileType.caption)
                    }
                }
            }
            .navigationTitle("新建终端连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("连接") { connectNow() }.fontWeight(.bold) }
            }
            .onChange(of: selectedPeerID) { _, _ in applyHostSSHPeerDefaults() }
            .onChange(of: transport) { _, _ in applyHostSSHPeerDefaults() }
        }
    }

    /// Peers selectable for the current transport:
    /// - `.meshHostSSH`: peers advertising `HOST_SSH`.
    /// - `.meshPeer`: exclude peers that only advertise `HOST_SSH` without `PEER_PTY` (PTY would be refused).
    private var selectablePeers: [MeshPeerRuntimeStatus] {
        let peers = authStore.daemonStatus.peers
        switch transport {
        case .meshHostSSH:
            return peers.filter { $0.node.canUseHostSSH }
        case .meshPeer:
            return peers.filter { $0.node.allowHostPTY }
        default:
            return peers
        }
    }

    private var selectedPeerNode: MeshNodeInfo? {
        let pid = selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty else { return nil }
        return authStore.daemonStatus.peers.first(where: { $0.node.id == pid })?.node
    }

    /// Prefills the login name from the peer's sanitized advisory `hostSSHUser`, never over a user-typed value.
    private func applyHostSSHPeerDefaults() {
        guard transport == .meshHostSSH, let node = selectedPeerNode,
              let suggested = node.sanitizedHostSSHUser else { return }
        let current = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty || current == "root" || current == lastAutoFilledUsername {
            username = suggested
            lastAutoFilledUsername = suggested
        }
    }

    private func connectNow() {
        validationError = ""
        let trimmedPeerID = selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines)

        if transport == .meshPeer {
            guard !trimmedPeerID.isEmpty else {
                validationError = "请选择或输入要直连的组网节点 ID。"
                return
            }
            let dummy = MobileBridgeSSHConfig(
                identifier: trimmedPeerID, host: trimmedPeerID, port: 22, timeoutSeconds: 20,
                transport: .meshPeer, auth: MobileBridgeSSHAuth(method: "automatic", username: "peer"),
                jump: nil, peerNodeId: trimmedPeerID
            )
            model.openCustomTerminal(
                title: aliasName.isEmpty ? "节点 \(trimmedPeerID.prefix(8))" : aliasName,
                subtitle: "直连（免 SSHD）· \(trimmedPeerID)",
                transport: .meshPeer,
                peerNodeID: trimmedPeerID,
                sshConfig: dummy,
                presentImmediately: hostedInsideCover
            )
            onConnected?()
            dismiss()
            return
        }

        let isHostSSH = transport == .meshHostSSH
        let trimmedHost = isHostSSH
            ? ServerDefinition.hostSSHPlaceholderHost
            : host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portNum = isHostSSH
            ? (selectedPeerNode?.effectiveHostSSHPort ?? 22)
            : (Int(port) ?? 22)

        if isHostSSH {
            guard !trimmedPeerID.isEmpty else {
                validationError = String(localized: "请选择开放本机 SSH 的组网节点。")
                return
            }
            guard !trimmedUser.isEmpty else {
                validationError = String(localized: "请输入对端 Mac 的登录用户名（本机 SSH 隧道）。")
                return
            }
        } else {
            guard !trimmedHost.isEmpty, !trimmedUser.isEmpty, (1...65535).contains(portNum) else {
                validationError = "请填写完整的主机地址、端口与用户名。"
                return
            }
        }

        var jumpEndpoint: MobileBridgeJumpEndpoint?
        if transport == .jump {
            guard let jid = selectedJumpID, let jump = fleetStore.jumpChannels.first(where: { $0.id == jid }) else {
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

        if transport == .meshSubnet && trimmedPeerID.isEmpty {
            validationError = "请选择作为内网穿透出口的组网节点。"
            return
        }

        let resolvedPeerID: String? = (transport == .meshSubnet || isHostSSH) ? trimmedPeerID : nil
        let resolvedAlias = aliasName.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerLabel = selectedPeerNode?.displayName ?? String(trimmedPeerID.prefix(8))

        if saveToServers {
            let srv = ServerDefinition(
                name: resolvedAlias.isEmpty && isHostSSH ? peerLabel : resolvedAlias,
                host: trimmedHost,
                port: portNum,
                username: trimmedUser,
                authentication: authKind == "privateKey" ? .privateKey : .password,
                privateKeyPath: authKind == "privateKey" ? "keychain://inline" : "",
                usesSSHConfig: false,
                connectionTimeoutSeconds: 30,
                jumpChannelID: transport == .jump ? selectedJumpID : nil,
                peerNodeID: resolvedPeerID,
                isPeerSelfHost: false,
                peerRouteMode: isHostSSH ? .hostSSH : .subnet
            )
            if isHostSSH, let message = srv.validationMessage {
                validationError = message
                return
            }
            try? fleetStore.upsertServer(
                srv,
                secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase)
            )
            _ = model.openTerminalForHost(srv.id, presentImmediately: hostedInsideCover)
            onConnected?()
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
            peerNodeId: resolvedPeerID
        )
        let title = resolvedAlias.isEmpty ? (isHostSSH ? peerLabel : trimmedHost) : resolvedAlias
        let subtitle = isHostSSH
            ? FleetStore.hostSSHSubtitle(user: trimmedUser, peerLabel: peerLabel)
            : "\(trimmedUser)@\(trimmedHost):\(portNum)"
        model.openCustomTerminal(
            title: title,
            subtitle: subtitle,
            transport: transport,
            peerNodeID: resolvedPeerID,
            sshConfig: cfg,
            presentImmediately: hostedInsideCover
        )
        onConnected?()
        dismiss()
    }
}
