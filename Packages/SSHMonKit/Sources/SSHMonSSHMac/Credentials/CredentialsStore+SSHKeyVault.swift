#if os(macOS)
import Foundation
import SSHMonCore

public extension CredentialsStoring {
    func saveSSHPrivateKey(_ pem: String, for serverID: UUID) throws {
        try save(pem, reference: CredentialsStore.sshPrivateKeyReference(for: serverID))
    }

    func readSSHPrivateKey(for serverID: UUID) throws -> String? {
        try read(reference: CredentialsStore.sshPrivateKeyReference(for: serverID))
    }

    func deleteSSHPrivateKey(for serverID: UUID) throws {
        try delete(reference: CredentialsStore.sshPrivateKeyReference(for: serverID))
    }

    func resolvePrivateKeyPEM(for configuration: SSHConnectionConfiguration) -> String? {
        CredentialsStore.resolvePrivateKeyPEM(for: configuration, credentialStore: self)
    }
}

public extension CredentialsStore {
    private static let maxReadableKeyBytes = 256 * 1024

    static func sshPrivateKeyReference(for serverID: UUID) -> String {
        "sshkey:server:\(serverID.uuidString.lowercased())"
    }

    static func serverID(fromKeychainPrivateKeyPath path: String) -> UUID? {
        let prefix = "keychain://server/"
        guard path.lowercased().hasPrefix(prefix) else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        return UUID(uuidString: suffix)
    }

    static func makeSecurityScopedBookmarkBase64(for url: URL) throws -> String {
        let data = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        return data.base64EncodedString()
    }

    static func resolvePrivateKeyPEM(
        for configuration: SSHConnectionConfiguration,
        credentialStore: (any CredentialsStoring)?
    ) -> String? {
        if let override = configuration.privateKeyPEMOverride, !override.isEmpty {
            return override
        }

        if let rawPath = configuration.identityFile, rawPath.hasPrefix("keychain://") {
            if let store = credentialStore {
                if let serverID = serverID(fromKeychainPrivateKeyPath: rawPath),
                   let pem = try? store.readSSHPrivateKey(for: serverID),
                   !pem.isEmpty {
                    return pem
                }
                if let configID = UUID(uuidString: configuration.identifier),
                   let pem = try? store.readSSHPrivateKey(for: configID),
                   !pem.isEmpty {
                    return pem
                }
                if let pem = try? store.read(reference: rawPath), !pem.isEmpty {
                    return pem
                }
            }
            return nil
        }

        if let bookmarkBase64 = configuration.privateKeyBookmarkBase64,
           !bookmarkBase64.isEmpty,
           let pem = readPEMFromBookmarkBase64(bookmarkBase64) {
            return pem
        }

        if let rawPath = configuration.identityFile,
           !rawPath.isEmpty,
           !rawPath.lowercased().hasPrefix("keychain://"),
           !rawPath.lowercased().hasPrefix("se://") {
            let expanded = NSString(string: rawPath).expandingTildeInPath
            if let pem = readBoundedKeyFile(at: URL(fileURLWithPath: expanded)) {
                return pem
            }
        }

        return nil
    }

    static func resolveCertificateAuthorizedKey(for configuration: SSHConnectionConfiguration) -> String? {
        if let inline = configuration.certificatePEMOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !inline.isEmpty {
            return inline
        }
        if let certBookmark = configuration.certificateBookmarkBase64,
           !certBookmark.isEmpty,
           let text = readPEMFromBookmarkBase64(certBookmark)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        if let certPath = configuration.certificatePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !certPath.isEmpty {
            let expanded = NSString(string: certPath).expandingTildeInPath
            if let text = readBoundedKeyFile(at: URL(fileURLWithPath: expanded))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        if let rawKey = configuration.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty,
           !rawKey.lowercased().hasPrefix("keychain://"),
           !rawKey.lowercased().hasPrefix("se://") {
            let expanded = NSString(string: rawKey).expandingTildeInPath
            let base = expanded.hasSuffix(".pub") ? String(expanded.dropLast(4)) : expanded
            let companion = base + "-cert.pub"
            if let text = readBoundedKeyFile(at: URL(fileURLWithPath: companion))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }

    static func resolveCertificatePublicBlob(for configuration: SSHConnectionConfiguration) -> Data? {
        guard let line = resolveCertificateAuthorizedKey(for: configuration) else { return nil }
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, parts[0].contains("-cert-v01@openssh.com") else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    private static func readPEMFromBookmarkBase64(_ base64: String) -> String? {
        guard let bookmarkData = Data(base64Encoded: base64), !bookmarkData.isEmpty else {
            return nil
        }
        var isStale = false
        let resolvedURL: URL?
        if let scopedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            resolvedURL = scopedURL
        } else {
            resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        }
        guard let url = resolvedURL else { return nil }
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return readBoundedKeyFile(at: url)
    }

    private static func readBoundedKeyFile(at url: URL) -> String? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) {
            if values.isRegularFile == false { return nil }
            if let size = values.fileSize, size > maxReadableKeyBytes { return nil }
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= maxReadableKeyBytes,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}
#endif
