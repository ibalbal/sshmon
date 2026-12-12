import AppKit
import Foundation
import ObjectiveC
import Observation
import SSHMonCore
import SSHMonSSHMac

enum JumpChannelProbeState: Equatable {
    case untested, probing
    case reachable(rttMs: Int?, report: AirTTYProbeReport, testedAt: Date)
    case failed(summary: String, report: AirTTYProbeReport?, testedAt: Date)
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
            if !trimmedPp.isEmpty && !prepared.usesSecureEnclavePrivateKey {
                try store?.saveIdentityPassphrase(trimmedPp, for: prepared.id)
                prepared.hasSavedPassphrase = true
            }
            if prepared.publicKey == nil, !prepared.usesKeychainPrivateKey {
                prepared.publicKey = readLocalPublicKey(forPrivateKeyPath: prepared.privateKeyPath)
            }
        } else {
            prepared.hasSavedPassphrase = false; prepared.privateKeyPath = ""; prepared.privateKeyBookmarkBase64 = nil
            prepared.certificatePath = nil; prepared.certificateBookmarkBase64 = nil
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
            if profile.usesKeychainPrivateKey || profile.usesSecureEnclavePrivateKey { servers[idx].privateKeyPath = "" }
            else if servers[idx].privateKeyPath.isEmpty { servers[idx].privateKeyPath = profile.privateKeyPath; servers[idx].privateKeyBookmarkBase64 = profile.privateKeyBookmarkBase64 }
            if servers[idx].certificatePath == nil { servers[idx].certificatePath = profile.certificatePath; servers[idx].certificateBookmarkBase64 = profile.certificateBookmarkBase64 }
            if servers[idx].identityAgent == nil { servers[idx].identityAgent = profile.identityAgent }
            states[servers[idx].id]?.server = servers[idx]; touchedServers = true
        }
        var touchedJumps = false
        for idx in jumpChannels.indices where jumpChannels[idx].identityID == profile.id {
            jumpChannels[idx].identityID = nil
            if jumpChannels[idx].username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { jumpChannels[idx].username = profile.username }
            jumpChannels[idx].authentication = profile.sshAuthenticationMethod
            if profile.usesKeychainPrivateKey || profile.usesSecureEnclavePrivateKey { jumpChannels[idx].identityFile = "" }
            else if jumpChannels[idx].identityFile.isEmpty { jumpChannels[idx].identityFile = profile.privateKeyPath; jumpChannels[idx].privateKeyBookmarkBase64 = profile.privateKeyBookmarkBase64 }
            if jumpChannels[idx].certificatePath == nil { jumpChannels[idx].certificatePath = profile.certificatePath; jumpChannels[idx].certificateBookmarkBase64 = profile.certificateBookmarkBase64 }
            if jumpChannels[idx].identityAgent == nil { jumpChannels[idx].identityAgent = profile.identityAgent }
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

    func generateEd25519KeyForIdentity(identityID: UUID, displayName: String = "") async throws -> AirTTYGeneratedKeyPair {
        var key = try await generateRawEd25519KeyPair(displayName: displayName, ownerID: identityID)
        if !isDemo {
            try CredentialsStore(allowInteraction: true).saveIdentityPrivateKey(key.privateKeyPEM, for: identityID)
        }
        key.privateKeyPath = SSHIdentityProfile.keychainPrivateKeyPath(for: identityID)
        return key
    }

    func generateEd25519KeyForJumpChannel(channelID: UUID, displayName: String = "") async throws -> AirTTYGeneratedKeyPair {
        var key = try await generateRawEd25519KeyPair(displayName: displayName, ownerID: channelID)
        if !isDemo {
            try CredentialsStore(allowInteraction: true).saveJumpPrivateKey(key.privateKeyPEM, for: channelID)
            cacheKeychainPublicKey(key.publicKey, fingerprint: key.fingerprint, for: channelID)
        }
        key.privateKeyPath = SSHJumpChannel.keychainPrivateKeyPath(for: channelID)
        return key
    }

    func generateSecureEnclaveKeyForIdentity(identityID: UUID, displayName: String = "") throws -> AirTTYGeneratedKeyPair {
        let shortID = String(identityID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let seURI = SSHIdentityProfile.secureEnclavePrivateKeyPath(for: identityID)
        if isDemo {
            return AirTTYGeneratedKeyPair(publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCE= sshmon-se-id-\(shortID)",
                                       privateKeyPEM: "", privateKeyPath: seURI, publicKeyPath: "", fingerprint: "SHA256:DemoSEIdentityFP\(shortID)", comment: "sshmon-se-id-\(shortID)")
        }
        let safeTag = String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }.prefix(24))
        return try SecureEnclaveKeyManager.shared.generateKey(keyURI: seURI, comment: "sshmon-\(safeTag.isEmpty ? shortID : safeTag)", credentialStore: CredentialsStore(allowInteraction: true)).generatedKeyInfo.connectionKeyPair
    }

    func generateSecureEnclaveKeyForJumpChannel(channelID: UUID, displayName: String = "") throws -> AirTTYGeneratedKeyPair {
        let shortID = String(channelID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let seURI = SSHJumpChannel.secureEnclavePrivateKeyPath(for: channelID)
        if isDemo {
            return AirTTYGeneratedKeyPair(publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCE= sshmon-se-jump-\(shortID)",
                                       privateKeyPEM: "", privateKeyPath: seURI, publicKeyPath: "", fingerprint: "SHA256:DemoSEJumpFP\(shortID)", comment: "sshmon-se-jump-\(shortID)")
        }
        let safeTag = String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }.prefix(24))
        let generated = try SecureEnclaveKeyManager.shared.generateKey(keyURI: seURI, comment: "sshmon-\(safeTag.isEmpty ? shortID : safeTag)", credentialStore: CredentialsStore(allowInteraction: true)).generatedKeyInfo.connectionKeyPair
        cacheKeychainPublicKey(generated.publicKey, fingerprint: generated.fingerprint, for: channelID)
        return generated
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

    func saveManualJumpChannelSecrets(for channel: SSHJumpChannel, password: String?, passphrase: String?) throws {
        guard !isDemo else { return }
        let store = AirTTYCredentials.store
        let reference = AirTTYCredentialRef.jump(channel.id)
        if let saved = jumpChannels.first(where: { $0.id == channel.id }),
           !saved.hasSameAuthenticationTarget(as: channel)
            || saved.identityFile != channel.identityFile
            || saved.privateKeyBookmarkBase64 != channel.privateKeyBookmarkBase64 {
            try store.deleteSavedCredentials(for: reference)
        }
        guard channel.identityID == nil else { return }
        if channel.authentication == .privateKey, let passphrase, !passphrase.isEmpty {
            try store.save(passphrase: passphrase, for: reference)
        }
        if channel.authentication == .password, let password, !password.isEmpty {
            try store.save(password: password, for: reference)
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
    func probeJumpChannel(_ channel: SSHJumpChannel, manualPassword: String? = nil, manualPassphrase: String? = nil, allowInteraction: Bool = true) async throws -> AirTTYProbeReport {
        let id = channel.id
        jumpProbeStore.states[id] = .probing
        do {
            let saved = jumpChannels.first { $0.id == id }
            let matchesSavedTarget = saved?.hasSameAuthenticationTarget(as: channel) == true
            var configuration = try jumpMaintenanceConfiguration(
                for: channel, useSavedCredentials: matchesSavedTarget && (manualPassword?.isEmpty ?? true),
                interactive: allowInteraction
            )
            if !matchesSavedTarget { configuration.credentialRef = nil }
            configuration.passwordOverride = manualPassword
            configuration.passphraseOverride = manualPassphrase
            requestConnectionNetworkAccess(for: configuration)
            let target = try configuration.connectionTarget()
            let report = try await requireConnectionService().maintenance.test(
                target, requestContext: .init(source: allowInteraction ? .foreground : .background)
            )
            try Task.checkCancellation()
            if report.ok || report.authenticated {
                let rtt = report.tcpConnectMs > 0 ? report.tcpConnectMs : report.totalMs
                jumpProbeStore.states[id] = .reachable(rttMs: rtt >= 0 ? Int(rtt) : nil, report: report, testedAt: Date())
            } else {
                let summary = report.error.isEmpty ? "跳板机认证未通过" : report.error
                jumpProbeStore.states[id] = .failed(summary: SSHOutputSanitizer.clean(summary), report: report, testedAt: Date())
            }
            return report
        } catch {
            if !Task.isCancelled {
                if allowInteraction, let error = error as? AirTTYConnError {
                    AirTTYConnectionPresentation.shared.reportOpenFailure(error, host: channel.host, username: channel.username)
                }
                let cleaned = SSHOutputSanitizer.clean(error.localizedDescription)
                jumpProbeStore.states[id] = .failed(summary: cleaned, report: nil, testedAt: Date())
            }
            throw error
        }
    }

    func jumpMaintenanceConfiguration(
        for channel: SSHJumpChannel,
        useSavedCredentials: Bool,
        interactive: Bool
    ) throws -> SSHConnectionConfiguration {
        var draft = channel
        draft.host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.identityFile = draft.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = draft.validationMessage { throw SSHError.invalidConfiguration(message) }
        let upstream = try draft.parentJumpChannelID.map {
            try SSHJumpChannel.resolveChain(leafID: $0, channels: jumpChannels)
        } ?? []
        return draft.configuration(
            useSavedCredentials: useSavedCredentials, allowsInteraction: interactive,
            identity: identity(for: draft.identityID), upstreamChain: upstream
        )
    }

    func triggerBackgroundJumpProbe(_ channel: SSHJumpChannel, allowInteraction: Bool = true) {
        jumpProbeStore.tasks[channel.id]?.cancel()
        jumpProbeStore.tasks[channel.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.probeJumpChannel(channel, allowInteraction: allowInteraction)
            } catch {
                // The probe records its terminal state for the UI.
            }
            if !Task.isCancelled { self.jumpProbeStore.tasks[channel.id] = nil }
        }
    }
    func probeAllJumpChannels() { for channel in jumpChannels { triggerBackgroundJumpProbe(channel, allowInteraction: false) } }

    private func syncBoundTargets(with identity: SSHIdentityProfile) {
        var sChanged = false
        for idx in servers.indices where servers[idx].identityID == identity.id {
            servers[idx].authentication = identity.authentication; servers[idx].privateKeyPath = identity.privateKeyPath
            servers[idx].privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64
            servers[idx].certificatePath = identity.certificatePath; servers[idx].certificateBookmarkBase64 = identity.certificateBookmarkBase64
            servers[idx].identityAgent = identity.identityAgent
            states[servers[idx].id]?.server = servers[idx]; sChanged = true
        }
        if sChanged { persist() }
        var jChanged = false
        for idx in jumpChannels.indices where jumpChannels[idx].identityID == identity.id {
            jumpChannels[idx].authentication = identity.sshAuthenticationMethod; jumpChannels[idx].identityFile = identity.privateKeyPath
            jumpChannels[idx].privateKeyBookmarkBase64 = identity.privateKeyBookmarkBase64
            jumpChannels[idx].certificatePath = identity.certificatePath; jumpChannels[idx].certificateBookmarkBase64 = identity.certificateBookmarkBase64
            jumpChannels[idx].identityAgent = identity.identityAgent
            jChanged = true
        }
        if jChanged { persistJumpChannels() }
    }

    func buildServerTopology(draft: ServerDefinition, report: AirTTYProbeReport?, isTesting: Bool, liveRTTMillis: Int? = nil) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        let peerSummary = draft.peerNodeID.map { peerID in
            let peer = meshController.peer(for: peerID)
            let source = routeSource(peerID: peerID, peerRoute: peer?.route)
            let language = AppLanguageStore.shared.resolvedLanguageCode
            return SSHTopologyModelBuilder.MeshPeerTopologySummary(
                displayName: peer?.node.displayName ?? peerID,
                online: peer?.node.online == true,
                route: source.route,
                label: source.route?.displayName(languageCode: language) ?? source.summary(languageCode: language)
            )
        }
        return SSHTopologyModelBuilder.buildServerTopology(
            draft: draft,
            jumpChannels: jumpChannels,
            identities: identities,
            meshPeer: peerSummary,
            remoteLoginLabel: AppLanguageStore.shared.tr("远程登录"),
            report: report,
            isTesting: isTesting,
            liveRTTMillis: liveRTTMillis
        )
    }

    func buildJumpEditorTopology(draft: SSHJumpChannel, boundCount: Int, report: AirTTYProbeReport?, isTesting: Bool) -> (nodes: [TopologyHopNode], edges: [TopologyHopEdge]) {
        return SSHTopologyModelBuilder.buildJumpEditorTopology(
            draft: draft,
            allChannels: jumpChannels,
            identities: identities,
            boundCount: boundCount,
            report: report,
            isTesting: isTesting
        )
    }
}
