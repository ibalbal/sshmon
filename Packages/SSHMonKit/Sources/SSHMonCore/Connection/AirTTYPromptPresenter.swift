/// Reduces committed event-store states to one authentication prompt and its waiting list.
/// The caller supplies the origin of local requests by session ID. Unrecognized requests
/// (for example, prompts restored from another device) require explicit review.
public struct AirTTYPromptPresenter: Sendable {
    public enum Source: Equatable, Sendable {
        case foreground
        case background
    }

    public struct Item: Identifiable, Equatable, Sendable {
        public struct ID: Hashable, Sendable {
            public let epoch: String
            public let promptID: String
        }

        public let id: ID
        public let prompt: AirTTYPrompt
        public let source: Source
    }

    public struct Presentation: Equatable, Sendable {
        public let current: Item?
        public let waiting: [Item]

        public var queuedCount: Int { waiting.count }
        public var needsAttentionCount: Int { waiting.count + (current == nil ? 0 : 1) }
    }

    private struct HostIdentity: Hashable, Sendable {
        let serverID: String?
        let host: String
        let port: Int
        let username: String
        let jumpHop: Int?
        let anonymousSessionID: String?

        init(_ prompt: AirTTYPrompt) {
            serverID = prompt.serverID
            host = prompt.host.lowercased()
            port = prompt.port
            username = prompt.username
            jumpHop = prompt.jumpHop
            anonymousSessionID = host.isEmpty && serverID == nil ? prompt.sessionID : nil
        }
    }

    public private(set) var presentation = Presentation(current: nil, waiting: [])
    private var epoch: String?
    private var orderedPromptIDs: [String] = []

    public init() {}

    /// Processes states in the order emitted by `ConnectionEventStore.updates()`.
    /// A disconnected store still contains the previous snapshot. Hide its prompts until
    /// the link recovers so unfinished forms cannot respond to an unavailable broker.
    public mutating func update(_ state: ConnectionEventState, sources: [String: Source] = [:]) {
        guard case .up(let epoch) = state.link else {
            presentation = Presentation(current: nil, waiting: [])
            return
        }

        if self.epoch != epoch {
            self.epoch = epoch
            orderedPromptIDs.removeAll()
        }

        orderedPromptIDs.removeAll { state.prompts[$0] == nil }
        let existing = Set(orderedPromptIDs)
        // A committed snapshot has no arrival order for new entries. Use prompt ID
        // as a stable tie-break and keep the arrival order of surviving entries.
        orderedPromptIDs.append(contentsOf: state.prompts.keys.filter { !existing.contains($0) }.sorted())

        var seenHosts: Set<HostIdentity> = []
        let items = orderedPromptIDs.compactMap { key -> Item? in
            guard let prompt = state.prompts[key], seenHosts.insert(HostIdentity(prompt)).inserted else {
                return nil
            }
            return Item(
                id: Item.ID(epoch: epoch, promptID: prompt.id),
                prompt: prompt,
                source: sources[prompt.sessionID, default: .background]
            )
        }

        if let first = items.first, first.id == presentation.current?.id || first.source == .foreground {
            presentation = Presentation(current: first, waiting: Array(items.dropFirst()))
        } else {
            presentation = Presentation(current: nil, waiting: items)
        }
    }

    /// Called when the user opens the attention indicator. Keep one prompt active
    /// until the store removes it; the next background prompt requires another action.
    public mutating func beginReview() {
        guard presentation.current == nil, let first = presentation.waiting.first else { return }
        presentation = Presentation(current: first, waiting: Array(presentation.waiting.dropFirst()))
    }
}
