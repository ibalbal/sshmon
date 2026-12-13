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

    fileprivate mutating func apply(_ payload: AirTTYSSEEventPayload, routeSequence: inout UInt64) {
        switch payload {
        case .prompt(let prompt):
            removePromptNotices(for: prompt.sessionID)
            prompts[prompt.id] = prompt
        case .promptClosed(let closed):
            prompts.removeValue(forKey: closed.promptID)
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

struct AirTTYSFTPEventCheckpoint: Sendable {
    let subscription: UInt64
    let snapshot: UInt64
}

public actor ConnectionEventStore {
    private struct PendingSnapshot {
        let epoch: String
        var state = ConnectionEventState()
    }

    private struct SFTPWaiter {
        let sessionID: String
        let checkpoint: AirTTYSFTPEventCheckpoint
        let completion: AsyncStream<Result<Void, AirTTYConnError>>.Continuation
    }

    private static let initialRetryDelay: Duration = .milliseconds(250)
    private static let maximumRetryDelay: Duration = .seconds(5)
    public private(set) var current = ConnectionEventState()
    var lastEventID: String? { cursor?.rawValue }
    private var subscription: UInt64 = 1
    private var cursor: AirTTYEventCursor?
    private var pending: PendingSnapshot?
    private var latestSnapshotSubscription: UInt64 = 0
    private var snapshotVersion: UInt64 = 0
    private var eventResponse: AirTTYHTTPResponse?
    private var refreshSnapshot = false
    private var sessionsMissingFromSnapshot: Set<String> = []
    private var sftpWaiters: [UUID: SFTPWaiter] = [:]
    private var revision: UInt64 = 0
    private var routeSequence: UInt64 = 0
    private let http: AirTTYConnectionHTTP?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var retryDelay = initialRetryDelay
    private var reader: Task<Void, Never>?
    private var protocolObserver: Task<Void, Never>?
    private var stopped = false
    private var listeners: [UUID: AsyncStream<ConnectionEventState>.Continuation] = [:]
    private var linkEdgeSubscribers: [UUID: AirTTYLinkEdgeLatch] = [:]
    private var observers: [String: [UUID: AsyncStream<AirTTYSessionObservation>.Continuation]] = [:]
    private var sessionListeners: [String: [UUID: AsyncStream<AirTTYSessionSnapshot?>.Continuation]] = [:]
    private var appliedEventObserver: (@Sendable (AirTTYSSEEventEnvelope) -> Void)?

    public init() {
        http = nil
        sleep = { try await Task.sleep(for: $0) }
    }

    init(
        http: AirTTYConnectionHTTP,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.http = http
        self.sleep = sleep
    }

    deinit {
        protocolObserver?.cancel()
        reader?.cancel()
        eventResponse?.close()
        observers.values.forEach { group in group.values.forEach { $0.finish() } }
        listeners.values.forEach { $0.finish() }
        linkEdgeSubscribers.values.forEach { $0.cancel(notifyStore: false) }
        sessionListeners.values.forEach { group in group.values.forEach { $0.finish() } }
        sftpWaiters.values.forEach { $0.completion.finish() }
    }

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

    func observeAppliedEvents(_ observer: (@Sendable (AirTTYSSEEventEnvelope) -> Void)?) { appliedEventObserver = observer }

    func observation(_ id: String) -> AirTTYSessionObservation {
        AirTTYSessionObservation(revision: revision, snapshot: current.sessions[id])
    }

    func observeSession(_ id: String) -> AsyncStream<AirTTYSessionObservation> {
        let subscription = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: AirTTYSessionObservation.self, bufferingPolicy: .bufferingNewest(1))
        observers[id, default: [:]][subscription] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(subscription, sessionID: id) } }
        continuation.yield(observation(id))
        return stream
    }

    func subscribeLinkEdges(onProtocolError: (@Sendable (AirTTYConnError) -> Void)? = nil) -> AirTTYLinkEdgeLatch {
        let id = UUID()
        let latch = AirTTYLinkEdgeLatch(
            initialLink: current.link, initialError: current.protocolError, onProtocolError: onProtocolError,
            onCancel: { [weak self] in Task { await self?.removeLinkEdgeSubscriber(id) } }
        )
        linkEdgeSubscribers[id] = latch
        latch.fireInitialProtocolErrorIfNeeded()
        return latch
    }

    private func removeLinkEdgeSubscriber(_ id: UUID) { linkEdgeSubscribers.removeValue(forKey: id) }
    private func removeObserver(_ id: UUID, sessionID: String) {
        observers[sessionID]?.removeValue(forKey: id)
        if observers[sessionID]?.isEmpty == true { observers.removeValue(forKey: sessionID) }
    }
    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    private func removeListener(_ id: UUID, sessionID: String) {
        sessionListeners[sessionID]?.removeValue(forKey: id)
        if sessionListeners[sessionID]?.isEmpty == true { sessionListeners.removeValue(forKey: sessionID) }
    }

    func start() async {
        guard !stopped, protocolObserver == nil, let http else { return }
        let updates = await http.negotiator.updates()
        guard !stopped, protocolObserver == nil else { return }
        protocolObserver = Task { [weak self] in
            for await state in updates {
                guard !Task.isCancelled, await self?.handleProtocolState(state) != nil else { return }
            }
        }
        startReader(http: http)
    }

    func stop() {
        stopped = true
        protocolObserver?.cancel()
        protocolObserver = nil
        clearReader()
    }

    private func handleProtocolState(_ state: AirTTYControlProtocolState) {
        guard !stopped, !Task.isCancelled, let http else { return }
        switch state {
        case .upgradeRequired(let error):
            stopForUpgrade(error)
        case .compatible, .degraded:
            if current.protocolError != nil {
                var next = current
                next.protocolError = nil
                replace(with: next)
            }
            if reader == nil {
                retryDelay = Self.initialRetryDelay
                subscription &+= 1
                startReader(http: http)
            }
        case .unnegotiated, .negotiating, .unreachable:
            break
        }
    }

    private func startReader(http: AirTTYConnectionHTTP) {
        guard !stopped, reader == nil else { return }
        let sleep = self.sleep
        reader = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                let lastEventID = await self?.lastEventID
                // The weak capture in the callback lets the connection close when the store is released.
                do {
                    try await http.events(lastEventID: lastEventID) { [weak self] response, epoch in
                        await self?.connected(response, epoch: epoch)
                    } receive: { [weak self] event in
                        guard let self else { throw CancellationError() }
                        try await self.apply(event)
                    }
                } catch is CancellationError {
                    return
                } catch let error as AirTTYConnError where error.code == .upgradeRequired {
                    await self?.stopForUpgrade(error)
                    return
                } catch {
                    // The last committed cursor remains usable after a transport or decoding failure.
                }
                if Task.isCancelled { return }
                // Another request can publish an upgrade while SSE is open.
                if case .upgradeRequired(let failure) = await http.negotiator.state {
                    await self?.stopForUpgrade(failure)
                    return
                }
                guard let delay = await self?.retryAfterDisconnect() else { return }
                do { try await sleep(delay) } catch { return }
                await self?.beginRetry()
            }
        }
    }

    private func clearReader() {
        reader?.cancel(); reader = nil
        eventResponse?.close(); eventResponse = nil
        pending = nil
    }

    private func stopForUpgrade(_ error: AirTTYConnError) {
        guard !Task.isCancelled else { return }
        clearReader(); cursor = nil; refreshSnapshot = false
        guard current.link != .down || current.protocolError != error else { return }
        var state = current
        state.link = .down; state.protocolError = error
        replace(with: state)
    }

    private func beginRetry() { guard !Task.isCancelled else { return }; subscription &+= 1 }

    private func connected(_ response: AirTTYHTTPResponse, epoch: String) {
        guard !Task.isCancelled else { response.close(); return }
        eventResponse = response
        retryDelay = Self.initialRetryDelay
        if cursor?.epoch == epoch { updateLink(.up(epoch: epoch)) } else { cursor = nil }
    }

    private func retryAfterDisconnect() -> Duration? {
        guard !Task.isCancelled else { return nil }
        disconnected()
        eventResponse = nil
        if refreshSnapshot { refreshSnapshot = false; cursor = nil }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maximumRetryDelay)
        return delay
    }

    func apply(_ event: AirTTYSSEEventEnvelope) throws {
        try Task.checkCancellation()
        let incoming = event.cursor
        switch event.payload {
        case .snapshot(let boundary):
            guard boundary.epoch == incoming.epoch, incoming.sequence == 0 else {
                throw AirTTYConnectionHTTP.protocolError("Invalid SSE snapshot start")
            }
            pending = PendingSnapshot(epoch: boundary.epoch)
            cursor = nil
        case .snapshotEnd(let boundary):
            guard let pending, pending.epoch == boundary.epoch, pending.epoch == incoming.epoch else {
                throw AirTTYConnectionHTTP.protocolError("Unmatched SSE snapshot end")
            }
            var state = pending.state
            state.link = .up(epoch: boundary.epoch)
            sessionsMissingFromSnapshot.subtract(state.sessions.keys)
            for (id, previous) in current.sessions where state.sessions[id] == nil {
                if previous.state.phase != .closed && previous.state.phase != .failed {
                    sessionsMissingFromSnapshot.insert(id)
                }
                let terminal = previous.state.phase == .closed ? previous.state : .closed(error: previous.state.error)
                state.sessions[id] = AirTTYSessionSnapshot(state: terminal)
            }
            self.pending = nil
            cursor = incoming
            latestSnapshotSubscription = subscription
            snapshotVersion &+= 1
            replace(with: state)
        default:
            if let epoch = pending?.epoch {
                guard incoming.epoch == epoch, incoming.sequence == 0 else {
                    throw AirTTYConnectionHTTP.protocolError("Invalid SSE snapshot entry")
                }
                pending?.state.apply(event.payload, routeSequence: &routeSequence)
                appliedEventObserver?(event)
                return
            }
            guard let cursor, cursor.epoch == incoming.epoch else {
                self.cursor = nil
                throw AirTTYConnectionHTTP.protocolError("SSE epoch changed without a snapshot")
            }
            guard incoming.sequence > cursor.sequence else { return }
            self.cursor = incoming
            apply(event.payload)
        }
        appliedEventObserver?(event)
    }

    func disconnected() {
        if pending != nil {
            pending = nil
            cursor = nil
        }
        if current.link != .down { updateLink(.down) }
    }

    func updateLink(_ link: AirTTYDaemonLink) {
        var state = current
        state.link = link
        replace(with: state)
    }

    func apply(_ payload: AirTTYSSEEventPayload) {
        var state = current
        if case .state(let event) = payload {
            sessionsMissingFromSnapshot.remove(event.sessionID)
        }
        state.apply(payload, routeSequence: &routeSequence)
        replace(with: state)
    }

    func registerPromptRequest(_ id: String, target: AirTTYTarget?, context: AirTTYConnectionRequestContext) {
        current.promptRequests[id] = .init(context: context, target: target)
    }

    func finishPromptRequest(_ id: String) {
        current.promptRequests.removeValue(forKey: id)
    }

    func replace(with replacement: ConnectionEventState) {
        var state = replacement
        state.promptRequests = current.promptRequests
        for (id, request) in current.promptRequests {
            switch state.sessions[id]?.state.phase {
            case .closed, .failed:
                state.promptRequests.removeValue(forKey: id)
            case .reconnecting, .connected:
                guard request.context.source == .foreground else { continue }
                state.promptRequests[id] = .init(
                    context: .init(source: .background, owner: request.context.owner), target: request.target
                )
            default:
                break
            }
        }
        let previous = current
        revision &+= 1
        current = state
        // Latch link recovery edges & fatal protocolError BEFORE lossy `.bufferingNewest(16)` delivery (Clause 9).
        for latch in linkEdgeSubscribers.values { latch.observe(link: state.link, protocolError: state.protocolError) }
        for (id, group) in observers where state.sessions[id] != previous.sessions[id] {
            for continuation in group.values { continuation.yield(observation(id)) }
        }
        for continuation in listeners.values { continuation.yield(state) }
        for (id, group) in sessionListeners where state.sessions[id] != previous.sessions[id] {
            for continuation in group.values { continuation.yield(state.sessions[id]) }
        }
        for (id, waiter) in sftpWaiters {
            if let result = sftpEnd(waiter.sessionID, checkpoint: waiter.checkpoint) {
                waiter.completion.yield(result)
                waiter.completion.finish()
                sftpWaiters.removeValue(forKey: id)
            }
        }
        refreshAmbiguousSFTPSnapshot()
    }

    var sftpCheckpoint: AirTTYSFTPEventCheckpoint {
        AirTTYSFTPEventCheckpoint(subscription: subscription, snapshot: snapshotVersion)
    }

    func waitForSFTPEnd(_ id: String, checkpoint: AirTTYSFTPEventCheckpoint) async throws {
        try Task.checkCancellation()
        if let result = sftpEnd(id, checkpoint: checkpoint) {
            return try result.get()
        }
        let key = UUID()
        let (stream, completion) = AsyncStream.makeStream(
            of: Result<Void, AirTTYConnError>.self, bufferingPolicy: .bufferingNewest(1)
        )
        sftpWaiters[key] = SFTPWaiter(sessionID: id, checkpoint: checkpoint, completion: completion)
        refreshAmbiguousSFTPSnapshot()
        defer { sftpWaiters.removeValue(forKey: key) }
        for await result in stream {
            return try result.get()
        }
        throw CancellationError()
    }

    private func sftpEnd(_ id: String, checkpoint: AirTTYSFTPEventCheckpoint) -> Result<Void, AirTTYConnError>? {
        if let error = current.protocolError { return .failure(error) }
        let state = current.sessions[id]?.state
        // A snapshot from the subscription already in flight at upgrade may predate the ticket.
        let missingSession = sessionsMissingFromSnapshot.contains(id) ||
            (state == nil && latestSnapshotSubscription > checkpoint.subscription)
        let disconnected = AirTTYConnError(code: .daemonUnavailable, message: "SFTP connection ended", stage: .channel)
        if missingSession { return .failure(disconnected) }
        if state?.phase == .failed { return .failure(state?.error ?? disconnected) }
        guard state?.phase == .closed else { return nil }
        return state?.error.map { .failure($0) } ?? .success(())
    }

    private func refreshAmbiguousSFTPSnapshot() {
        guard !refreshSnapshot, pending == nil, latestSnapshotSubscription == subscription else { return }
        let ambiguous = sftpWaiters.values.contains { waiter in
            current.sessions[waiter.sessionID] == nil && snapshotVersion > waiter.checkpoint.snapshot
        }
        guard ambiguous else { return }
        // This snapshot may have been captured before the ticket or after its terminal
        // event aged out of the snapshot. Request a snapshot taken after the fd ended.
        if let eventResponse {
            refreshSnapshot = true
            eventResponse.close()
        } else {
            cursor = nil
        }
    }
}
