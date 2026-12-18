import Foundation

public struct AirTTYSessionSnapshot: Sendable, Equatable {
    public var route: AirTTYRoute?
    public var state: AirTTYSessionState
    /// Local order in this event stream, independent of remote clocks and state changes.
    public fileprivate(set) var routeSequence: UInt64 = 0
    public fileprivate(set) var reconnectingSince: Date?

    public init(route: AirTTYRoute? = nil, state: AirTTYSessionState) {
        self.route = route
        self.state = state
    }
}

public enum AirTTYDaemonLink: Sendable, Equatable {
    case down
    case up(epoch: String)
}

public struct ConnectionEventState: Sendable, Equatable {
    public var link: AirTTYDaemonLink
    public var protocolError: AirTTYConnError?
    /// Latest daemon status invalidation revision in the current event view.
    public var daemonStatusRevision: UInt64?
    public var prompts: [String: AirTTYPrompt]
    public var ptySessions: [String: AirTTYPTYSessionInfo]
    public var sessions: [String: AirTTYSessionSnapshot]
    var directedRequests: [String: AirTTYPromptRequest] = [:]
    var promptRequests: [String: AirTTYPromptRequest]

    public init(
        prompts: [String: AirTTYPrompt] = [:],
        ptySessions: [String: AirTTYPTYSessionInfo] = [:],
        sessions: [String: AirTTYSessionSnapshot] = [:],
        link: AirTTYDaemonLink = .down,
        promptRequests: [String: AirTTYPromptRequest] = [:],
        daemonStatusRevision: UInt64? = nil
    ) {
        self.link = link
        self.daemonStatusRevision = daemonStatusRevision
        self.prompts = prompts
        self.ptySessions = ptySessions
        self.sessions = sessions
        self.promptRequests = promptRequests
    }

    mutating func apply(_ payload: AirTTYSSEEventPayload, routeSequence: inout UInt64) {
        switch payload {
        case .prompt(let prompt):
            removePromptNotices(for: prompt.sessionID)
            prompts[prompt.id] = prompt
        case .promptClosed(let closed):
            prompts.removeValue(forKey: closed.promptID)
            directedRequests[closed.promptID] = nil
        case .route(let event):
            routeSequence += 1
            sessions[event.sessionID, default: .init(state: .connecting)].route = event.route
            sessions[event.sessionID]?.routeSequence = routeSequence
        case .state(let event):
            let phase = event.state
            if phase == .connected || phase == .failed || phase == .closed {
                removePromptNotices(for: event.sessionID)
            }
            var state = event.sessionState
            if state.phase == .closed, state.error == nil,
               let previous = sessions[event.sessionID]?.state, previous.phase == .failed || previous.phase == .closed {
                state.error = previous.error
            }
            var session = sessions[event.sessionID] ?? .init(state: .connecting)
            session.state = state
            session.reconnectingSince = phase == .reconnecting ? (session.reconnectingSince ?? .now) : nil
            sessions[event.sessionID] = session
        case .ptySession(let info):
            ptySessions[info.ptySessionID] = info
        case .ptySessionRemoved(let removed):
            ptySessions.removeValue(forKey: removed.ptySessionID)
        case .daemonStatus(let event):
            daemonStatusRevision = event.revision
        case .snapshot, .snapshotEnd:
            break
        }
    }

    private mutating func removePromptNotices(for sessionID: String) {
        prompts = prompts.filter { $0.value.sessionID != sessionID || $0.value.requiresAnswer }
    }
}

struct AirTTYSessionObservation: Sendable {
    let revision: UInt64
    let snapshot: AirTTYSessionSnapshot?
}

extension ConnectionEventStore {
    public func updates() -> AsyncStream<ConnectionEventState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: ConnectionEventState.self, bufferingPolicy: .bufferingNewest(16))
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        continuation.yield(current)
        return stream
    }

    public func session(_ id: String) -> AsyncStream<AirTTYSessionSnapshot?> { sessionStream(id, bufferingPolicy: .bufferingNewest(16)) }
    func latestSession(_ id: String) -> AsyncStream<AirTTYSessionSnapshot?> { sessionStream(id, bufferingPolicy: .bufferingNewest(1)) }
    private func sessionStream(_ id: String, bufferingPolicy: AsyncStream<AirTTYSessionSnapshot?>.Continuation.BufferingPolicy) -> AsyncStream<AirTTYSessionSnapshot?> {
        let subscription = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: AirTTYSessionSnapshot?.self, bufferingPolicy: bufferingPolicy)
        sessionListeners[id, default: [:]][subscription] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(subscription, sessionID: id) } }
        continuation.yield(current.sessions[id])
        return stream
    }

    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    private func removeListener(_ id: UUID, sessionID: String) {
        sessionListeners[sessionID]?.removeValue(forKey: id)
        if sessionListeners[sessionID]?.isEmpty == true { sessionListeners.removeValue(forKey: sessionID) }
    }
}
