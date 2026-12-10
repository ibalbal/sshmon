#if os(macOS)
import SSHMonCore

extension SSHConnectionConfiguration {
    public func connectionTarget(
        local: Bool = false,
        peerNodeID: String? = nil,
        persistentSession: AirTTYPersistentSession? = nil
    ) throws -> AirTTYTarget {
        let store = CredentialsStore(allowInteraction: allowsAuthenticationInteraction)
        return try connectionTarget(local: local, peerNodeID: peerNodeID, persistentSession: persistentSession) {
            AirTTYConnectionCredentials.resolve(configuration: $0, credentialStore: store)
        }
    }
}
#endif
