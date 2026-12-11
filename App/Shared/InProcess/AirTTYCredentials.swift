import SSHMonCore
#if os(macOS)
import SSHMonSSHMac
#endif

enum AirTTYCredentials {
    #if os(macOS)
    static let store = CredentialsStore()
    #else
    static let store = MobileKeychainStore.shared
    #endif
}
