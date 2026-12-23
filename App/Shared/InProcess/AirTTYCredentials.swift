import SSHMonShared
import SSHMonCore
#if os(macOS)
import SSHMonSSHMac
#endif

enum AirTTYCredentials {
    #if os(macOS)
    static let store = CredentialsStore(service: AirTTYDataRoot.process.macCredentialService)
    static var presentationStore: (any AirTTYCredentialStore)? { store }
    #else
    /// iOS has no fixed-key password store: confirmed passwords commit a revision through `FleetStore`.
    static var presentationStore: (any AirTTYCredentialStore)? { nil }
    #endif
}
