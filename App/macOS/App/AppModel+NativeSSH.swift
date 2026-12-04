import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Built-in Native SSH Engine Operations

    private enum ResolvedNativeSSHClient {
        case inProcess(InProcessSSHClient)
        case daemon(NativeSSHClient)
    }

    func portForwardStatuses(for serverID: UUID) -> [SSHPortForwardStatus] {
        portForwardStatusesByServer[serverID] ?? []
    }

    func testServerConnection(
        draft: ServerDefinition,
        password: String? = nil
    ) async throws -> SSHConnectionProbeReport {
        let prepared = sanitizedDraft(draft)
        if prepared.isPeerSelfHost && prepared.peerNodeID != nil {
            throw SSHError.invalidConfiguration("组网本机直连模式使用 QUIC 通道，无需 SSH 握手诊断。")
        }
        if let message = prepared.validationMessage {
            throw SSHError.invalidConfiguration(message)
        }
        if prepared.username.isEmpty {
            throw SSHError.invalidConfiguration("连接诊断需要填写登录账号（内建引擎不读取 ~/.ssh/config 别名）。")
        }
        if isDemo {
            return makeDemoProbeReport(for: prepared)
        }
        if prepared.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(prepared.host) {
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        let backend = try await resolveNativeSSHBackend()
        let allowSaved = (password?.isEmpty ?? true) && (states[prepared.id]?.useSavedCredentials ?? true)
        var configuration = await makeNativeSSHConfiguration(
            for: prepared, password: password, useSavedCredentials: allowSaved, allowsInteraction: true
        )
        configuration.engineMode = .native
        let credentialStore = CredentialsStore(allowInteraction: true)
        let presenter = self.presenter; let hostID = prepared.id
        let timeout = TimeInterval(max(15, prepared.connectionTimeoutSeconds))
        let interaction: SSHInteraction = { request in await presenter.respond(to: request, hostID: hostID) }
        switch backend {
        case .inProcess(let client):
            return try await client.testConnection(configuration: configuration, credentialStore: credentialStore, interaction: interaction, timeout: timeout)
        case .daemon(let client):
            return try await client.testConnection(configuration: configuration, credentialStore: credentialStore, interaction: interaction, timeout: timeout)
        }
    }

    func generateEd25519SSHKey(for draft: ServerDefinition) async throws -> GeneratedSSHKeyInfo {
        try await generateEd25519SSHKey(for: draft.id, displayName: draft.displayName)
    }

    func generateEd25519SSHKey(for serverID: UUID, displayName: String = "") async throws -> GeneratedSSHKeyInfo {
        let shortID = String(serverID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let keychainPath = ServerDefinition.keychainPrivateKeyPath(for: serverID)
        if isDemo {
            return GeneratedSSHKeyInfo(
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDemoKeyPreviewNotForProductionUseOnly sshmon-\(shortID)",
                privateKeyPEM: "", privateKeyPath: keychainPath, publicKeyPath: "",
                fingerprint: "SHA256:DemoPreviewFingerprintEd25519Key0123456", comment: "sshmon-\(shortID)"
            )
        }
        let backend = try await resolveNativeSSHBackend()
        let rawHost = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTag = String(rawHost.unicodeScalars.filter { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }.prefix(24))
        let comment = "sshmon-\(safeTag.isEmpty ? shortID : safeTag)"
        let generated: GeneratedSSHKeyInfo
        switch backend {
        case .inProcess(let client): generated = try await client.generateEd25519Key(comment: comment, savePath: "", overwrite: false)
        case .daemon(let client): generated = try await client.generateEd25519Key(comment: comment, savePath: "", overwrite: false)
        }
        guard !generated.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHError.localPreparationFailed("生成的私钥内容为空，未能存入钥匙串。")
        }
        try CredentialsStore(allowInteraction: true).saveSSHPrivateKey(generated.privateKeyPEM, for: serverID)
        cacheKeychainPublicKey(generated.publicKey, fingerprint: generated.fingerprint, for: serverID)
        return GeneratedSSHKeyInfo(
            publicKey: generated.publicKey, privateKeyPEM: generated.privateKeyPEM, privateKeyPath: keychainPath,
            publicKeyPath: "", fingerprint: generated.fingerprint, comment: generated.comment
        )
    }

    func generateSecureEnclaveSSHKey(for serverID: UUID, displayName: String = "") throws -> GeneratedSSHKeyInfo {
        let shortID = String(serverID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let seURI = ServerDefinition.secureEnclavePrivateKeyPath(for: serverID)
        if isDemo {
            return GeneratedSSHKeyInfo(
                publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCE= sshmon-se-\(shortID)",
                privateKeyPEM: "",
                privateKeyPath: seURI,
                fingerprint: "SHA256:DemoSecureEnclaveP256Key\(shortID)",
                comment: "sshmon-se-\(shortID)"
            )
        }
        let rawHost = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTag = String(rawHost.unicodeScalars.filter {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0)
        }.prefix(24))
        let comment = "sshmon-se-\(safeTag.isEmpty ? shortID : safeTag)"
        let generated = try SecureEnclaveKeyManager.shared.generateKey(
            keyURI: seURI,
            comment: comment,
            credentialStore: CredentialsStore(allowInteraction: true)
        ).generatedKeyInfo
        cacheKeychainPublicKey(generated.publicKey, fingerprint: generated.fingerprint, for: serverID)
        return generated
    }

    func exportSSHKeyToDisk(
        content: String,
        suggestedFilename: String,
        onComplete: ((Result<URL, Error>) -> Void)? = nil
    ) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let payload = trimmed + "\n"
        let panel = NSSavePanel()
        panel.title = suggestedFilename.hasSuffix(".pub") ? "导出 SSH 公钥" : "导出 SSH 私钥"
        panel.nameFieldStringValue = suggestedFilename
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.directoryURL = defaultSSHDirectoryURL()
        panel.presentNonBlocking { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Data(payload.utf8).write(to: url, options: .atomic)
                let perms = suggestedFilename.hasSuffix(".pub") ? 0o644 : 0o600
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
                onComplete?(.success(url))
            } catch {
                onComplete?(.failure(error))
            }
        }
    }

    func deploySSHPublicKey(
        draft: ServerDefinition,
        publicKey: String,
        password: String? = nil
    ) async throws -> SSHPublicKeyDeployResult {
        let trimmedKey = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw SSHError.invalidConfiguration("请先生成或选择包含 .pub 公钥的 SSH 密钥。")
        }
        let prepared = sanitizedDraft(draft)
        if prepared.isPeerSelfHost && prepared.peerNodeID != nil {
            throw SSHError.invalidConfiguration("组网本机直连模式无需部署 SSH 公钥。")
        }
        guard !prepared.host.isEmpty else {
            throw SSHError.invalidConfiguration("请先填写服务器地址后再部署公钥。")
        }
        guard !prepared.username.isEmpty else {
            throw SSHError.invalidConfiguration("请先填写登录账号后再部署公钥。")
        }
        if isDemo {
            return SSHPublicKeyDeployResult(
                ok: true,
                alreadyInstalled: false,
                fingerprint: "SHA256:DemoPreviewFingerprintEd25519Key0123456",
                message: "演示模式：已模拟将公钥追加至 ~/.ssh/authorized_keys"
            )
        }
        if prepared.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(prepared.host) {
            LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
        }
        let backend = try await resolveNativeSSHBackend()
        let hasPassword = !(password?.isEmpty ?? true)
        var deployDraft = prepared
        if hasPassword {
            deployDraft.authentication = .password
        } else if deployDraft.authentication == .privateKey {
            deployDraft.authentication = .agent
        }
        let allowSaved = !hasPassword && (states[prepared.id]?.useSavedCredentials ?? true)
        var configuration = await makeNativeSSHConfiguration(
            for: deployDraft,
            password: password,
            useSavedCredentials: allowSaved,
            allowsInteraction: true
        )
        configuration.engineMode = .native
        let credentialStore = CredentialsStore(allowInteraction: true)
        let presenter = self.presenter
        let hostID = prepared.id
        let timeout = TimeInterval(max(20, prepared.connectionTimeoutSeconds))
        switch backend {
        case .inProcess(let client):
            return try await client.deployPublicKey(
                configuration: configuration,
                publicKey: trimmedKey,
                credentialStore: credentialStore,
                interaction: { request in await presenter.respond(to: request, hostID: hostID) },
                timeout: timeout
            )
        case .daemon(let client):
            return try await client.deployPublicKey(
                configuration: configuration,
                publicKey: trimmedKey,
                credentialStore: credentialStore,
                interaction: { request in await presenter.respond(to: request, hostID: hostID) },
                timeout: timeout
            )
        }
    }

    @discardableResult
    func syncPortForwards(for server: ServerDefinition) async throws -> [SSHPortForwardStatus] {
        let prepared = sanitizedDraft(server)
        if isDemo {
            let demoStatuses = prepared.portForwards.map { rule in
                let invalid = rule.validationMessage
                let state: SSHPortForwardState = invalid != nil ? .error : (rule.enabled ? .active : .stopped)
                return SSHPortForwardStatus(
                    ruleId: rule.id.uuidString,
                    state: state,
                    boundAddress: "\(rule.bindHost):\(rule.bindPort)",
                    activeConnections: rule.enabled && invalid == nil ? 1 : 0,
                    error: invalid ?? ""
                )
            }
            portForwardStatusesByServer[prepared.id] = demoStatuses
            return demoStatuses
        }
        let backend = try await resolveNativeSSHBackend()
        let enabledValidRules = prepared.portForwards.filter { $0.enabled && $0.validationMessage == nil }
        let configuration: SSHConnectionConfiguration?
        if enabledValidRules.isEmpty {
            configuration = nil
        } else {
            if let message = prepared.validationMessage {
                throw SSHError.invalidConfiguration(message)
            }
            if prepared.peerNodeID != nil || LocalNetworkPermissionService.isPrivateLANHost(prepared.host) {
                LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded()
            }
            var built = await makeNativeSSHConfiguration(
                for: prepared,
                password: nil,
                useSavedCredentials: states[prepared.id]?.useSavedCredentials ?? true,
                allowsInteraction: true
            )
            built.engineMode = .native
            configuration = built
        }
        let credentialStore = CredentialsStore(allowInteraction: true)
        let presenter = self.presenter
        let hostID = prepared.id
        let timeout = TimeInterval(max(20, prepared.connectionTimeoutSeconds))
        let statuses: [SSHPortForwardStatus]
        switch backend {
        case .inProcess(let client):
            statuses = try await client.syncPortForwards(
                serverID: prepared.id.uuidString,
                configuration: configuration,
                rules: prepared.portForwards,
                credentialStore: credentialStore,
                interaction: { request in await presenter.respond(to: request, hostID: hostID) },
                timeout: timeout
            )
        case .daemon(let client):
            statuses = try await client.syncPortForwards(
                serverID: prepared.id.uuidString,
                configuration: configuration,
                rules: prepared.portForwards,
                credentialStore: credentialStore,
                interaction: { request in await presenter.respond(to: request, hostID: hostID) },
                timeout: timeout
            )
        }
        portForwardStatusesByServer[prepared.id] = statuses
        return statuses
    }

    func refreshPortForwardStatuses(for serverID: UUID) async {
        guard !isDemo, !isShuttingDown else { return }
        #if !SSHMON_MAS
        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
        #endif
        if let client = try? InProcessSSHClient.currentClientSSH() {
            if let statuses = try? await client.listPortForwards(serverID: serverID.uuidString) {
                portForwardStatusesByServer[serverID] = statuses
            }
            return
        }
        #if !SSHMON_MAS
        let ready = await meshController.ensureDaemonRunningIfNeeded(silent: true)
        guard ready, !meshController.controlSocketPath.isEmpty else { return }
        let client = NativeSSHClient(socketPath: meshController.controlSocketPath)
        if let statuses = try? await client.listPortForwards(serverID: serverID.uuidString) {
            portForwardStatusesByServer[serverID] = statuses
        }
        #endif
    }

    func disconnectNativeSSH(serverID: UUID) async {
        portForwardStatusesByServer.removeValue(forKey: serverID)
        guard !isDemo else { return }
        #if !SSHMON_MAS
        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
        #endif
        if let client = try? InProcessSSHClient.currentClientSSH() {
            try? await client.disconnect(serverID: serverID.uuidString)
            return
        }
        #if !SSHMON_MAS
        let socketPath = meshController.controlSocketPath
        guard !socketPath.isEmpty else { return }
        let client = NativeSSHClient(socketPath: socketPath)
        try? await client.disconnect(serverID: serverID.uuidString)
        #endif
    }

    func readLocalPublicKey(forPrivateKeyPath privateKeyPath: String) -> String? {
        let trimmed = privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if SecureEnclaveKeyManager.isSecureEnclaveURI(trimmed) {
            return SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: trimmed,
                credentialStore: isDemo ? nil : CredentialsStore(allowInteraction: false)
            )
        }
        if let serverID = CredentialsStore.serverID(fromKeychainPrivateKeyPath: trimmed) {
            return cachedKeychainPublicKey(for: serverID)?.publicKey
        }
        if let jumpID = CredentialsStore.jumpChannelID(fromKeychainPrivateKeyPath: trimmed) {
            return cachedKeychainPublicKey(for: jumpID)?.publicKey
        }
        if let identityID = CredentialsStore.identityID(fromKeychainPrivateKeyPath: trimmed) {
            return identity(for: identityID)?.publicKey
        }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let pubPath = expanded.hasSuffix(".pub") ? expanded : expanded + ".pub"
        guard let raw = try? String(contentsOfFile: pubPath, encoding: .utf8) else { return nil }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    func cacheKeychainPublicKey(_ publicKey: String, fingerprint: String, for serverID: UUID) {
        guard !isDemo else { return }
        let id = serverID.uuidString.lowercased()
        let cleanedPub = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedPub.isEmpty {
            defaults.set(cleanedPub, forKey: "ssh.keyvault.pub.\(id)")
        }
        let cleanedFP = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedFP.isEmpty {
            defaults.set(cleanedFP, forKey: "ssh.keyvault.fp.\(id)")
        }
    }

    func cachedKeychainPublicKey(for serverID: UUID) -> (publicKey: String, fingerprint: String)? {
        guard !isDemo else { return nil }
        let id = serverID.uuidString.lowercased()
        guard let pub = defaults.string(forKey: "ssh.keyvault.pub.\(id)"), !pub.isEmpty else { return nil }
        let fp = defaults.string(forKey: "ssh.keyvault.fp.\(id)") ?? ""
        return (pub, fp)
    }

    func clearCachedKeychainPublicKey(for serverID: UUID) {
        guard !isDemo else { return }
        let id = serverID.uuidString.lowercased()
        defaults.removeObject(forKey: "ssh.keyvault.pub.\(id)")
        defaults.removeObject(forKey: "ssh.keyvault.fp.\(id)")
    }

    func resolveJumpChain(for draft: ServerDefinition) -> [SSHJumpChannel] {
        SSHJumpChannelRegistry.shared.replaceAll(jumpChannels)
        guard let leafID = draft.jumpChannelID else { return [] }
        if let chain = try? SSHJumpChannel.resolveChain(leafID: leafID, channels: jumpChannels) {
            return chain
        }
        return jumpChannel(for: draft).map { [$0] } ?? []
    }

    // MARK: - Private Helpers

    private func resolveNativeSSHBackend() async throws -> ResolvedNativeSSHClient {
        #if !SSHMON_MAS
        _ = MacInProcessCoreBridge.bootstrapDirectClientSSHIfNeeded()
        #else
        if !SSHInProcessCoreRegistry.shared.isAvailable {
            _ = await meshController.ensureDaemonRunningIfNeeded(silent: true)
        }
        #endif
        if let client = try? InProcessSSHClient.currentClientSSH() {
            return .inProcess(client)
        }
        #if SSHMON_MAS
        throw InProcessSSHError.backendUnavailable
        #else
        let ready = await meshController.ensureDaemonRunningIfNeeded(silent: true)
        let socketPath = meshController.controlSocketPath
        guard ready, !socketPath.isEmpty else {
            throw SSHError.localPreparationFailed("内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。")
        }
        return .daemon(NativeSSHClient(socketPath: socketPath))
        #endif
    }

    private func sanitizedDraft(_ draft: ServerDefinition) -> ServerDefinition {
        var value = draft
        value.host = value.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.usesPeerHostSSH && value.jumpChannelID == nil && value.host.isEmpty {
            value.host = ServerDefinition.hostSSHPlaceholderHost
        }
        value.username = value.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.privateKeyPath = value.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    private func makeNativeSSHConfiguration(
        for draft: ServerDefinition,
        password: String?,
        useSavedCredentials: Bool,
        allowsInteraction: Bool
    ) async -> SSHConnectionConfiguration {
        let bypassTUN = draft.peerNodeID == nil
            && draft.tunBypassPolicy.resolvesToBypass(globalEnabled: services.options.sshBypassTUNEnabled)
        let fullInProcess = SSHInProcessCoreRegistry.shared.isAvailable
        let clientInProcess = SSHInProcessCoreRegistry.shared.isClientSSHAvailable
        if !fullInProcess && draft.peerNodeID != nil {
            _ = await meshController.ensureDaemonRunningIfNeeded(silent: true)
        }
        let chain = resolveJumpChain(for: draft)
        let meshSocket: String? = fullInProcess
            ? nil
            : ((draft.peerNodeID != nil || !clientInProcess) ? meshController.controlSocketPath : nil)
        var configuration = draft.sshConfiguration(
            useSavedCredentials: useSavedCredentials,
            allowsAuthenticationInteraction: allowsInteraction,
            jumpHost: chain.last,
            jumpChain: chain,
            netdURL: clientInProcess ? nil : SSHAppSupport.netdURL(),
            meshControlSocket: meshSocket,
            bypassTUN: bypassTUN
        )
        configuration.jumpUsesSavedCredentials = useSavedCredentials
        if let password, !password.isEmpty {
            configuration.passwordOverride = password
        }
        return configuration
    }

    private func makeDemoProbeReport(for draft: ServerDefinition) -> SSHConnectionProbeReport {
        let target = "\(draft.host):\(draft.port)"
        let hasJump = draft.jumpChannelID != nil
        let jumpStage = hasJump
            ? SSHConnectionProbeStage(name: "jump", label: "跳板机隧道", status: "ok", durationMs: 14, detail: "经跳板建立至 \(target) 的隧道")
            : SSHConnectionProbeStage(name: "jump", label: "跳板机隧道", status: "skipped", durationMs: 0, detail: "未配置跳板机")
        return SSHConnectionProbeReport(
            ok: true, tcpConnectMs: 9, jumpConnectMs: hasJump ? 14 : 0, sshHandshakeMs: 26,
            totalMs: hasJump ? 74 : 58, serverVersion: "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13",
            hostKeyAlgorithm: "ssh-ed25519", hostKeyFingerprint: "SHA256:DemoServerHostKeyFingerprintEd25519xyz0",
            availableAuthMethods: ["publickey", "keyboard-interactive"], authenticated: true,
            remoteSystemSummary: "Linux 6.8.0-49-generic x86_64",
            stages: [
                SSHConnectionProbeStage(name: "tcp", label: "TCP 连接", status: "ok", durationMs: 9, detail: "已连接到 \(target)"),
                jumpStage,
                SSHConnectionProbeStage(name: "handshake", label: "SSH 握手", status: "ok", durationMs: 26, detail: "SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13"),
                SSHConnectionProbeStage(name: "hostKey", label: "主机指纹校验", status: "ok", durationMs: 2, detail: "ssh-ed25519 SHA256:DemoServerHostKeyFingerprintEd25519xyz0"),
                SSHConnectionProbeStage(name: "auth", label: "身份认证", status: "ok", durationMs: 12, detail: "用户 \(draft.username) 认证通过 (publickey, keyboard-interactive)"),
                SSHConnectionProbeStage(name: "probe", label: "远端系统探测", status: "ok", durationMs: 9, detail: "Linux 6.8.0-49-generic x86_64")
            ]
        )
    }
}
