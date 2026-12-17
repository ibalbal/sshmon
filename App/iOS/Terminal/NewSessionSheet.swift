import SSHMonCore
import SwiftUI
import UIKit

struct NewTerminalSessionSheet: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var presentAfterDismissal: Binding<Bool>? = nil

    private var hostedInsideCover: Bool { presentAfterDismissal == nil }

    private enum ConnectionMethod {
        case direct, jump, meshPeer, meshHostSSH, meshSubnet

        var sshPeerMode: MeshPeerRouteMode? {
            switch self {
            case .meshSubnet: .subnet
            case .meshHostSSH: .hostSSH
            case .direct, .jump, .meshPeer: nil
            }
        }
    }

    @State private var method: ConnectionMethod = .direct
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

    private var needsSubnetExit: Bool {
        method == .meshSubnet && selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("连接方式", selection: $method) {
                        Text("直连").tag(ConnectionMethod.direct)
                        Text("跳板").tag(ConnectionMethod.jump)
                        Text("Mesh 节点").tag(ConnectionMethod.meshPeer)
                        Text("Mesh 节点上的 SSH").tag(ConnectionMethod.meshHostSSH)
                        Text("内网穿透（经组网）").tag(ConnectionMethod.meshSubnet)
                    }
                }

                if method == .meshPeer || method.sshPeerMode != nil {
                    Section {
                        if selectablePeers.isEmpty {
                            Text(method == .meshHostSSH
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
                        if needsSubnetExit && !validationError.isEmpty {
                            Text(validationError).foregroundStyle(MobilePalette.coral)
                        } else if method == .meshHostSSH {
                            Text("经组网加密隧道连接对端 Mac 自身的「远程登录」sshd，需使用对端 Mac 的系统账户登录。")
                        }
                    }
                }

                if method == .jump {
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

                if method != .meshPeer {
                    Section("目标主机") {
                        TextField("显示名称（选填）", text: $aliasName)
                        if method == .meshHostSSH {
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
                        TextField(method == .meshHostSSH ? LocalizedStringKey("对端 Mac 登录用户名") : LocalizedStringKey("用户名"), text: $username)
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

                if !needsSubnetExit && !validationError.isEmpty {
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
            .onChange(of: selectedPeerID) { _, _ in
                validationError = ""
                applyHostSSHPeerDefaults()
            }
            .onChange(of: method) { _, _ in
                validationError = ""
                if let node = selectedPeerNode, !selectablePeers.contains(where: { $0.node.id == node.id }) {
                    selectedPeerID = ""
                }
                applyHostSSHPeerDefaults()
            }
        }
    }

    /// Peers selectable for the current method:
    /// - `.meshHostSSH`: peers advertising `HOST_SSH`.
    /// - `.meshPeer`: exclude peers that only advertise `HOST_SSH` without `PEER_PTY` (PTY would be refused).
    private var selectablePeers: [MeshPeerRuntimeStatus] {
        let peers = authStore.daemonStatus.peers
        switch method {
        case .meshHostSSH:
            return peers.filter { $0.node.canUseHostSSH }
        case .meshPeer:
            return peers.filter { $0.node.allowHostPTY }
        case .meshSubnet, .direct, .jump:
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
        guard method == .meshHostSSH, let node = selectedPeerNode,
              let suggested = node.sanitizedHostSSHUser else { return }
        let current = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty || current == "root" || current == lastAutoFilledUsername {
            username = suggested
            lastAutoFilledUsername = suggested
        }
    }

    static func makeSSHServer(
        name: String, host: String, port: Int, username: String, authentication: AuthenticationMethod,
        jumpChannelID: UUID?, peerMode: MeshPeerRouteMode?, peerID: String
    ) throws(MobileBridgeError) -> ServerDefinition {
        let nodeID = peerID.trimmingCharacters(in: .whitespacesAndNewlines)
        if peerMode == .subnet && nodeID.isEmpty {
            throw .message(String(localized: "请选择作为内网穿透出口的组网节点。"))
        }
        if peerMode != .hostSSH && (host.isEmpty || username.isEmpty || !(1...65535).contains(port)) {
            throw .message(String(localized: "请填写完整的主机地址、端口与用户名。"))
        }
        let server = ServerDefinition(
            name: name, host: host, port: port, username: username, authentication: authentication,
            privateKeyPath: authentication == .privateKey ? "keychain://inline" : "",
            usesSSHConfig: false, connectionTimeoutSeconds: 30, jumpChannelID: jumpChannelID,
            peerNodeID: peerMode == nil ? nil : nodeID, isPeerSelfHost: false,
            peerRouteMode: peerMode ?? .subnet
        )
        if let message = server.validationMessage { throw .message(message) }
        return server
    }

    private func connectNow() {
        validationError = ""
        let trimmedPeerID = selectedPeerID.trimmingCharacters(in: .whitespacesAndNewlines)

        if method == .meshPeer {
            guard !trimmedPeerID.isEmpty, selectedPeerNode?.allowHostPTY != false else {
                validationError = String(localized: "请选择或输入 Mesh 节点 ID。")
                return
            }
            model.openCustomTerminal(
                title: selectedPeerNode?.displayName ?? String(trimmedPeerID.prefix(8)),
                subtitle: trimmedPeerID,
                target: AirTTYConnectionTarget(serverID: trimmedPeerID, peerNodeID: trimmedPeerID, peerService: .peer),
                credentialSource: nil,
                presentImmediately: hostedInsideCover
            )
            finishOpening()
            return
        }

        let isHostSSH = method == .meshHostSSH
        let trimmedHost = isHostSSH
            ? ServerDefinition.hostSSHPlaceholderHost
            : host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portNum = isHostSSH
            ? (selectedPeerNode?.effectiveHostSSHPort ?? 22)
            : (Int(port) ?? 0)

        if isHostSSH {
            guard !trimmedPeerID.isEmpty, selectedPeerNode?.canUseHostSSH != false else {
                validationError = String(localized: "请选择开放本机 SSH 的组网节点。")
                return
            }
            guard !trimmedUser.isEmpty else {
                validationError = String(localized: "请输入对端 Mac 的登录用户名（本机 SSH 隧道）。")
                return
            }
        }

        if method == .jump, selectedJumpID == nil {
            validationError = String(localized: "请选择一个已配置的跳板通道。")
            return
        }

        let resolvedAlias = aliasName.trimmingCharacters(in: .whitespacesAndNewlines)
        let peerLabel = selectedPeerNode?.displayName ?? String(trimmedPeerID.prefix(8))

        let srv: ServerDefinition
        let target: AirTTYConnectionTarget
        let credentialSource: any AirTTYCredentialSource
        do {
            let authMethod: AuthenticationMethod = authKind == "privateKey" ? .privateKey : .password
            srv = try Self.makeSSHServer(
                name: resolvedAlias.isEmpty && isHostSSH ? peerLabel : resolvedAlias,
                host: trimmedHost, port: portNum, username: trimmedUser,
                authentication: authMethod,
                jumpChannelID: method == .jump ? selectedJumpID : nil,
                peerMode: method.sshPeerMode, peerID: selectedPeerID
            )
            if saveToServers {
                let hasKey = authMethod == .privateKey && !privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                _ = try fleetStore.configuration.connectionTarget(
                    for: srv, hasInlinePrivateKey: hasKey, inlinePrivateKeyPEM: hasKey ? privateKeyPEM : nil
                )
                try fleetStore.upsertServer(
                    srv, basis: .unsaved, password: password.isEmpty ? nil : password,
                    privateKeyPEM: privateKeyPEM, passphrase: passphrase
                )
                target = try fleetStore.configuration.connectionTarget(for: srv)
                credentialSource = fleetStore.configuration.boundCredentialSource(for: target)
            } else {
                (target, credentialSource) = try fleetStore.configuration.quickConnection(
                    for: srv, password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase
                )
            }
        } catch {
            validationError = error.localizedDescription
            return
        }
        let title = resolvedAlias.isEmpty ? (isHostSSH ? peerLabel : trimmedHost) : resolvedAlias
        let subtitle = isHostSSH
            ? FleetStore.hostSSHSubtitle(user: trimmedUser, peerLabel: peerLabel)
            : "\(trimmedUser)@\(trimmedHost):\(portNum)"
        model.openCustomTerminal(
            title: title,
            subtitle: subtitle,
            serverID: saveToServers ? srv.id : nil,
            target: target,
            credentialSource: credentialSource,
            presentImmediately: hostedInsideCover
        )
        finishOpening()
    }

    private func finishOpening() {
        presentAfterDismissal?.wrappedValue = true
        dismiss()
    }
}
