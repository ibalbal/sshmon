import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    func generateEd25519SSHKey(for draft: ServerDefinition, editor: SSHKeyWriteEditor? = nil) async throws -> AirTTYGeneratedKeyPair {
        try await generateEd25519SSHKey(for: draft.id, displayName: draft.displayName, editor: editor)
    }

    func generateEd25519SSHKey(for serverID: UUID, displayName: String, editor: SSHKeyWriteEditor? = nil) async throws -> AirTTYGeneratedKeyPair {
        try editor?.validate(.server(serverID), in: credentialBindingRegistry)
        var key = try await generateRawEd25519KeyPair(displayName: displayName, ownerID: serverID)
        if !isDemo {
            try storeSSHPrivateKey(key.privateKeyPEM, for: .server(serverID), editor: editor)
            cacheKeychainPublicKey(key.publicKey, fingerprint: key.fingerprint, for: serverID)
        }
        key.privateKeyPath = ServerDefinition.keychainPrivateKeyPath(for: serverID)
        return key
    }

    func generateSecureEnclaveSSHKey(for serverID: UUID, displayName: String = "", editor: SSHKeyWriteEditor? = nil) throws -> AirTTYGeneratedKeyPair {
        let shortID = String(serverID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let seURI = ServerDefinition.secureEnclavePrivateKeyPath(for: serverID)
        if isDemo {
            return AirTTYGeneratedKeyPair(
                publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCE= sshmon-se-\(shortID)",
                privateKeyPEM: "",
                privateKeyPath: seURI,
                publicKeyPath: "",
                fingerprint: "SHA256:DemoSecureEnclaveP256Key\(shortID)",
                comment: "sshmon-se-\(shortID)"
            )
        }
        let rawHost = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeTag = String(rawHost.unicodeScalars.filter {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0)
        }.prefix(24))
        let comment = "sshmon-se-\(safeTag.isEmpty ? shortID : safeTag)"
        let generated = try storeSecureEnclaveKey(uri: seURI, comment: comment, for: .server(serverID), editor: editor)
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
                try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
                onComplete?(.success(url))
            } catch {
                onComplete?(.failure(error))
            }
        }
    }

    func readLocalPublicKey(forPrivateKeyPath privateKeyPath: String) -> String? {
        let trimmed = privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if SecureEnclaveKeyManager.isSecureEnclaveURI(trimmed) {
            return SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: trimmed,
                credentialStore: enclaveStore(for: trimmed, interactive: false)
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

}

extension GeneratedSSHKeyInfo {
    var connectionKeyPair: AirTTYGeneratedKeyPair {
        AirTTYGeneratedKeyPair(
            publicKey: publicKey, privateKeyPEM: privateKeyPEM, privateKeyPath: privateKeyPath,
            publicKeyPath: publicKeyPath, fingerprint: fingerprint, comment: comment
        )
    }
}
