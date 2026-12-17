import Foundation

public actor ConnectionEventStore {
    private struct PendingSnapshot {
        let epoch: String
        var state = ConnectionEventState()
        var stateIDs: Set<String> = []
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
    private var providerWaiters: [UUID: AsyncStream<String>.Continuation] = [:]
    var provider = AirTTYProviderRegistry()
    private var eventResponse: AirTTYHTTPResponse?
    private var refreshSnapshot = false
    private var sessionsMissingFromSnapshot: Set<String> = []
    private var sftpWaiters: [UUID: AirTTYSFTPWaiter] = [:]
    private var revision: UInt64 = 0
    private var routeSequence: UInt64 = 0
    private let http: AirTTYConnectionHTTP?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var retryDelay = initialRetryDelay
    private var reader: Task<Void, Never>?
    private var protocolObserver: Task<Void, Never>?
    private var stopped = false
    var listeners: [UUID: AsyncStream<ConnectionEventState>.Continuation] = [:]
    private var linkEdgeSubscribers: [UUID: AirTTYLinkEdgeLatch] = [:]
    private var observers: [String: [UUID: AsyncStream<AirTTYSessionObservation>.Continuation]] = [:]
    var sessionListeners: [String: [UUID: AsyncStream<AirTTYSessionSnapshot?>.Continuation]] = [:]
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
        provider.disconnect()
        providerWaiters.values.forEach { $0.finish() }
        protocolObserver?.cancel()
        reader?.cancel()
        eventResponse?.close()
        observers.values.forEach { group in group.values.forEach { $0.finish() } }
        listeners.values.forEach { $0.finish() }
        linkEdgeSubscribers.values.forEach { $0.cancel(notifyStore: false) }
        sessionListeners.values.forEach { group in group.values.forEach { $0.finish() } }
        sftpWaiters.values.forEach { $0.finish() }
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
        invalidateProviderRequests()
        sftpWaiters.values.forEach { $0.finish() }
        sftpWaiters.removeAll()
        protocolObserver?.cancel()
        protocolObserver = nil
        clearReader()
    }

    private func handleProtocolState(_ state: AirTTYControlProtocolState) {
        guard !stopped, !Task.isCancelled, let http else { return }
        switch state {
        case .upgradeRequired(let error):
            stopForUpgrade(error)
        case .compatible(let hello), .degraded(let hello):
            for (key, waiter) in sftpWaiters where waiter.checkpoint.epoch != hello.instanceId {
                waiter.fail(AirTTYSFTPWaiter.disconnected)
                sftpWaiters.removeValue(forKey: key)
            }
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
                    } directed: { [weak self] event, epoch in
                        guard let self else { throw CancellationError() }
                        try await self.receive(event, epoch: epoch)
                    }
                } catch is CancellationError {
                    return
                } catch let error as AirTTYConnError where error.code == .upgradeRequired {
                    await self?.stopForUpgrade(error)
                    return
                } catch let invalid as AirTTYInvalidStateEvent {
                    await self?.failSFTP(sessionID: invalid.sessionID)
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
        closeProvider()
        current.prompts.removeAll()
        current.directedRequests.removeAll()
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
        removeProviderPrompts(provider.changeEpoch(to: epoch))
        eventResponse = response
        for waiter in providerWaiters.values { waiter.yield(epoch); waiter.finish() }
        providerWaiters.removeAll()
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
                if case .state(let state) = event.payload, pending?.stateIDs.insert(state.sessionID).inserted == false {
                    throw AirTTYInvalidStateEvent(sessionID: state.sessionID)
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
        // Drop work owned by this stream. New requests waiting for registration
        // keep their original deadline across retries until connected or stopped.
        provider.disconnect()
        current.prompts.removeAll()
        current.directedRequests.removeAll()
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
        if case .ptySessionRemoved(let removed) = payload {
            bindProvider(.pty(removed.ptySessionID), to: nil)
        }
        var state = current
        if case .state(let event) = payload {
            sessionsMissingFromSnapshot.remove(event.sessionID)
        }
        state.apply(payload, routeSequence: &routeSequence)
        replace(with: state)
    }

    @discardableResult
    func registerPromptRequest(
        _ id: String, target: AirTTYConnectionTarget?, snapshot: AirTTYAuthSnapshot? = nil, context: AirTTYConnectionRequestContext
    ) -> AirTTYPromptRequest? {
        let previous = current.promptRequests[id]
        current.promptRequests[id] = .init(context: context, target: target, snapshot: snapshot)
        return previous
    }

    func finishPromptRequest(_ id: String, restoring previous: AirTTYPromptRequest? = nil) {
        if let previous { current.promptRequests[id] = previous }
        else { current.promptRequests.removeValue(forKey: id) }
    }

    func replace(with replacement: ConnectionEventState) {
        var state = replacement
        state.promptRequests = current.promptRequests
        for (id, request) in current.promptRequests {
            switch state.sessions[id]?.state.phase {
            case .closed, .failed:
                state.promptRequests.removeValue(forKey: id)
            case .reconnecting, .connected:
                guard request.context.source == .foreground || request.context.confirmation != nil else { continue }
                state.promptRequests[id] = .init(
                    context: .init(source: .background, owner: request.context.owner),
                    target: request.target, snapshot: request.snapshot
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
        updateSFTPWaiters()
    }

    func registerSFTP(_ id: String, epoch: String) -> AirTTYSFTPWaiter {
        let checkpoint = AirTTYSFTPEventCheckpoint(epoch: epoch, subscription: subscription, snapshot: snapshotVersion)
        let waiter = AirTTYSFTPWaiter(sessionID: id, checkpoint: checkpoint, boundary: .ready)
        sftpWaiters[waiter.key] = waiter
        updateSFTPWaiters()
        return waiter
    }

    func unregisterSFTP(_ key: UUID) { sftpWaiters.removeValue(forKey: key)?.finish() }

    func waitForSFTPEnd(_ id: String, checkpoint: AirTTYSFTPEventCheckpoint) async throws {
        try Task.checkCancellation()
        let waiter = AirTTYSFTPWaiter(sessionID: id, checkpoint: checkpoint, boundary: .end)
        sftpWaiters[waiter.key] = waiter
        defer { unregisterSFTP(waiter.key) }
        updateSFTPWaiters()
        _ = try await waiter.wait()
    }

    private func failSFTP(sessionID: String) {
        for (key, waiter) in sftpWaiters where waiter.sessionID == sessionID {
            waiter.fail(AirTTYConnectionHTTP.protocolError("Invalid SFTP state"))
            sftpWaiters.removeValue(forKey: key)
        }
    }

    private func updateSFTPWaiters() {
        for (key, waiter) in sftpWaiters {
            let id = waiter.sessionID
            // A snapshot from a subscription already in flight at upgrade may predate the ticket.
            let missing = sessionsMissingFromSnapshot.contains(id) ||
                (current.sessions[id] == nil && latestSnapshotSubscription > waiter.checkpoint.subscription)
            if waiter.observe(current, missing: missing) { sftpWaiters.removeValue(forKey: key) }
        }
        refreshAmbiguousSFTPSnapshot()
    }

    private func refreshAmbiguousSFTPSnapshot() {
        guard !refreshSnapshot, pending == nil, latestSnapshotSubscription == subscription else { return }
        let ambiguous = sftpWaiters.values.contains { waiter in
            current.sessions[waiter.sessionID] == nil && snapshotVersion > waiter.checkpoint.snapshot
        }
        guard ambiguous else { return }
        // Recapture after registration since the overlapping snapshot may predate the ticket.
        if let eventResponse {
            refreshSnapshot = true
            eventResponse.close()
        } else {
            cursor = nil
        }
    }
}

extension ConnectionEventStore {
    private func closeProvider() {
        provider.disconnect()
        providerWaiters.values.forEach { $0.finish() }
        providerWaiters.removeAll()
    }

    var activeProviderEpoch: String? {
        stopped ? nil : eventResponse?.headers["airtty-event-epoch"]
    }

    /// The HTTP headers commit registration. Public snapshot replay need not finish before the POST.
    func providerEpoch() async throws -> String {
        if let error = current.protocolError { throw error }
        guard !stopped else { throw CancellationError() }
        if let epoch = activeProviderEpoch { return epoch }
        let key = UUID()
        let (stream, continuation) = AsyncStream<String>.makeStream()
        providerWaiters[key] = continuation
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            continuation.finish()
        }
        defer { timeout.cancel(); providerWaiters[key] = nil }
        for await epoch in stream { return epoch }
        try Task.checkCancellation()
        if let error = current.protocolError { throw error }
        throw AirTTYConnError.authRequired(.transportUnavailable, message: "Provider event stream unavailable")
    }

    private func receive(_ event: AirTTYProviderEvent, epoch: String) throws {
        try Task.checkCancellation()
        guard pending == nil, current.link == .up(epoch: epoch), let http else {
            throw AirTTYConnectionHTTP.protocolError("Directed event outside live provider stream")
        }
        switch event {
        case .credential(let prompt):
            provider.pull(prompt, epoch: epoch, http: http)
        case .interactive(let prompt, let selection):
            guard let request = provider.select(prompt, selection: selection, epoch: epoch) else { return }
            current.directedRequests[prompt.id] = .init(
                context: .init(source: request.context.source, owner: request.context.owner,
                               confirmation: provider.confirmation(prompt.id)),
                target: request.target, snapshot: request.snapshot
            )
            apply(.prompt(prompt))
        case .closed(let event):
            provider.closed(event)
            // Recovery has no authResult. Bound answered candidates independently
            // of the business, including when the initial result arrives late.
            if provider.retainedCandidate(event.promptID) { scheduleExpiry(event.promptID) }
            if current.prompts[event.promptID] != nil { apply(.promptClosed(event)) }
        case .result(let result):
            provider.confirm(result, epoch: epoch)
        }
    }
}
