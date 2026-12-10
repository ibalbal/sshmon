import Foundation

/// One-attempt in-memory form input, deliberately excluded from Codable config.
public final class PasswordSubmission: @unchecked Sendable {
    private let lock = NSLock()
    private let host: String
    private let username: String
    private let remember: Bool
    private var value: String?
    public init(host: String, username: String, password: String, remember: Bool) {
        self.host = host; self.username = username
        self.value = password; self.remember = remember
    }
    public func response(for request: SSHAuthenticationRequest) -> SSHAuthenticationResponse? {
        // Confirming an unknown host first must not consume its pending password.
        guard request.kind != .hostTrust, !request.isJumpHost else { return nil }
        // Never autofill a jump host, unresolved alias or MFA prompt.
        guard request.kind == .password, let target = SSHPasswordPrompt.target(from: request.prompt) else {
            discard()
            return nil
        }
        guard let credentials = takePassword(host: target.host, username: target.username) else { return nil }
        return .provide(credentials.password, remember: credentials.remember)
    }

    public func takePassword(host: String, username: String) -> (password: String, remember: Bool)? {
        lock.lock()
        defer { lock.unlock(); value = nil }
        guard let password = value, !username.isEmpty, username == self.username,
              host.caseInsensitiveCompare(self.host) == .orderedSame else { return nil }
        return (password, remember)
    }
    public func discard() { lock.lock(); value = nil; lock.unlock() }
}

/// A saved form may be connected later from its panel or menu. Keep its untested
/// password in memory until that explicit connection, never in Codable settings.
@MainActor
public final class PendingPasswordStore {
    private var entries: [UUID: PasswordSubmission] = [:]
    public init() {}
    public func contains(_ hostID: UUID) -> Bool { entries[hostID] != nil }
    public func set(_ password: PasswordSubmission, for hostID: UUID) {
        discard(for: hostID)
        entries[hostID] = password
    }
    public func take(for hostID: UUID) -> PasswordSubmission? { entries.removeValue(forKey: hostID) }
    public func discard(for hostID: UUID) { entries.removeValue(forKey: hostID)?.discard() }
    public func discardAll() {
        for value in entries.values { value.discard() }
        entries.removeAll()
    }
}
