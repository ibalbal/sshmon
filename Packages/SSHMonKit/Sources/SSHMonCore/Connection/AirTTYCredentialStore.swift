import Foundation

/// The app's local credential owner. It is never sent to the daemon.
public enum AirTTYCredentialRef: Hashable, Sendable {
    case server(UUID)
    case jump(UUID)

    /// Keychain account within the platform's own credentials service.
    public var passwordAccount: String { accountPrefix + ".password" }

    public var passphraseAccount: String { accountPrefix + ".passphrase" }

    private var accountPrefix: String {
        switch self {
        case .server(let id): "server.\(id.uuidString.lowercased())"
        case .jump(let id): "jump.\(id.uuidString.lowercased())"
        }
    }
}

public protocol AirTTYCredentialStore: Sendable {
    var isAvailable: Bool { get }
    func save(password: String, for reference: AirTTYCredentialRef) throws
}
