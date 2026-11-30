import AppKit
import Foundation
import ObjectiveC
import Observation
import SSHMonCore
import SSHMonSSHMac

enum JumpChannelProbeState: Equatable {
    case untested, probing
    case reachable(rttMs: Int, report: SSHConnectionProbeReport, testedAt: Date)
    case failed(summary: String, report: SSHConnectionProbeReport?, testedAt: Date)
    var isProbing: Bool { if case .probing = self { return true }; return false }
    var rttMilliseconds: Int? { if case .reachable(let ms, _, _) = self { return ms }; return nil }
}

@MainActor @Observable
final class JumpChannelProbeStore {
    var states: [UUID: JumpChannelProbeState] = [:]
    var identityMessage: String = ""
    @ObservationIgnored var tasks: [UUID: Task<Void, Never>] = [:]
}

struct ExtractableIdentityCandidate: Identifiable, Equatable {
    var id: String; var suggestedName: String; var username: String
    var authentication: AuthenticationMethod; var privateKeyPath: String
    var privateKeyBookmarkBase64: String?; var publicKey: String?; var fingerprint: String?
    var sourceServerIDs: [UUID]; var sourceJumpChannelIDs: [UUID]
    var totalBoundCount: Int { sourceServerIDs.count + sourceJumpChannelIDs.count }
}

@MainActor private var jumpProbeStoreAssocKey: UInt8 = 0

extension AppModel {
    var jumpProbeStore: JumpChannelProbeStore {
        if let existing = objc_getAssociatedObject(self, &jumpProbeStoreAssocKey) as? JumpChannelProbeStore { return existing }
        let created = JumpChannelProbeStore()
        objc_setAssociatedObject(self, &jumpProbeStoreAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }
    var identityBannerMessage: String {
        get { jumpProbeStore.identityMessage }
        set { jumpProbeStore.identityMessage = newValue }
    }
    func identity(for id: UUID?) -> SSHIdentityProfile? { id.flatMap { target in identities.first { $0.id == target } } }
    func identityUsageCounts(_ id: UUID) -> (servers: Int, jumpChannels: Int) {
        (servers.filter { $0.identityID == id }.count, jumpChannels.filter { $0.identityID == id }.count)
    }
    func boundServers(forIdentity id: UUID) -> [ServerDefinition] { servers.filter { $0.identityID == id } }
    func boundJumpChannels(forIdentity id: UUID) -> [SSHJumpChannel] { jumpChannels.filter { $0.identityID == id } }
    func boundServers(forJumpChannel id: UUID) -> [ServerDefinition] { servers.filter { $0.jumpChannelID == id } }

    func persistIdentities() {
        SSHIdentityRegistry.shared.replaceAll(identities)
        if !isDemo, let data = try? JSONEncoder().encode(identities) {
            defaults.set(data, forKey: SSHIdentityRegistry.userDefaultsKey)
        }
    }

    @discardableResult
    func saveIdentity(
        _ draft: SSHIdentityProfile, password: String? = nil, passphrase: String? = nil,
        privateKeyPEM: String? = nil, credentialStore: (any CredentialsStoring)? = nil
    ) throws -> SSHIdentityProfile {
        var prepared = draft.sanitized
        let trimmedPw = password?.trimmingCharacters(in: CharacterSet.newlines) ?? ""
        let trimmedPp = passphrase?.trimmingCharacters(in: CharacterSet.newlines) ?? ""
        let trimmedPEM = privateKeyPEM?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedPEM.isEmpty {
            prepared.privateKeyPath = SSHIdentityProfile.keychainPrivateKeyPath(for: prepared.id)
            prepared.privateKeyBookmarkBase64 = nil
        }
        if let error = prepared.validationMessage { throw SSHError.invalidConfiguration(error) }
        for (secret, label) in [(trimmedPw, "密码"), (trimmedPp, "私钥口令")] where !secret.isEmpty {
            guard secret.utf8.count <= 1_023, !secret.contains("\0"), !secret.contains("\n"), !secret.contains("\r") else {
                throw SSHError.invalidConfiguration("\(label)过长或包含不支持的控制字符。")
            }
        }
        let store: (any CredentialsStoring)? = isDemo ? nil : (credentialStore ?? CredentialsStore(allowInteraction: true))
        if !trimmedPEM.isEmpty { try store?.saveIdentityPrivateKey(trimmedPEM, for: prepared.id) }
        if prepared.authentication == .password {
            if !trimmedPw.isEmpty { try store?.saveIdentityPassword(trimmedPw, for: prepared.id); prepared.hasSavedPassword = true }
        } else {
            prepared.hasSavedPassword = false; try? store?.deleteIdentityPassword(for: prepared.id)
        }
        if prepared.authentication == .privateKey {
            if !trimmedPp.isEmpty { try store?.saveIdentityPassphrase(trimmedPp, for: prepared.id); prepared.hasSavedPassphrase = true }
            if prepared.publicKey == nil, !prepared.usesKeychainPrivateKey { prepared.publicKey = readLocalPublicKey(forPrivateKeyPath: prepared.privateKeyPath) }
        } else {
            prepared.hasSavedPassphrase = false; prepared.privateKeyPath = ""; prepared.privateKeyBookmarkBase64 = nil
            prepared.publicKey = nil; prepared.fingerprint = nil
            try? store?.deleteIdentityPrivateKey(for: prepared.id); try? store?.deleteIdentityPassphrase(for: prepared.id)
        }
        let now = Date()
        if let idx = identities.firstIndex(where: { $0.id == prepared.id }) {
            prepared.createdAt = identities[idx].createdAt; prepared.updatedAt = now; identities[idx] = prepared
        } else {
            prepared.createdAt = now; prepared.updatedAt = now; identities.append(prepared)
        }
        persistIdentities(); syncBoundTargets(with: prepared); notifyLowFrequencyStateChanged()
        return prepared
    }

    func clearIdentitySavedSecrets(_ profile: SSHIdentityProfile, credentialStore: (any CredentialsStoring)? = nil) {
        let store: (any CredentialsStoring)? = isDemo ? nil : (credentialStore ?? CredentialsStore(allowInteraction: true))
        try? store?.deleteIdentityPassword(for: profile.id); try? store?.deleteIdentityPassphrase(for: profile.id)
        if let idx = identities.firstIndex(where: { $0.id == profile.id }) {
            identities[idx].hasSavedPassword = false; identities[idx].hasSavedPassphrase = false
            identities[idx].updatedAt = Date(); persistIdentities()
        }
        identityBannerMessage = "已清除凭证「\(cleanLabel(profile.displayName))」保存在钥匙串中的密码与口令。"
        notifyLowFrequencyStateChanged()
    }

    func deleteIdentity(_ profile: SSHIdentityProfile, credentialStore: (any CredentialsStoring)? = nil) {
        let store: (any CredentialsStoring)? = isDemo ? nil : (credentialStore ?? CredentialsStore(allowInteraction: false))
        var touchedServers = false
        for idx in servers.indices where servers[idx].identityID == profile.id {
            servers[idx].identityID = nil
            if servers[idx].username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { servers[idx].username = profile.username }
            servers[idx].authentication = profile.authentication
            if profile.usesKeychainPrivateKey { servers[idx].privateKeyPath = "" }
            else if servers[idx].privateKeyPath.isEmpty { servers[idx].privateKeyPath = profile.privateKeyPath; servers[idx].privateKeyBookmarkBase64 = profile.privateKeyBookmarkBase64 }
            states[servers[idx].id]?.server = servers[idx]; touchedServers = true
        }
        var touchedJumps = false
        for idx in jumpChannels.indices where jumpChannels[idx].identityID == profile.id {
            jumpChannels[idx].identityID = nil
            if jumpChannels[idx].username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { jumpChannels[idx].username = profile.username }
            jumpChannels[idx].authentication = profile.sshAuthenticationMethod
            if profile.usesKeychainPrivateKey { jumpChannels[idx].identityFile = "" }
            else if jumpChannels[idx].identityFile.isEmpty { jumpChannels[idx].identityFile = profile.privateKeyPath; jumpChannels[idx].privateKeyBookmarkBase64 = profile.privateKeyBookmarkBase64 }
            touchedJumps = true
        }
        try? store?.deleteAllIdentitySecrets(for: profile.id)
        identities.removeAll { $0.id == profile.id }; SSHIdentityRegistry.shared.remove(id: profile.id); persistIdentities()
        if touchedServers { persist() }; if touchedJumps { persistJumpChannels() }
        identityBannerMessage = "已删除身份凭证「\(cleanLabel(profile.displayName))」。"
        notifyLowFrequencyStateChanged()
    }

    @discardableResult
    func createIdentityFromManualInput(
        name: String, username: String, authentication: AuthenticationMethod,
        privateKeyPath: String = "", privateKeyBookmarkBase64: String? = nil, publicKey: String? = nil, fingerprint: String? = nil,
        password: String? = nil, passphrase: String? = nil,
        existingKeychainServerID: UUID? = nil, existingKeychainJumpID: UUID? = nil, credentialStore: (any CredentialsStoring)? = nil
    ) throws -> SSHIdentityProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw SSHError.invalidConfiguration("已勾选同步保存到身份凭证库，请填写「凭证名称」。") }
        let newID = UUID()
        let store: (any CredentialsStoring)? = isDemo ? nil : (credentialStore ?? CredentialsStore(allowInteraction: true))
        var resolvedPEM: String?; var resolvedKeyPath = privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedPub = publicKey; var resolvedFP = fingerprint
        if authentication == .privateKey {
            if let sid = existingKeychainServerID ?? CredentialsStore.serverID(fromKeychainPrivateKeyPath: resolvedKeyPath) {
                resolvedPEM = try? store?.readSSHPrivateKey(for: sid)
                if let cached = cachedKeychainPublicKey(for: sid) { resolvedPub = resolvedPub ?? cached.publicKey; if !cached.fingerprint.isEmpty { resolvedFP = resolvedFP ?? cached.fingerprint } }
                resolvedKeyPath = SSHIdentityProfile.keychainPrivateKeyPath(for: newID)
            } else if let jid = existingKeychainJumpID ?? CredentialsStore.jumpChannelID(fromKeychainPrivateKeyPath: resolvedKeyPath) {
                resolvedPEM = try? store?.readJumpPrivateKey(for: jid)
                if let cached = cachedKeychainPublicKey(for: jid) { resolvedPub = resolvedPub ?? cached.publicKey; if !cached.fingerprint.isEmpty { resolvedFP = resolvedFP ?? cached.fingerprint } }
                resolvedKeyPath = SSHIdentityProfile.keychainPrivateKeyPath(for: newID)
            } else if resolvedPub == nil, !resolvedKeyPath.isEmpty { resolvedPub = readLocalPublicKey(forPrivateKeyPath: resolvedKeyPath) }
        }
        let draft = SSHIdentityProfile(id: newID, name: trimmedName, username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                                       authentication: authentication, privateKeyPath: authentication == .privateKey ? resolvedKeyPath : "",
                                       privateKeyBookmarkBase64: authentication == .privateKey ? privateKeyBookmarkBase64 : nil, publicKey: resolvedPub, fingerprint: resolvedFP)
        return try saveIdentity(draft, password: password, passphrase: passphrase, privateKeyPEM: resolvedPEM, credentialStore: store)
    }

    func generateEd25519KeyForIdentity(identityID: UUID, displayName: String = "") async throws -> GeneratedSSHKeyInfo {
        let shortID = String(identityID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let kcPath = SSHIdentityProfile.keychainPrivateKeyPath(for: identityID)
        if isDemo {
            return GeneratedSSHKeyInfo(publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDemoIdentityKey sshmon-id-\(shortID)",
                                       privateKeyPEM: "-----BEGIN OPENSSH PRIVATE KEY-----\nDEMO\n-----END OPENSSH PRIVATE KEY-----\n",
                                       privateKeyPath: kcPath, fingerprint: "SHA256:DemoIdentityFP\(shortID)", comment: "sshmon-id-\(shortID)")
        }
        let generated = try await generateRawEd25519KeyPair(tagSource: displayName, fallbackShortID: shortID)
        guard !generated.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHError.localPreparationFailed("生成的私钥内容为空，未能存入钥匙串。")
        }
        try CredentialsStore(allowInteraction: true).saveIdentityPrivateKey(generated.privateKeyPEM, for: identityID)
        return GeneratedSSHKeyInfo(publicKey: generated.publicKey, privateKeyPEM: generated.privateKeyPEM, privateKeyPath: kcPath, fingerprint: generated.fingerprint, comment: generated.comment)
    }

    func generateEd25519KeyForJumpChannel(channelID: UUID, displayName: String = "") async throws -> GeneratedSSHKeyInfo {
        let shortID = String(channelID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let kcPath = SSHJumpChannel.keychainPrivateKeyPath(for: channelID)
        if isDemo {
            return GeneratedSSHKeyInfo(publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDemoJumpKey sshmon-jump-\(shortID)",
                                       privateKeyPEM: "-----BEGIN OPENSSH PRIVATE KEY-----\nDEMO\n-----END OPENSSH PRIVATE KEY-----\n",
                                       privateKeyPath: kcPath, fingerprint: "SHA256:DemoJumpFP\(shortID)", comment: "sshmon-jump-\(shortID)")
        }
        let generated = try await generateRawEd25519KeyPair(tagSource: displayName, fallbackShortID: shortID)
        guard !generated.privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SSHError.localPreparationFailed("生成的私钥内容为空，未能存入钥匙串。")
        }
        try CredentialsStore(allowInteraction: true).saveJumpPrivateKey(generated.privateKeyPEM, for: channelID)
        cacheKeychainPublicKey(generated.publicKey, fingerprint: generated.fingerprint, for: channelID)
        return GeneratedSSHKeyInfo(publicKey: generated.publicKey, privateKeyPEM: generated.privateKeyPEM, privateKeyPath: kcPath, fingerprint: generated.fingerprint, comment: generated.comment)
    }

    func importLocalKeyFileForIdentity(url: URL, copyIntoKeychain: Bool, identityID: UUID) throws -> (privateKeyPath: String, bookmarkBase64: String?, privateKeyPEM: String?, publicKey: String?) {
        let started = url.startAccessingSecurityScopedResource(); defer { if started { url.stopAccessingSecurityScopedResource() } }
        let rawData = try Data(contentsOf: url)
        guard rawData.count <= 256 * 1024, let text = String(data: rawData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), text.contains("PRIVATE KEY") else {
            throw SSHError.invalidConfiguration("所选文件不是有效的 PEM / OpenSSH 私钥文件。")
        }
        let pub = (try? String(contentsOf: URL(fileURLWithPath: url.path + ".pub"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyPub = (pub?.isEmpty == false) ? pub : nil
        if copyIntoKeychain {
            if !isDemo { try CredentialsStore(allowInteraction: true).saveIdentityPrivateKey(text + "\n", for: identityID) }
            return (SSHIdentityProfile.keychainPrivateKeyPath(for: identityID), nil, text + "\n", nonEmptyPub)
        }
        return (url.path, try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: url), nil, nonEmptyPub)
    }

    func saveManualJumpChannelSecrets(for channel: SSHJumpChannel, password: String?, passphrase: String?, credentialStore: (any CredentialsStoring)? = nil) {
        guard !isDemo, channel.identityID == nil else { return }
        let store = credentialStore ?? CredentialsStore(allowInteraction: true)
        let config = channel.configuration(useSavedCredentials: true)
        if channel.authentication == .password, let pw = password?.trimmingCharacters(in: CharacterSet.newlines), !pw.isEmpty {
            try? store.saveConfigurationPassword(pw, for: config)
        }
        if channel.authentication == .privateKey, let pp = passphrase?.trimmingCharacters(in: CharacterSet.newlines), !pp.isEmpty {
            try? store.saveConfigurationPassphrase(pp, for: config)
        }
    }

    func extractableIdentityCandidates() -> [ExtractableIdentityCandidate] {
        struct BucketKey: Hashable { var auth: AuthenticationMethod; var username: String; var keyPath: String }
        var buckets: [BucketKey: ExtractableIdentityCandidate] = [:]
        for server in servers where server.identityID == nil && !(server.isPeerSelfHost && server.peerNodeID != nil) {
            let user = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let keyPath = server.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (server.authentication == .privateKey && !keyPath.isEmpty) || (server.authentication == .password && !user.isEmpty) else { continue }
            if identities.contains(where: { $0.authentication == server.authentication && $0.username == user && (server.authentication != .privateKey || $0.privateKeyPath == keyPath) }) { continue }
            let bKey = BucketKey(auth: server.authentication, username: user, keyPath: keyPath)
            if var ex = buckets[bKey] { ex.sourceServerIDs.append(server.id); buckets[bKey] = ex }
            else {
                let pubInfo = server.usesKeychainPrivateKey ? cachedKeychainPublicKey(for: server.id) : nil
                let keyLabel = server.usesKeychainPrivateKey ? cleanLabel(server.displayName) : URL(fileURLWithPath: NSString(string: keyPath).expandingTildeInPath).lastPathComponent
                let suggested = server.authentication == .privateKey ? (user.isEmpty ? "密钥 · \(keyLabel)" : "\(user) · \(keyLabel)") : "\(user) · \(cleanLabel(server.displayName))"
                buckets[bKey] = ExtractableIdentityCandidate(id: "\(server.authentication.rawValue):\(user):\(keyPath)", suggestedName: suggested, username: user,
                    authentication: server.authentication, privateKeyPath: keyPath, privateKeyBookmarkBase64: server.privateKeyBookmarkBase64,
                    publicKey: pubInfo?.publicKey ?? (keyPath.isEmpty ? nil : readLocalPublicKey(forPrivateKeyPath: keyPath)), fingerprint: pubInfo?.fingerprint, sourceServerIDs: [server.id], sourceJumpChannelIDs: [])
            }
        }
        for jump in jumpChannels where jump.identityID == nil {
            let user = jump.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let keyPath = jump.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
            let auth: AuthenticationMethod = jump.authentication == .password ? .password : (jump.authentication == .privateKey ? .privateKey : .agent)
            guard (auth == .privateKey && !keyPath.isEmpty) || (auth == .password && !user.isEmpty) else { continue }
            let bKey = BucketKey(auth: auth, username: user, keyPath: keyPath)
            if var ex = buckets[bKey] { ex.sourceJumpChannelIDs.append(jump.id); buckets[bKey] = ex }
            else {
                let suggested = auth == .privateKey ? "跳板密钥 · \(cleanLabel(jump.displayName))" : "跳板账号 · \(user)@\(cleanLabel(jump.displayName))"
                buckets[bKey] = ExtractableIdentityCandidate(id: "jump:\(auth.rawValue):\(user):\(keyPath)", suggestedName: suggested, username: user, authentication: auth,
                    privateKeyPath: keyPath, privateKeyBookmarkBase64: jump.privateKeyBookmarkBase64, publicKey: keyPath.isEmpty ? nil : readLocalPublicKey(forPrivateKeyPath: keyPath),
                    fingerprint: nil, sourceServerIDs: [], sourceJumpChannelIDs: [jump.id])
            }
        }
        return buckets.values.sorted { $0.totalBoundCount > $1.totalBoundCount }
    }

    @discardableResult
    func extractIdentitiesFromExistingHosts(credentialStore: (any CredentialsStoring)? = nil) -> Int {
        let candidates = extractableIdentityCandidates(); guard !candidates.isEmpty else { return 0 }
        let store: (any CredentialsStoring)? = isDemo ? nil : (credentialStore ?? CredentialsStore(allowInteraction: false))
        var createdCount = 0
        for c in candidates {
            guard let saved = try? createIdentityFromManualInput(
                name: c.suggestedName, username: c.username, authentication: c.authentication, privateKeyPath: c.privateKeyPath,
                privateKeyBookmarkBase64: c.privateKeyBookmarkBase64, publicKey: c.publicKey, fingerprint: c.fingerprint,
                existingKeychainServerID: c.sourceServerIDs.first, existingKeychainJumpID: c.sourceJumpChannelIDs.first, credentialStore: store
            ) else { continue }
            for sid in c.sourceServerIDs {
                if let idx = servers.firstIndex(where: { $0.id == sid }) {
                    servers[idx].identityID = saved.id; if saved.usesKeychainPrivateKey { servers[idx].privateKeyPath = saved.privateKeyPath }; states[sid]?.server = servers[idx]
                }
            }
            for jid in c.sourceJumpChannelIDs {
                if let idx = jumpChannels.firstIndex(where: { $0.id == jid }) {
                    jumpChannels[idx].identityID = saved.id; if saved.usesKeychainPrivateKey { jumpChannels[idx].identityFile = saved.privateKeyPath }
                }
            }
            createdCount += 1
        }
        if createdCount > 0 { persist(); persistJumpChannels(); identityBannerMessage = "已从现有连接归档 \(createdCount) 项可复用身份凭证。"; notifyLowFrequencyStateChanged() }
        return createdCount
    }

    func probeState(forJumpChannel id: UUID) -> JumpChannelProbeState { jumpProbeStore.states[id] ?? .untested }
    func cancelJumpChannelProbe(_ id: UUID) {
        jumpProbeStore.tasks[id]?.cancel(); jumpProbeStore.tasks[id] = nil
        if jumpProbeStore.states[id]?.isProbing == true { jumpProbeStore.states[id] = .untested }
    }

    @discardableResult
    func probeJumpChannel(_ channel: SSHJumpChannel, manualPassword: String? = nil, manualPassphrase: String? = nil, allowInteraction: Bool = true) async throws -> SSHConnectionProbeReport {
        var prepared = channel
        prepared.name = prepared.name.trimmingCharacters(in: .whitespacesAndNewlines)
        prepared.host = prepared.host.trimmingCharacters(in: .whitespacesAndNewlines)
        prepared.username = prepared.username.trimmingCharacters(in: .whitespacesAndNewlines)
        prepared.identityFile = prepared.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let linked = identity(for: prepared.identityID)
        if let message = prepared.validationMessage { throw SSHError.invalidConfiguration(message) }
        jumpProbeStore.states[prepared.id] = .probing
        if isDemo {
            try? await Task.sleep(for: .milliseconds(180))
            let effUser = prepared.username.isEmpty ? (linked?.username ?? "ops") : prepared.username
            let report = SSHConnectionProbeReport(
                ok: true, tcpConnectMs: 11, sshHandshakeMs: 19, totalMs: 38, serverVersion: "SSH-2.0-OpenSSH_9.6p1",
                hostKeyAlgorithm: "ssh-ed25519", hostKeyFingerprint: "SHA256:DemoJumpHostFingerprintEd25519",
                availableAuthMethods: ["publickey", "password"], authenticated: true, remoteSystemSummary: "Linux 6.8 x86_64",
                stages: [
                    SSHConnectionProbeStage(name: "tcp", label: "TCP 连接", status: "ok", durationMs: 11, detail: "\(prepared.host):\(prepared.port)"),
                    SSHConnectionProbeStage(name: "handshake", label: "SSH 握手", status: "ok", durationMs: 19, detail: "SSH-2.0-OpenSSH_9.6p1"),
                    SSHConnectionProbeStage(name: "auth", label: "跳板认证", status: "ok", durationMs: 8, detail: "用户 \(effUser) 认证通过")
                ]
            )
            jumpProbeStore.states[prepared.id] = .reachable(rttMs: report.totalMs, report: report, testedAt: Date())
            return report
        }
        if LocalNetworkPermissionService.isPrivateLANHost(prepared.host) { LocalNetworkPermissionService.shared.triggerAuthorizationIfNeeded() }
        var config = prepared.configuration(useSavedCredentials: manualPassword?.isEmpty ?? true, allowsInteraction: allowInteraction, timeout: 25, identity: linked)
        config.engineMode = .native; config.bypassTUN = services.options.sshBypassTUNEnabled
        if let pw = manualPassword, !pw.isEmpty { config.passwordOverride = pw }
        if let pp = manualPassphrase, !pp.isEmpty { config.passphraseOverride = pp }
        let scope = UUID(); let presenter = self.presenter; let store = CredentialsStore(allowInteraction: allowInteraction)
        let interaction: SSHInteraction? = allowInteraction ? { @Sendable req in await presenter.respond(to: req, hostID: scope) } : nil
        do {
            if !SSHInProcessCoreRegistry.shared.isAvailable { _ = await meshController.ensureDaemonRunningIfNeeded(silent: true) }
            let report: SSHConnectionProbeReport
            if let inProcess = try? InProcessSSHClient.current() {
                report = try await inProcess.testConnection(configuration: config, credentialStore: store, interaction: interaction, timeout: 25)
            } else {
                #if SSHMON_MAS
                throw InProcessSSHError.backendUnavailable
                #else
                let ready = await meshController.ensureDaemonRunningIfNeeded(silent: true)
                guard ready, !meshController.controlSocketPath.isEmpty else { throw SSHError.localPreparationFailed("内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。") }
                report = try await NativeSSHClient(socketPath: meshController.controlSocketPath).testConnection(configuration: config, credentialStore: store, interaction: interaction, timeout: 25)
                #endif
            }
            if report.ok || report.authenticated {
                jumpProbeStore.states[prepared.id] = .reachable(rttMs: max(1, report.tcpConnectMs > 0 ? report.tcpConnectMs : report.totalMs), report: report, testedAt: Date())
            } else {
                jumpProbeStore.states[prepared.id] = .failed(summary: SSHOutputSanitizer.clean(report.error.isEmpty ? "跳板机认证未通过" : report.error), report: report, testedAt: Date())
            }
            return report
        } catch {
            presenter.cancel(hostID: scope)
            let cleaned = SSHOutputSanitizer.clean(error.localizedDescription)
            jumpProbeStore.states[prepared.id] = .failed(summary: cleaned, report: nil, testedAt: Date())
            throw error
        }
    }

    func triggerBackgroundJumpProbe(_ channel: SSHJumpChannel, allowInteraction: Bool = true) {
        jumpProbeStore.tasks[channel.id]?.cancel()
        jumpProbeStore.tasks[channel.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.probeJumpChannel(channel, allowInteraction: allowInteraction); self.jumpProbeStore.tasks[channel.id] = nil
        }
    }
    func probeAllJumpChannels() { for channel in jumpChannels { triggerBackgroundJumpProbe(channel, allowInteraction: false) } }

    private func syncBoundTargets(with identity: SSHIdentityProfile) {
        var sChanged = false
        for idx in servers.indices where servers[idx].identityID == identity.id {
            servers[idx].authentication = identity.authentication; servers[idx].privateKeyPath = identity.privateKeyPath
            servers[idx].privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64; states[servers[idx].id]?.server = servers[idx]; sChanged = true
        }
        if sChanged { persist() }
        var jChanged = false
        for idx in jumpChannels.indices where jumpChannels[idx].identityID == identity.id {
            jumpChannels[idx].authentication = identity.sshAuthenticationMethod; jumpChannels[idx].identityFile = identity.privateKeyPath
            jumpChannels[idx].privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64; jChanged = true
        }
        if jChanged { persistJumpChannels() }
    }

    private func generateRawEd25519KeyPair(tagSource: String, fallbackShortID: String) async throws -> GeneratedSSHKeyInfo {
        if !SSHInProcessCoreRegistry.shared.isAvailable { _ = await meshController.ensureDaemonRunningIfNeeded(silent: true) }
        let safeTag = String(tagSource.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }.prefix(24))
        let comment = "sshmon-\(safeTag.isEmpty ? fallbackShortID : safeTag)"
        if let client = try? InProcessSSHClient.current() { return try await client.generateEd25519Key(comment: comment, savePath: "", overwrite: false) }
        #if SSHMON_MAS
        throw InProcessSSHError.backendUnavailable
        #else
        let ready = await meshController.ensureDaemonRunningIfNeeded(silent: true)
        guard ready, !meshController.controlSocketPath.isEmpty else { throw SSHError.localPreparationFailed("内建原生 SSH 引擎守护进程（sshmon-netd）尚未就绪。") }
        return try await NativeSSHClient(socketPath: meshController.controlSocketPath).generateEd25519Key(comment: comment, savePath: "", overwrite: false)
        #endif
    }

    func buildServerTopology(draft: ServerDefinition, report: SSHConnectionProbeReport?, isTesting: Bool, liveRTTMillis: Int? = nil) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        let bypassTUN = draft.peerNodeID == nil && draft.tunBypassPolicy.resolvesToBypass(globalEnabled: services.options.sshBypassTUNEnabled)
        let localSub = draft.peerNodeID != nil ? "Mesh 守护通道" : (bypassTUN ? "物理网卡 · 绕过 TUN" : (draft.usesSSHConfig ? "SSH Config 路由" : "系统默认路由"))
        let srvIdentity = identity(for: draft.identityID)
        let effUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (srvIdentity?.username ?? "") : draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAddr = rawHost.isEmpty ? "待填目标地址" : "\(effUser.isEmpty ? "" : effUser + "@")\(rawHost):\(draft.port)"
        let targetBadge = srvIdentity.map { "🔑 \($0.displayName)" } ?? draft.authentication.title
        let failedKind = report?.failedStageKind; let ok = report.map { $0.ok || $0.authenticated } ?? false

        if let jumpID = draft.jumpChannelID {
            let jump = jumpChannels.first { $0.id == jumpID }; let jIdentity = jump.flatMap { identity(for: $0.identityID) }
            let jUser = jump.map { $0.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (jIdentity?.username ?? "") : $0.username } ?? ""
            let jSub = jump.map { "\(jUser.isEmpty ? "" : jUser + "@")\($0.host):\($0.port)" } ?? "通道缺失"
            let jBadge = jIdentity.map { "🔑 \($0.displayName)" } ?? jump.map { $0.authentication == .password ? "账号密码" : ($0.authentication == .privateKey ? "SSH 密钥" : "SSH 代理") }
            let hop1Fail = failedKind == .tcp || jump == nil
            let jAuthFail = failedKind == .jumpAuth || (failedKind == .jump && report?.jumpAuthStage != nil)
            let hop2Fail = failedKind == .jumpForward || (failedKind == .jump && !jAuthFail)
            let tgtFail = failedKind == .handshake || failedKind == .hostKey || failedKind == .auth || failedKind == .probe
            let nodes = [
                TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: localSub, health: .active),
                TopologyHopNode(id: "jump", role: .jumpBastion, title: jump?.displayName ?? "未知跳板", subtitle: jSub, badge: jBadge,
                                health: (jump == nil || jAuthFail) ? .failed : (hop1Fail ? .unreachable : (report != nil ? .healthy : .active))),
                TopologyHopNode(id: "target", role: .targetServer, title: draft.name.isEmpty ? (rawHost.isEmpty ? "目标服务器" : rawHost) : draft.displayName, subtitle: targetAddr, badge: targetBadge,
                                health: (hop1Fail || jAuthFail || hop2Fail) ? .unreachable : (tgtFail ? .failed : ((ok || liveRTTMillis != nil) ? .healthy : .neutral)))
            ]
            let edges = [
                TopologyHopEdge(id: "e1", protocolLabel: "TCP", latencyMs: report.flatMap { $0.tcpConnectMs > 0 || !hop1Fail ? $0.tcpConnectMs : nil }, health: isTesting ? .probing : (hop1Fail ? .failed : (report != nil ? .healthy : .neutral))),
                TopologyHopEdge(id: "e2", protocolLabel: "SSH 隧道", latencyMs: (!hop1Fail && !jAuthFail && report != nil) ? (report!.jumpForwardDurationMs + report!.sshHandshakeMs) : liveRTTMillis, health: isTesting ? .probing : ((hop1Fail || jAuthFail) ? .unreachable : (hop2Fail ? .failed : (report != nil ? .healthy : .neutral))))
            ]
            return (nodes, edges)
        }
        if let peerID = draft.peerNodeID, !draft.isPeerSelfHost {
            let peer = meshController.peer(for: peerID); let online = peer?.node.online ?? false; let isDirect = peer?.linkType == .direct
            let peerRtt = (peer?.rttMillis ?? 0) > 0 ? Int(peer!.rttMillis) : nil
            let tcpFail = failedKind == .tcp; let tgtFail = failedKind != nil && !tcpFail
            let isHostSSH = draft.usesPeerHostSSH
            let remoteLoginLabel = AppLanguageStore.shared.tr("远程登录")
            let hostSSHSub = effUser.isEmpty ? "\(remoteLoginLabel) :\(draft.port)" : "\(effUser)@\(remoteLoginLabel) :\(draft.port)"
            let nodes = [
                TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: "QUIC 组网", health: .active),
                TopologyHopNode(id: "mesh", role: .meshGateway(online: online, isDirect: isDirect), title: peer?.node.displayName ?? peerID, subtitle: online ? (isHostSSH ? "本机 SSH 隧道在线" : "组网入口在线") : "节点当前离线", badge: isDirect ? "已直连" : (peer?.linkType == .relay ? "中继连通" : "未连接"), health: online ? (isDirect ? .healthy : .warning) : .warning),
                TopologyHopNode(id: "target", role: .targetServer, title: draft.name.isEmpty ? (isHostSSH ? "对端本机 SSH" : (rawHost.isEmpty ? "内网目标" : rawHost)) : draft.displayName, subtitle: isHostSSH ? hostSSHSub : targetAddr, badge: targetBadge, health: tcpFail ? .unreachable : (tgtFail ? .failed : (ok ? .healthy : .neutral)))
            ]
            let edges = [
                TopologyHopEdge(id: "e1", protocolLabel: isDirect ? "P2P" : "中继", latencyMs: peerRtt, health: !online ? .warning : (isDirect ? .healthy : .warning)),
                TopologyHopEdge(id: "e2", protocolLabel: isHostSSH ? "本机 SSH" : "子网转发", latencyMs: report?.tcpConnectMs ?? liveRTTMillis, health: isTesting ? .probing : (tcpFail ? .failed : (report != nil ? .healthy : .neutral)))
            ]
            return (nodes, edges)
        }
        let tcpFail = failedKind == .tcp; let tgtFail = failedKind != nil && !tcpFail
        let nodes = [
            TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: localSub, health: .active),
            TopologyHopNode(id: "target", role: .targetServer, title: draft.name.isEmpty ? (rawHost.isEmpty ? "目标服务器" : rawHost) : draft.displayName, subtitle: targetAddr, badge: targetBadge, health: tcpFail ? .unreachable : (tgtFail ? .failed : ((ok || liveRTTMillis != nil) ? .healthy : .neutral)))
        ]
        let edges = [TopologyHopEdge(id: "e1", protocolLabel: draft.isPeerSelfHost ? "QUIC" : "SSH", latencyMs: report?.totalMs ?? liveRTTMillis, health: isTesting ? .probing : (tcpFail ? .failed : ((ok || liveRTTMillis != nil) ? .healthy : .neutral)))]
        return (nodes, edges)
    }

    func buildJumpEditorTopology(draft: SSHJumpChannel, boundCount: Int, report: SSHConnectionProbeReport?, isTesting: Bool) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        let bypassTUN = services.options.sshBypassTUNEnabled; let linked = identity(for: draft.identityID)
        let rawHost = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let effUser = draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (linked?.username ?? "") : draft.username
        let jumpAddr = rawHost.isEmpty ? "待填写跳板地址" : "\(effUser.isEmpty ? "" : effUser + "@")\(rawHost):\(draft.port)"
        let badge = linked.map { "🔑 \($0.displayName)" } ?? (draft.authentication == .password ? "账号密码" : (draft.authentication == .privateKey ? "SSH 私钥" : "SSH 代理"))
        let ok = report.map { $0.ok || $0.authenticated } ?? false; let tcpFail = report?.failedStageKind == .tcp; let jumpFail = report != nil && !ok && !tcpFail
        let nodes = [
            TopologyHopNode(id: "local", role: .localMac, title: "本机 Mac", subtitle: bypassTUN ? "绕过 TUN" : "系统默认路由", health: .active),
            TopologyHopNode(id: "jump", role: .jumpBastion, title: draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (rawHost.isEmpty ? "跳板机" : rawHost) : draft.displayName, subtitle: jumpAddr, badge: badge, health: tcpFail ? .unreachable : (jumpFail ? .failed : (ok ? .healthy : .active))),
            TopologyHopNode(id: "downstream", role: .boundTargetsSummary(count: boundCount), title: boundCount > 0 ? "\(boundCount) 台内网主机" : "内网目标主机", subtitle: boundCount > 0 ? "复用此加密跳板隧道" : "保存后可在服务器中选用", health: ok ? .healthy : .neutral)
        ]
        let edges = [
            TopologyHopEdge(id: "e1", protocolLabel: "SSH", latencyMs: report.map { max(1, $0.totalMs) }, health: isTesting ? .probing : (tcpFail ? .failed : (ok ? .healthy : (jumpFail ? .warning : .neutral)))),
            TopologyHopEdge(id: "e2", protocolLabel: "TCP 转发", health: ok ? .healthy : .neutral)
        ]
        return (nodes, edges)
    }
}
