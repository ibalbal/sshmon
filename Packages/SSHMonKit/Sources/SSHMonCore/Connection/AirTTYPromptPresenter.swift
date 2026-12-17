import Foundation

/// Presents one broker prompt at a time. Requests without a local source require explicit review.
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
        public let source: Source?
        public let owner: UUID?
        public let target: AirTTYConnectionTarget?
        /// K9-8: the issuing operation's immutable snapshot (see `AirTTYPromptRequest.snapshot`).
        public let snapshot: AirTTYAuthSnapshot?
        public let confirmation: AirTTYAuthorizationConfirmation?

        public var credentialRef: AirTTYCredentialRef? {
            guard let hop = prompt.jumpHop else { return target?.credentialRef }
            guard let chain = target?.jumpChain, chain.indices.contains(hop) else { return nil }
            return chain[hop].credentialRef
        }
    }

    public struct Presentation: Equatable, Sendable {
        public let current: Item?
        public let waiting: [Item]

        public var queuedCount: Int { waiting.count }
        public var needsAttentionCount: Int { waiting.count + (current == nil ? 0 : 1) }
    }

    static let maxRetiredAutoPresented = 256

    public private(set) var presentation = Presentation(current: nil, waiting: [])
    private var epoch: String?
    private var orderedPromptIDs: [String] = []
    private var items: [Item] = []
    private var deferred: Set<Item.ID> = []
    private var activeAutoPresented: Set<Item.ID> = []
    private var retiredAutoPresented: [Item.ID] = []
    private var retiredAutoPresentedSet: Set<Item.ID> = []

    var autoPresentedRecordCount: Int { activeAutoPresented.count + retiredAutoPresented.count }

    public init() {}

    /// The disconnected store retains its last snapshot. Hide its prompts while the broker is unavailable.
    public mutating func update(_ state: ConnectionEventState) {
        guard case .up(let epoch) = state.link else {
            items.removeAll()
            select(nil)
            return
        }
        if self.epoch != epoch {
            self.epoch = epoch
            orderedPromptIDs.removeAll()
            deferred.removeAll()
            activeAutoPresented.removeAll()
            retiredAutoPresented.removeAll()
            retiredAutoPresentedSet.removeAll()
        }

        orderedPromptIDs.removeAll { state.prompts[$0] == nil }
        let existing = Set(orderedPromptIDs)
        // A snapshot has no arrival order. Keep surviving IDs in order and break ties by ID.
        orderedPromptIDs.append(contentsOf: state.prompts.keys.filter { !existing.contains($0) }.sorted())
        let arrival = orderedPromptIDs.compactMap { key -> Item? in
            guard let prompt = state.prompts[key] else { return nil }
            let request = state.directedRequests[prompt.id] ?? state.promptRequests[prompt.sessionID]
            return Item(
                id: .init(epoch: epoch, promptID: prompt.id),
                prompt: prompt,
                source: request?.context.source,
                owner: request?.context.owner,
                target: request?.target,
                snapshot: request?.snapshot, confirmation: request?.context.confirmation
            )
        }
        items = arrival.filter { $0.source == .foreground } + arrival.filter { $0.source != .foreground }
        let activeIDs = Set(items.map(\.id))
        deferred.formIntersection(activeIDs)
        reconcileAutoPresented(activeIDs: activeIDs)

        if let activeID = presentation.current?.id, let current = items.first(where: { $0.id == activeID }) {
            select(current)
        } else if let next = items.first(where: {
            $0.source == .foreground && !deferred.contains($0.id) && !hasAutoPresented($0.id)
        }) {
            activeAutoPresented.insert(next.id)
            select(next)
        } else {
            select(nil)
        }
    }

    public mutating func beginReview(owner: UUID? = nil) {
        guard presentation.current == nil else { return }
        let item = items.first { owner == nil || $0.owner == owner }
        if let item { deferred.remove(item.id) }
        select(item)
    }

    /// Passive sheet dismissal retains the broker's prompt and its ordered position.
    public mutating func deferCurrent() {
        guard let current = presentation.current else { return }
        deferred.insert(current.id)
        select(nil)
    }

    private func hasAutoPresented(_ id: Item.ID) -> Bool {
        activeAutoPresented.contains(id) || retiredAutoPresentedSet.contains(id)
    }

    private mutating func reconcileAutoPresented(activeIDs: Set<Item.ID>) {
        let reappeared = activeIDs.filter { retiredAutoPresentedSet.contains($0) }
        if !reappeared.isEmpty {
            retiredAutoPresentedSet.subtract(reappeared)
            retiredAutoPresented.removeAll { reappeared.contains($0) }
            activeAutoPresented.formUnion(reappeared)
        }

        let disappeared = activeAutoPresented.filter { !activeIDs.contains($0) }
            .sorted { $0.promptID < $1.promptID }
        for id in disappeared {
            activeAutoPresented.remove(id)
            if retiredAutoPresentedSet.insert(id).inserted {
                retiredAutoPresented.append(id)
            }
        }

        if retiredAutoPresented.count > Self.maxRetiredAutoPresented {
            let overflow = retiredAutoPresented.count - Self.maxRetiredAutoPresented
            for id in retiredAutoPresented.prefix(overflow) {
                retiredAutoPresentedSet.remove(id)
            }
            retiredAutoPresented.removeFirst(overflow)
        }
    }

    private mutating func select(_ current: Item?) {
        presentation = Presentation(current: current, waiting: items.filter { $0.id != current?.id })
    }
}

public extension AirTTYPromptPresenter {
    enum PasswordConfirmation: Equatable, Sendable {
        case waiting
        case confirmed
        case discard
    }

    /// Checks only the session and daemon epoch that issued the answered password challenge.
    static func passwordConfirmation(for item: Item, in state: ConnectionEventState,
                                     outcome: AirTTYAuthResult.Endpoint? = nil) -> PasswordConfirmation {
        guard case .up(let epoch) = state.link else { return .waiting }
        guard epoch == item.id.epoch else { return .discard }
        let prompt = item.prompt
        let replaced = state.prompts.values.contains {
            $0.id != prompt.id && $0.sessionID == prompt.sessionID &&
                $0.jumpHop == prompt.jumpHop && $0.kind == .password
        }
        if replaced { return .discard }
        switch state.sessions[prompt.sessionID]?.state.phase {
        case .failed, .closed: return .discard
        default: break
        }
        guard let outcome else { return .waiting }
        guard let snapshot = item.snapshot, let target = item.target, snapshot.binding.matchesTarget(target),
              outcome.promptID == prompt.id, outcome.index == (prompt.jumpHop ?? snapshot.binding.jumpHops.count)
        else { return .discard }
        if let index = prompt.jumpHop, !snapshot.binding.jumpHops.indices.contains(index) { return .discard }
        return outcome.passwordAccepted ? .confirmed : .discard
    }
}
