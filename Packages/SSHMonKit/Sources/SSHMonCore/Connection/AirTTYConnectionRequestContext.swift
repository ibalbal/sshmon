import Foundation

/// Identifies the originating page and whether a connection was explicitly requested.
/// The client registers this context against the session ID before the broker can ask.
public struct AirTTYConnectionRequestContext: Sendable, Equatable {
    public let source: AirTTYPromptPresenter.Source
    public let owner: UUID?

    public init(source: AirTTYPromptPresenter.Source, owner: UUID? = nil) {
        self.source = source
        self.owner = owner
    }
}

public struct AirTTYPromptRequest: Sendable, Equatable {
    let context: AirTTYConnectionRequestContext
    let target: AirTTYTarget?

    public init(context: AirTTYConnectionRequestContext, target: AirTTYTarget?) {
        self.context = context
        self.target = target.map { value in
            var target = value
            target.password = nil
            target.passphrase = nil
            target.privateKeyPEM = nil
            target.jumpChain = value.jumpChain?.map { value in
                var hop = value
                hop.password = nil
                hop.passphrase = nil
                hop.privateKeyPEM = nil
                return hop
            }
            return target
        }
    }
}
