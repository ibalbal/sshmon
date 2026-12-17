import Foundation

/// Retains one password candidate while awaiting the provider's directed authentication result.
/// Each transaction binds the original operation's immutable snapshot, the
/// endpoint (`reference` at `jumpHop`) and the candidate. A trusted confirmation saves it at most once through the
/// platform writer, which re-verifies the snapshot atomically with the write (window 4). Cancellation, failure,
/// retirement, timeout, non-adoption or unclear ownership destroy it immediately; so does releasing it. It never
/// enters a Lease, a business handle, a registry or a recovery path.
public final class AirTTYPasswordSaveTransaction: @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The writer verified the original snapshot and saved the candidate.
        case saved
        /// Destroyed without saving (not confirmed, stale snapshot, already resolved).
        case discarded
    }

    public let reference: AirTTYCredentialRef
    public let target: AirTTYConnectionTarget
    public let jumpHop: Int?
    public let snapshot: AirTTYAuthSnapshot
    private let lock = NSLock()
    private var candidate: String?

    /// `nil` unless every binding element is present: no snapshot, endpoint or candidate → nothing to hold.
    public init?(
        password: String?, reference: AirTTYCredentialRef?, target: AirTTYConnectionTarget?, jumpHop: Int?,
        snapshot: AirTTYAuthSnapshot?
    ) {
        guard let password, !password.isEmpty, let reference, let target, let snapshot else { return nil }
        candidate = password
        self.reference = reference
        self.target = target
        self.jumpHop = jumpHop
        self.snapshot = snapshot
    }

    deinit { destroy() }

    public var isPending: Bool { lock.withLock { candidate != nil } }

    /// Destroys the candidate without saving.
    public func destroy() { lock.withLock { candidate = nil } }

    /// Applies one confirmation signal. `.waiting` keeps the candidate (returns `nil`); `.discard` destroys it;
    /// `.confirmed` takes it exactly once and hands it to `save`, which must verify `snapshot` atomically with the
    /// write and answer `.discarded` when it no longer holds.
    @discardableResult
    public func resolve(
        _ confirmation: AirTTYPromptPresenter.PasswordConfirmation,
        save: (String) throws -> AirTTYVerifiedCredentialWrite
    ) rethrows -> Outcome? {
        switch confirmation {
        case .waiting:
            return nil
        case .discard:
            destroy()
            return .discarded
        case .confirmed:
            guard let password = lock.withLock({ () -> String? in
                defer { candidate = nil }
                return candidate
            }) else { return .discarded }
            return try save(password) == .written ? .saved : .discarded
        }
    }
}
