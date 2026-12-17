#if os(macOS)
import Foundation
import SSHMonCore

extension AirTTYMacCredentials {
    /// Reconstructs the RFC 4252 §7 payload locally from a structured `AirTTYExternalSignRequest` and
    /// local public-key / certificate metadata (NEVER from SSE), verifies `keyRef` + `fingerprint` +
    /// `algorithm`, signs raw bytes with `SecureEnclaveKeyManager`, and returns the base64 wire signature.
    public static func signExternalRequest(
        _ signRequest: AirTTYExternalSignRequest,
        target: AirTTYConnectionTarget?,
        jumpHop: Int?,
        allowUserInteraction: Bool = true,
        credentialStore: (any CredentialsStoring)? = nil,
        localCertificateProvider: ((AirTTYExternalSignRequest, AirTTYConnectionTarget?, Int?) -> String?)? = nil
    ) throws -> String {
        guard signRequest.isValid else {
            throw AirTTYExternalSignError.invalidSignRequest("externalSign signRequest is missing required fields")
        }
        let normalizedKeyRef = signRequest.keyRef.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedKeyRef.hasPrefix("se://") else {
            throw AirTTYExternalSignError.keyRefMismatch(expected: "se://*", actual: signRequest.keyRef)
        }

        let endpointKeys: [AirTTYExternalKeySpec]?
        let endpointCertPath: String?
        let endpointCredentialRef: AirTTYCredentialRef?
        if let jumpHop {
            guard let chain = target?.jumpChain, chain.indices.contains(jumpHop) else {
                throw AirTTYExternalSignError.noMatchingLocalKey(
                    keyRef: signRequest.keyRef,
                    fingerprint: signRequest.fingerprint
                )
            }
            endpointKeys = chain[jumpHop].externalKeys
            endpointCertPath = chain[jumpHop].certificatePath
            endpointCredentialRef = chain[jumpHop].credentialRef
        } else {
            endpointKeys = target?.externalKeys
            endpointCertPath = target?.certificatePath
            endpointCredentialRef = target?.credentialRef
        }

        guard let matchedKey = endpointKeys?.first(where: {
            $0.keyRef.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedKeyRef
        }) else {
            throw AirTTYExternalSignError.noMatchingLocalKey(
                keyRef: signRequest.keyRef,
                fingerprint: signRequest.fingerprint
            )
        }

        var localCandidates: [String] = []
        if let injectedCert = localCertificateProvider?(signRequest, target, jumpHop)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !injectedCert.isEmpty {
            localCandidates.append(injectedCert)
        }
        localCandidates.append(contentsOf: resolveLocalCertificates(
            keyRef: normalizedKeyRef,
            endpointCertPath: endpointCertPath,
            endpointCredentialRef: endpointCredentialRef
        ))
        localCandidates.append(matchedKey.publicKey)

        var reconstructedPayload: Data?
        for candidate in localCandidates {
            if candidate != matchedKey.publicKey, let fingerprint = matchedKey.certificateFingerprint,
               certificateFingerprint(of: candidate) != fingerprint { continue }
            if let payload = try? AirTTYExternalSignPayload.build(
                signRequest: signRequest,
                authorizedKeyOrCertLine: candidate
            ) {
                reconstructedPayload = payload
                break
            }
        }
        guard let payload = reconstructedPayload else {
            throw AirTTYExternalSignError.noMatchingLocalKey(
                keyRef: signRequest.keyRef,
                fingerprint: signRequest.fingerprint
            )
        }

        let wireSignature = try SecureEnclaveKeyManager.shared.signRawSSHData(
            keyURI: normalizedKeyRef,
            data: payload,
            allowUserInteraction: allowUserInteraction,
            credentialStore: credentialStore
        )
        return wireSignature.base64EncodedString()
    }

    private static func resolveLocalCertificates(
        keyRef: String,
        endpointCertPath: String?,
        endpointCredentialRef: AirTTYCredentialRef?
    ) -> [String] {
        var out: [String] = []
        func appendCert(path: String?, bookmark: String?) {
            let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedBookmark = bookmark?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (trimmedPath?.isEmpty == false) || (trimmedBookmark?.isEmpty == false) else { return }
            let cfg = SSHConnectionConfiguration(
                host: "local-cert-lookup",
                certificatePath: trimmedPath,
                usesSSHConfig: false,
                useSavedCredentials: false,
                certificateBookmarkBase64: trimmedBookmark
            )
            if let certLine = CredentialsStore.resolveCertificateAuthorizedKey(for: cfg),
               !certLine.isEmpty,
               !out.contains(certLine) {
                out.append(certLine)
            }
        }

        appendCert(path: endpointCertPath, bookmark: nil)

        if let identityID = identityID(fromSecureEnclaveURI: keyRef),
           let profile = SSHIdentityRegistry.shared.profile(for: identityID) {
            appendCert(path: profile.certificatePath, bookmark: profile.certificateBookmarkBase64)
        }

        if case .jump(let jumpID) = endpointCredentialRef,
           let jump = SSHJumpChannelRegistry.shared.channel(for: jumpID) {
            appendCert(path: jump.certificatePath, bookmark: jump.certificateBookmarkBase64)
            if let jumpIdentityID = jump.identityID,
               let profile = SSHIdentityRegistry.shared.profile(for: jumpIdentityID) {
                appendCert(path: profile.certificatePath, bookmark: profile.certificateBookmarkBase64)
            }
        }

        if case .server(let serverID) = endpointCredentialRef,
           let data = UserDefaults.standard.data(forKey: "servers.v1"),
           let savedServers = try? JSONDecoder().decode([ServerDefinition].self, from: data),
           let server = savedServers.first(where: { $0.id == serverID }) {
            appendCert(path: server.certificatePath, bookmark: server.certificateBookmarkBase64)
            if let serverIdentityID = server.identityID,
               let profile = SSHIdentityRegistry.shared.profile(for: serverIdentityID) {
                appendCert(path: profile.certificatePath, bookmark: profile.certificateBookmarkBase64)
            }
        }

        return out
    }

    private static func identityID(fromSecureEnclaveURI uri: String) -> UUID? {
        let prefix = "se://identity/"
        guard uri.hasPrefix(prefix) else { return nil }
        let suffix = String(uri.dropFirst(prefix.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespacesAndNewlines))
        return UUID(uuidString: suffix)
    }
}
#endif
