import Foundation

/// Identifies the originating page and whether a connection was explicitly requested.
/// The client registers this context against the session ID before the broker can ask.
public struct AirTTYConnectionRequestContext: Sendable, Equatable {
    public let source: AirTTYPromptPresenter.Source
    public let owner: UUID?

    public let confirmation: AirTTYAuthorizationConfirmation?

    public init(source: AirTTYPromptPresenter.Source, owner: UUID? = nil, confirmation: AirTTYAuthorizationConfirmation? = nil) {
        self.confirmation = confirmation
        self.source = source
        self.owner = owner
    }
}

public struct AirTTYPromptRequest: Sendable, Equatable {
    let context: AirTTYConnectionRequestContext
    let target: AirTTYConnectionTarget?
    /// The originating operation's snapshot remains fixed through password confirmation.
    let snapshot: AirTTYAuthSnapshot?

    public init(context: AirTTYConnectionRequestContext, target: AirTTYConnectionTarget?, snapshot: AirTTYAuthSnapshot? = nil) {
        self.context = context
        self.target = target
        self.snapshot = snapshot
    }
}
