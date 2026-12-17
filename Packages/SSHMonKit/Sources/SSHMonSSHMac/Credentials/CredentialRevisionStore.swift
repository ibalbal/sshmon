#if os(macOS)
import Foundation
import SSHMonCore

/// Immutable field map. A provider pins its accounts until its last reader releases the snapshot.
public final class CredentialRevisionStore: CredentialsStoring, CredentialsPublicKeyMetadataProviding, Sendable {
    private let base: any CredentialsStoring
    private let fields: [String: String]
    private let accounts: Set<String>
    private static let pins = Pins()

    private final class Pins: @unchecked Sendable {
        let lock = NSLock()
        var counts: [String: Int] = [:]
        var pending: [String: any CredentialsStoring] = [:]
    }

    public init(_ base: any CredentialsStoring, fields: [String: String]) {
        self.base = base
        self.fields = fields
        accounts = Set(fields.compactMap { Self.account($0.key, revision: $0.value) })
        Self.pins.lock.withLock {
            for account in accounts { Self.pins.counts[account, default: 0] += 1 }
        }
    }

    deinit {
        let pins = Self.pins
        let obsolete = pins.lock.withLock {
            var garbage: [String: any CredentialsStoring] = [:]
            for account in accounts {
                pins.counts[account, default: 0] -= 1
                if pins.counts[account] == 0 {
                    pins.counts.removeValue(forKey: account)
                    garbage[account] = pins.pending.removeValue(forKey: account)
                }
            }
            return garbage
        }
        for (account, store) in obsolete { try? store.delete(reference: account) }
    }

    public static func account(_ field: String, revision: String) -> String? {
        guard AirTTYSourceRevisions.isCanonical(revision) else { return nil }
        return field + ".revision." + revision
    }

    public static func retire(_ account: String, in store: any CredentialsStoring) {
        let pinned = pins.lock.withLock {
            guard pins.counts[account] != nil else { return false }
            pins.pending[account] = store
            return true
        }
        if !pinned { try? store.delete(reference: account) }
    }

    private func key(_ field: String) -> String? {
        guard let revision = fields[field] else { return field }
        return Self.account(field, revision: revision)
    }

    public func read(reference: String) throws -> String? {
        guard let account = key(reference) else { return nil }
        return try base.read(reference: account)
    }

    public func readPublicKeyMetadata(reference: String) -> String? {
        guard let account = key(reference) else { return nil }
        return (base as? any CredentialsPublicKeyMetadataProviding)?.readPublicKeyMetadata(reference: account)
    }

    public func save(_ secret: String, reference: String) throws { throw CocoaError(.fileWriteNoPermission) }
    public func save(_ secret: String, reference: String, publicKeyMetadata: String?) throws { throw CocoaError(.fileWriteNoPermission) }
    public func delete(reference: String) throws { throw CocoaError(.fileWriteNoPermission) }
    public func delete(prefix: String) throws { throw CocoaError(.fileWriteNoPermission) }
}

extension SSHConnectionConfiguration {
    func revisionStore(_ base: (any CredentialsStoring)?, includingJumps: Bool = false) -> (any CredentialsStoring)? {
        guard let base, !(base is CredentialRevisionStore) else { return base }
        var fields = credentialFields ?? [:]
        func include(_ other: [String: String]?) {
            if let other { fields.merge(other) { first, _ in first } }
        }
        include(identityProfile?.credentialFields)
        if includingJumps {
            for jump in jumpChain {
                include(jump.credentialFields)
                include(jump.configuration().identityProfile?.credentialFields)
            }
        }
        return fields.isEmpty ? base : CredentialRevisionStore(base, fields: fields)
    }
}
#endif
