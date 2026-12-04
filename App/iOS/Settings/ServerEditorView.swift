import SSHMonCore
import SwiftUI
import UIKit

struct ServerEditorSheet: View {
    @Environment(AuthStore.self) private var authStore
    @Environment(FleetStore.self) private var fleetStore
    @Environment(\.dismiss) private var dismiss

    let existing: ServerDefinition?
    var prefillID: UUID? = nil
    var prefillName: String = ""
    var prefillHostSSHPeerID: String? = nil

    @State private var name: String = ""
    @State private var channelKind: String = "direct"
    @State private var host: String = ""
    @State private var port: String = "22"
    @State private var username: String = "root"
    @State private var authMethod: AuthenticationMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var passphrase: String = ""
    @State private var jumpID: UUID?
    @State private var peerNodeID: String = ""
    @State private var errorText: String = ""
    @State private var lastAutoFilledUsername: String? = nil

    private static let hostSSHKind = "mesh_host_ssh"
    private static let unresolvedKind = "unresolved"
    private var existingCombinesJumpAndMesh: Bool {
        guard let existing else { return false }
        return existing.jumpChannelID != nil && (existing.isPeerSelfHost || existing.peerNodeID != nil)
    }

    private var selectedJumpError: String? {
        guard channelKind == Self.unresolvedKind || (channelKind == "jump" && jumpID != nil) else { return nil }
        do {
            _ = try selectedJumpChannel()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var isHostSSH: Bool { channelKind == Self.hostSSHKind }

    /// Approved peers advertising the sandbox-compliant `HOST_SSH` tunnel into their own Remote Login.
    private var hostSSHPeers: [MeshPeerRuntimeStatus] {
        authStore.daemonStatus.peers.filter { $0.node.canUseHostSSH }
    }

    /// Peers selectable for `mesh_peer` (exclude peers that refuse zero-SSHD PTY) or `mesh_subnet`.
    private var standardMeshPeers: [MeshPeerRuntimeStatus] {
        let peers = authStore.daemonStatus.peers
        return channelKind == "mesh_peer" ? peers.filter { $0.node.allowHostPTY } : peers
    }

    private var selectedPeerNode: MeshNodeInfo? {
        let pid = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pid.isEmpty else { return nil }
        return authStore.daemonStatus.peers.first(where: { $0.node.id == pid })?.node
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息与通道") {
                    TextField("显示名称（如 hk-prod-01）", text: $name)
                    Picker("连接通道", selection: $channelKind) {
                        if existingCombinesJumpAndMesh {
                            Text("请重新选择通道").tag(Self.unresolvedKind)
                        }
                        Text("SSH 直连").tag("direct")
                        Text("SSH 跳板机").tag("jump")
                        Text("内网穿透（经组网）").tag("mesh_subnet")
                        Text("直连（免 SSHD）").tag("mesh_peer")
                        Text("本机 SSH（经组网隧道）").tag(Self.hostSSHKind)
                    }
                    if let selectedJumpError {
                        Text(selectedJumpError).foregroundStyle(MobilePalette.coral).font(MobileType.caption)
                    }
                }

                if channelKind == "jump" {
                    Section("跳板机") {
                        Picker("跳板通道", selection: $jumpID) {
                            Text("请选择…").tag(UUID?.none)
                            if let jumpID, !fleetStore.jumpChannels.contains(where: { $0.id == jumpID }) {
                                Text("原跳板通道已不存在").tag(UUID?.some(jumpID))
                            }
                            ForEach(fleetStore.jumpChannels) { j in
                                Text(j.displayName).tag(UUID?.some(j.id))
                            }
                        }
                    }
                }

                if channelKind == "mesh_subnet" || channelKind == "mesh_peer" {
                    Section("组网节点") {
                        if !standardMeshPeers.isEmpty {
                            Picker("已知节点", selection: $peerNodeID) {
                                Text("请选择…").tag("")
                                ForEach(standardMeshPeers, id: \.node.id) { p in
                                    Text(p.node.name.isEmpty ? p.node.hostname : p.node.name).tag(p.node.id)
                                }
                            }
                        }
                        TextField("组网节点 ID", text: $peerNodeID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if isHostSSH {
                    hostSSHPeerSection
                }

                if channelKind != "mesh_peer" {
                    Section("目标地址") {
                        if isHostSSH {
                            LabeledContent("远端 sshd 端口") {
                                Text(port)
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
                        TextField(isHostSSH ? LocalizedStringKey("对端 Mac 登录用户名") : LocalizedStringKey("用户名"), text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("认证凭据（仅存本机钥匙串）") {
                        Picker("认证方式", selection: $authMethod) {
                            Text("密码").tag(AuthenticationMethod.password)
                            Text("SSH 私钥").tag(AuthenticationMethod.privateKey)
                        }
                        .pickerStyle(.segmented)

                        if authMethod == .password {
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
                                .frame(minHeight: 110)
                            SecureField("私钥口令 Passphrase（选填）", text: $passphrase)
                        }
                    }
                    ServerKeyVaultSection(
                        authMethod: $authMethod,
                        privateKeyPEM: $privateKeyPEM,
                        passphrase: $passphrase,
                        draftPassword: password,
                        serverLabel: name.isEmpty ? (isHostSSH ? (selectedPeerNode?.displayName ?? peerNodeID) : host) : name,
                        makeDeployConnection: { overridePwd in
                            let trimmedOverride = overridePwd?.trimmingCharacters(in: .newlines) ?? ""
                            if !trimmedOverride.isEmpty {
                                return buildNativeSSHConnection(overrideAuthMethod: "password", overridePassword: trimmedOverride)
                            }
                            return buildNativeSSHConnection(overrideAuthMethod: "automatic", overridePassword: nil)
                        }
                    )

                    ServerConnectionTestSection(
                        makeConnection: {
                            buildNativeSSHConnection()
                        }
                    )
                }

                if !errorText.isEmpty {
                    Section {
                        Text(errorText).foregroundStyle(MobilePalette.coral).font(MobileType.caption)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() }.fontWeight(.bold) }
            }
            .onAppear { populate() }
            .onChange(of: peerNodeID) { _, _ in
                if isHostSSH { applyHostSSHPeerDefaults() }
            }
            .onChange(of: channelKind) { _, _ in
                if isHostSSH { applyHostSSHPeerDefaults() }
            }
        }
    }

    @ViewBuilder
    private var hostSSHPeerSection: some View {
        Section {
            if hostSSHPeers.isEmpty {
                Text("暂无开放「本机 SSH」的组网节点。请在对端 Mac 的「组网」设置中开启本机 SSH（需启用系统「远程登录」）。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.amber)
            } else {
                Picker("已知节点", selection: $peerNodeID) {
                    Text("请选择…").tag("")
                    ForEach(hostSSHPeers, id: \.node.id) { p in
                        Text("\(p.node.displayName) (\(p.node.online ? "在线" : "离线"))").tag(p.node.id)
                    }
                }
            }
            TextField("组网节点 ID", text: $peerNodeID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("组网节点（本机 SSH）")
        } footer: {
            Text("经组网加密隧道连接对端 Mac 自身的「远程登录」sshd，需使用对端 Mac 的系统账户登录。")
        }
    }

    /// Port follows the peer's advertised Remote Login port; the username is prefilled from the peer's
    /// sanitized advisory login name only when the user has not chosen/saved one.
    private func applyHostSSHPeerDefaults() {
        guard let node = selectedPeerNode, node.canUseHostSSH else { return }
        port = String(node.effectiveHostSSHPort)
        let savedUser = existing?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if savedUser.isEmpty,
           currentUser.isEmpty || currentUser == "root" || currentUser == lastAutoFilledUsername,
           let suggested = node.sanitizedHostSSHUser {
            username = suggested
            lastAutoFilledUsername = suggested
        }
    }

    private func populate() {
        if let srv = existing {
            name = srv.name
            host = srv.host
            port = String(srv.port)
            username = srv.username
            authMethod = srv.authentication == .privateKey ? .privateKey : .password
            jumpID = srv.jumpChannelID
            peerNodeID = srv.peerNodeID ?? ""
            if existingCombinesJumpAndMesh { channelKind = Self.unresolvedKind }
            else if srv.isPeerSelfHost { channelKind = "mesh_peer" }
            else if srv.usesPeerHostSSH { channelKind = Self.hostSSHKind }
            else if srv.jumpChannelID != nil { channelKind = "jump" }
            else if srv.peerNodeID != nil { channelKind = "mesh_subnet" }
            else { channelKind = "direct" }

            let sec = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
            password = sec.password
            privateKeyPEM = sec.privateKeyPEM
            passphrase = sec.passphrase
        } else {
            name = prefillName
            if let explicitPeerID = prefillHostSSHPeerID, !explicitPeerID.isEmpty {
                channelKind = Self.hostSSHKind
                peerNodeID = explicitPeerID
                applyHostSSHPeerDefaults()
            } else if let prefillID,
                      let peer = authStore.daemonStatus.peers.first(where: { DeterministicNodeUUID.uuid(forNodeID: $0.node.id) == prefillID }),
                      peer.node.canUseHostSSH, !peer.node.allowHostPTY {
                // Configuring a live HOST_SSH-only peer (PTY refused): preselect the tunnel route.
                channelKind = Self.hostSSHKind
                peerNodeID = peer.node.id
                applyHostSSHPeerDefaults()
            }
        }
    }

    private func selectedJumpChannel() throws(MobileBridgeError) -> SSHJumpChannel? {
        if channelKind == "jump" {
            return try fleetStore.requiredJumpChannel(for: jumpID)
        }
        if channelKind == Self.unresolvedKind, let existing {
            return try fleetStore.configuredJumpChannel(for: existing)
        }
        return nil
    }

    private func save() {
        errorText = ""
        let selectedJump: SSHJumpChannel?
        do {
            selectedJump = try selectedJumpChannel()
        } catch {
            errorText = error.localizedDescription
            return
        }
        let id = existing?.id ?? prefillID ?? UUID()
        let portNum = Int(port) ?? 22
        let isPeerSelf = channelKind == "mesh_peer"
        let trimmedPeerID = peerNodeID.trimmingCharacters(in: .whitespaces)

        if isHostSSH {
            guard !trimmedPeerID.isEmpty else {
                errorText = String(localized: "请选择开放本机 SSH 的组网节点。")
                return
            }
            guard !username.trimmingCharacters(in: .whitespaces).isEmpty else {
                errorText = String(localized: "请输入对端 Mac 的登录用户名（本机 SSH 隧道）。")
                return
            }
        } else if !isPeerSelf {
            guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
                  !username.trimmingCharacters(in: .whitespaces).isEmpty else {
                errorText = "请填写主机地址与 SSH 用户名。"
                return
            }
        } else if trimmedPeerID.isEmpty {
            errorText = "请选择组网节点。"
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let resolvedName: String
        if isHostSSH, trimmedName.isEmpty {
            resolvedName = selectedPeerNode?.displayName ?? ""
        } else {
            resolvedName = trimmedName
        }
        let usesPeer = channelKind == "mesh_subnet" || isPeerSelf || isHostSSH

        let def = ServerDefinition(
            id: id,
            name: resolvedName,
            host: isHostSSH ? ServerDefinition.hostSSHPlaceholderHost : host.trimmingCharacters(in: .whitespaces),
            port: isHostSSH ? (selectedPeerNode?.effectiveHostSSHPort ?? portNum) : portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: authMethod,
            privateKeyPath: authMethod == .privateKey ? "keychain://inline" : "",
            usesSSHConfig: false,
            connectionTimeoutSeconds: existing?.connectionTimeoutSeconds ?? 30,
            jumpChannelID: selectedJump?.id,
            peerNodeID: usesPeer ? trimmedPeerID : nil,
            isPeerSelfHost: isPeerSelf,
            tunBypassPolicy: existing?.tunBypassPolicy ?? .inherit,
            sshEngineMode: existing?.sshEngineMode ?? .native,
            portForwards: existing?.portForwards ?? [],
            peerRouteMode: isHostSSH ? .hostSSH : .subnet
        )

        if isHostSSH, let message = def.validationMessage {
            errorText = message
            return
        }

        do {
            try fleetStore.upsertServer(def, secrets: .init(password: password, privateKeyPEM: privateKeyPEM, passphrase: passphrase))
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func buildNativeSSHConnection(
        overrideAuthMethod: String? = nil,
        overridePassword: String? = nil
    ) -> Result<MobileNativeSSHConnectionPayload, MobileBridgeError> {
        // HOST_SSH: Go ignores host/port for dialing (the peer always uses its own loopback sshd).
        let trimmedHost = isHostSSH
            ? ServerDefinition.hostSSHPlaceholderHost
            : host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portNum = isHostSSH
            ? (selectedPeerNode?.effectiveHostSSHPort ?? Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22)
            : (Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22)

        if isHostSSH {
            guard !trimmedUser.isEmpty else {
                return .failure(.message(String(localized: "请输入对端 Mac 的登录用户名（本机 SSH 隧道）。")))
            }
        } else {
            guard !trimmedHost.isEmpty, !trimmedUser.isEmpty else {
                return .failure(.message("请先填写主机地址与 SSH 用户名。"))
            }
        }
        guard (1...65535).contains(portNum) else {
            return .failure(.message("端口号应在 1–65535 之间。"))
        }

        let jumpPayload: MobileNativeSSHJumpPayload?
        do {
            jumpPayload = try selectedJumpChannel().map {
                MobileNativeSSHJumpPayload(endpoint: fleetStore.jumpEndpoint(for: $0))
            }
        } catch {
            return .failure(error)
        }

        var resolvedPeerNodeID: String?
        var peerRoute: String?
        if channelKind == "mesh_subnet" {
            let pid = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else {
                return .failure(.message("请先选择或填写用于内网穿透的组网节点 ID。"))
            }
            resolvedPeerNodeID = pid
        } else if isHostSSH {
            let pid = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else {
                return .failure(.message(String(localized: "请选择开放本机 SSH 的组网节点。")))
            }
            resolvedPeerNodeID = pid
            peerRoute = MeshPeerRouteMode.hostSSH.rawValue
        }

        let effectiveAuthMethod = overrideAuthMethod ?? (authMethod == .privateKey ? "privateKey" : "password")
        let effectivePassword = overridePassword ?? password
        let includePrivateKey = effectiveAuthMethod != "password"
        let serverID = (existing?.id ?? prefillID ?? UUID()).uuidString

        return .success(
            MobileNativeSSHConnectionPayload(
                serverId: serverID,
                host: trimmedHost,
                port: portNum,
                username: trimmedUser,
                authMethod: effectiveAuthMethod,
                password: effectivePassword,
                privateKeyPEM: includePrivateKey ? privateKeyPEM : nil,
                passphrase: includePrivateKey ? passphrase : nil,
                timeoutSeconds: min(existing?.connectionTimeoutSeconds ?? 15, 30),
                bypassTUN: false,
                peerNodeId: resolvedPeerNodeID,
                peerRoute: peerRoute,
                jump: jumpPayload
            )
        )
    }
}
