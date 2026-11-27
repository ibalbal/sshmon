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

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息与通道") {
                    TextField("显示名称（如 hk-prod-01）", text: $name)
                    Picker("连接通道", selection: $channelKind) {
                        Text("SSH 直连").tag("direct")
                        Text("SSH 跳板机").tag("jump")
                        Text("内网穿透（经组网）").tag("mesh_subnet")
                        Text("直连（免 SSHD）").tag("mesh_peer")
                    }
                }

                if channelKind == "jump" {
                    Section("跳板机") {
                        Picker("跳板通道", selection: $jumpID) {
                            Text("请选择…").tag(UUID?.none)
                            ForEach(fleetStore.jumpChannels) { j in
                                Text(j.displayName).tag(UUID?.some(j.id))
                            }
                        }
                    }
                }

                if channelKind == "mesh_subnet" || channelKind == "mesh_peer" {
                    Section("组网节点") {
                        if !authStore.daemonStatus.peers.isEmpty {
                            Picker("已知节点", selection: $peerNodeID) {
                                Text("请选择…").tag("")
                                ForEach(authStore.daemonStatus.peers, id: \.node.id) { p in
                                    Text(p.node.name.isEmpty ? p.node.hostname : p.node.name).tag(p.node.id)
                                }
                            }
                        }
                        TextField("组网节点 ID", text: $peerNodeID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if channelKind != "mesh_peer" {
                    Section("目标地址") {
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
                        serverLabel: name.isEmpty ? host : name,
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
            if srv.isPeerSelfHost { channelKind = "mesh_peer" }
            else if srv.jumpChannelID != nil { channelKind = "jump" }
            else if srv.peerNodeID != nil { channelKind = "mesh_subnet" }
            else { channelKind = "direct" }

            let sec = MobileKeychainStore.shared.readServerSecrets(serverID: srv.id)
            password = sec.password
            privateKeyPEM = sec.privateKeyPEM
            passphrase = sec.passphrase
        } else {
            name = prefillName
        }
    }

    private func save() {
        let id = existing?.id ?? prefillID ?? UUID()
        let portNum = Int(port) ?? 22
        let isPeerSelf = channelKind == "mesh_peer"

        if !isPeerSelf {
            guard !host.trimmingCharacters(in: .whitespaces).isEmpty,
                  !username.trimmingCharacters(in: .whitespaces).isEmpty else {
                errorText = "请填写主机地址与 SSH 用户名。"
                return
            }
        } else if peerNodeID.trimmingCharacters(in: .whitespaces).isEmpty {
            errorText = "请选择组网节点。"
            return
        }

        let def = ServerDefinition(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: host.trimmingCharacters(in: .whitespaces),
            port: portNum,
            username: username.trimmingCharacters(in: .whitespaces),
            authentication: authMethod,
            privateKeyPath: authMethod == .privateKey ? "keychain://inline" : "",
            usesSSHConfig: false,
            connectionTimeoutSeconds: existing?.connectionTimeoutSeconds ?? 30,
            jumpChannelID: channelKind == "jump" ? jumpID : nil,
            peerNodeID: (channelKind == "mesh_subnet" || isPeerSelf) ? peerNodeID.trimmingCharacters(in: .whitespaces) : nil,
            isPeerSelfHost: isPeerSelf,
            tunBypassPolicy: existing?.tunBypassPolicy ?? .inherit,
            sshEngineMode: existing?.sshEngineMode ?? .native,
            portForwards: existing?.portForwards ?? []
        )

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
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let portNum = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22

        guard !trimmedHost.isEmpty, !trimmedUser.isEmpty else {
            return .failure(.message("请先填写主机地址与 SSH 用户名。"))
        }
        guard (1...65535).contains(portNum) else {
            return .failure(.message("端口号应在 1–65535 之间。"))
        }

        var jumpPayload: MobileNativeSSHJumpPayload?
        if channelKind == "jump" {
            guard let jid = jumpID,
                  let jump = fleetStore.jumpChannels.first(where: { $0.id == jid }) else {
                return .failure(.message("请先选择一个已配置的跳板机通道。"))
            }
            let jSec = MobileKeychainStore.shared.readJumpSecrets(jumpID: jump.id)
            jumpPayload = MobileNativeSSHJumpPayload(
                host: jump.host,
                port: jump.port,
                username: jump.username,
                authMethod: jump.authentication.rawValue,
                password: jSec.password,
                privateKeyPEM: jSec.privateKeyPEM,
                passphrase: jSec.passphrase
            )
        }

        var resolvedPeerNodeID: String?
        if channelKind == "mesh_subnet" {
            let pid = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty else {
                return .failure(.message("请先选择或填写用于内网穿透的组网节点 ID。"))
            }
            resolvedPeerNodeID = pid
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
                jump: jumpPayload
            )
        )
    }
}
