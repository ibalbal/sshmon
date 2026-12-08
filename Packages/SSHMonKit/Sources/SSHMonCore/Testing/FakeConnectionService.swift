#if DEBUG
import Foundation

// MARK: - Internal Synchronization & Stream Helpers

extension NSLock {
    func airttySync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

func airttyPopFirst<T>(_ queue: inout [T]) -> T? {
    queue.isEmpty ? nil : queue.removeFirst()
}

struct FakeStreamHub<Element: Sendable> {
    let replayLatest: Bool
    var pending: [Element] = []
    var latest: Element?
    var continuations: [UInt64: AsyncStream<Element>.Continuation] = [:]
    var finished = false

    init(replayLatest: Bool = false) {
        self.replayLatest = replayLatest
    }

    mutating func enqueue(_ items: [Element]) -> [AsyncStream<Element>.Continuation] {
        guard !finished, !items.isEmpty else { return [] }
        latest = items.last
        if continuations.isEmpty {
            pending.append(contentsOf: items)
            return []
        }
        return Array(continuations.values)
    }

    mutating func subscribe(_ continuation: AsyncStream<Element>.Continuation, id: UInt64) -> ([Element], Bool) {
        let toYield: [Element]
        if !pending.isEmpty {
            toYield = pending
            pending.removeAll()
        } else if replayLatest, let latest {
            toYield = [latest]
        } else {
            toYield = []
        }
        if finished { return (toYield, true) }
        continuations[id] = continuation
        return (toYield, false)
    }

    mutating func finish() -> [AsyncStream<Element>.Continuation] {
        finished = true
        let all = Array(continuations.values)
        continuations.removeAll()
        return all
    }
}

// MARK: - FakeConnectionService

/// `ConnectionService` 的 `#if DEBUG` 内存测试替身，支持脚本化路由、输出、状态、提示与错误注入。
public final class FakeConnectionService: ConnectionService, @unchecked Sendable {
    public struct OpenedPTYRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYTarget
        public let size: TerminalSize
        public let term: String
        public let resume: AirTTYPTYResume?
        public let interactive: Bool

        public init(sessionID: String, target: AirTTYTarget, size: TerminalSize, term: String, resume: AirTTYPTYResume? = nil, interactive: Bool = true) {
            self.sessionID = sessionID; self.target = target; self.size = size
            self.term = term; self.resume = resume; self.interactive = interactive
        }
    }

    public struct OpenedExecRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYTarget
        public let command: String
        public let timeoutSeconds: Int
        public let interactive: Bool

        public init(sessionID: String, target: AirTTYTarget, command: String, timeoutSeconds: Int = AirTTYConnectionWireConstants.execDefaultTimeoutSeconds, interactive: Bool = true) {
            self.sessionID = sessionID; self.target = target; self.command = command
            self.timeoutSeconds = timeoutSeconds; self.interactive = interactive
        }
    }

    public struct OpenedSFTPRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYTarget
        public let interactive: Bool

        public init(sessionID: String, target: AirTTYTarget, interactive: Bool = true) {
            self.sessionID = sessionID; self.target = target; self.interactive = interactive
        }
    }

    public struct OpenedMonitorRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYTarget
        public let options: AirTTYMonitorOptions
        public let interactive: Bool

        public init(sessionID: String, target: AirTTYTarget, options: AirTTYMonitorOptions = AirTTYMonitorOptions(), interactive: Bool = true) {
            self.sessionID = sessionID; self.target = target; self.options = options; self.interactive = interactive
        }
    }

    public struct RecordedForwardSync: Equatable, Sendable {
        public let serverID: String
        public let target: AirTTYTarget?
        public let rules: [ForwardSpec]
        public let sessionID: String?
        public let interactive: Bool

        public init(serverID: String, target: AirTTYTarget?, rules: [ForwardSpec], sessionID: String? = nil, interactive: Bool = true) {
            self.serverID = serverID; self.target = target; self.rules = rules
            self.sessionID = sessionID; self.interactive = interactive
        }
    }

    public struct RecordedPromptAnswer: Equatable, Sendable {
        public let promptID: String
        public let answer: AirTTYPromptAnswer

        public init(promptID: String, answer: AirTTYPromptAnswer) {
            self.promptID = promptID; self.answer = answer
        }
    }

    public struct ScriptedPTYMetadata: Equatable, Sendable {
        public let ptySessionID: String?
        public let resumed: Bool
        public let detachOffset: UInt64
        public let exitCode: Int32?

        public init(ptySessionID: String? = nil, resumed: Bool = false, detachOffset: UInt64 = 0, exitCode: Int32? = 0) {
            self.ptySessionID = ptySessionID; self.resumed = resumed
            self.detachOffset = detachOffset; self.exitCode = exitCode
        }
    }

    public enum Operation: Hashable, Sendable {
        case plan, openPTY, openExec, openSFTP, openMonitor
        case syncForwards, forwardStatuses, respond, reconnectNow, evictIdle
    }

    private struct ExecResult { let stdout: [Data]; let stderr: [Data]; let exitCode: Int32 }

    private struct State {
        var nextSessionNumber = 1
        var scriptedPlans: [Result<AirTTYRoutePlan, any Error>] = []
        var scriptedRoutes: [AirTTYRoute] = []
        var scriptedPTYOutputs: [[Data]] = []
        var scriptedPTYMetadata: [ScriptedPTYMetadata] = []
        var scriptedExecResults: [ExecResult] = []
        var scriptedSFTPReads: [[Data]] = []
        var scriptedMonitorLines: [[String]] = []
        var scriptedForwardSyncResults: [Result<[AirTTYForwardStatus], any Error>] = []
        var scriptedForwardStatusResults: [Result<[AirTTYForwardStatus], any Error>] = []
        var scriptedEvictResults: [Result<Int, any Error>] = []
        var scriptedErrors: [Operation: [any Error]] = [:]
        var promptHub = FakeStreamHub<AirTTYPrompt>(replayLatest: false)
        var promptClosedHub = FakeStreamHub<AirTTYPromptClosedEvent>(replayLatest: false)
        var routeHubs: [String: FakeStreamHub<AirTTYRoute>] = [:]
        var stateHubs: [String: FakeStreamHub<AirTTYSessionState>] = [:]
        var storedForwards: [String: [AirTTYForwardStatus]] = [:]
        var plannedTargets: [AirTTYTarget] = []
        var openedPTYRequests: [OpenedPTYRequest] = []
        var openedExecRequests: [OpenedExecRequest] = []
        var openedSFTPRequests: [OpenedSFTPRequest] = []
        var openedMonitorRequests: [OpenedMonitorRequest] = []
        var recordedForwardSyncs: [RecordedForwardSync] = []
        var recordedForwardStatusQueries: [String?] = []
        var recordedPromptAnswers: [RecordedPromptAnswer] = []
        var recordedReconnectSessionIDs: [String] = []
        var recordedEvictServerIDs: [String] = []
        var recordedEnvironmentEvents: [AirTTYEnvironmentEvent] = []
        var ptyHandles: [String: FakePTYHandle] = [:]
        var execHandles: [String: FakeExecHandle] = [:]
        var sftpHandles: [String: FakeSFTPHandle] = [:]
        var monitorHandles: [String: FakeMonitorHandle] = [:]

        mutating func nextSessionID() -> String {
            defer { nextSessionNumber += 1 }
            return "fake-session-\(nextSessionNumber)"
        }

        mutating func popError(for operation: Operation) -> (any Error)? {
            guard var queue = scriptedErrors[operation], !queue.isEmpty else { return nil }
            let error = queue.removeFirst()
            scriptedErrors[operation] = queue.isEmpty ? nil : queue
            return error
        }
    }

    public let fakeTrust: FakeTrustService
    public let fakePreferences: FakeConnectionPreferencesService
    public let fakeMaintenance: FakeConnectionMaintenanceService
    public var trust: any TrustService { fakeTrust }
    public var preferences: any ConnectionPreferencesService { fakePreferences }
    public var maintenance: any ConnectionMaintenanceService { fakeMaintenance }

    private let defaultRoute: AirTTYRoute
    private let lock = NSLock()
    private var nextSubscriberID: UInt64 = 1
    private var state = State()

    public init(
        defaultRoute: AirTTYRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 10, bypassTUN: false, observedAt: Date(timeIntervalSince1970: 1_765_171_200)),
        trust: FakeTrustService = FakeTrustService(),
        preferences: FakeConnectionPreferencesService = FakeConnectionPreferencesService(),
        maintenance: FakeConnectionMaintenanceService = FakeConnectionMaintenanceService()
    ) {
        self.defaultRoute = defaultRoute; self.fakeTrust = trust
        self.fakePreferences = preferences; self.fakeMaintenance = maintenance
    }

    // MARK: Inspection Getters

    public var plannedTargets: [AirTTYTarget] { lock.airttySync { state.plannedTargets } }
    public var openedPTYRequests: [OpenedPTYRequest] { lock.airttySync { state.openedPTYRequests } }
    public var openedExecRequests: [OpenedExecRequest] { lock.airttySync { state.openedExecRequests } }
    public var openedSFTPRequests: [OpenedSFTPRequest] { lock.airttySync { state.openedSFTPRequests } }
    public var openedSFTPTargets: [AirTTYTarget] { lock.airttySync { state.openedSFTPRequests.map(\.target) } }
    public var openedMonitorRequests: [OpenedMonitorRequest] { lock.airttySync { state.openedMonitorRequests } }
    public var openedMonitorTargets: [AirTTYTarget] { lock.airttySync { state.openedMonitorRequests.map(\.target) } }
    public var recordedForwardSyncs: [RecordedForwardSync] { lock.airttySync { state.recordedForwardSyncs } }
    public var recordedForwardStatusQueries: [String?] { lock.airttySync { state.recordedForwardStatusQueries } }
    public var recordedPromptAnswers: [RecordedPromptAnswer] { lock.airttySync { state.recordedPromptAnswers } }
    public var recordedReconnectSessionIDs: [String] { lock.airttySync { state.recordedReconnectSessionIDs } }
    public var recordedEvictServerIDs: [String] { lock.airttySync { state.recordedEvictServerIDs } }
    public var recordedEnvironmentEvents: [AirTTYEnvironmentEvent] { lock.airttySync { state.recordedEnvironmentEvents } }
    public var ptyHandles: [String: FakePTYHandle] { lock.airttySync { state.ptyHandles } }
    public var execHandles: [String: FakeExecHandle] { lock.airttySync { state.execHandles } }
    public var sftpHandles: [String: FakeSFTPHandle] { lock.airttySync { state.sftpHandles } }
    public var monitorHandles: [String: FakeMonitorHandle] { lock.airttySync { state.monitorHandles } }

    // MARK: Scripting

    public func scriptPlans(_ plans: [Result<AirTTYRoutePlan, any Error>]) { lock.airttySync { state.scriptedPlans.append(contentsOf: plans) } }
    public func scriptRoutes(_ routes: [AirTTYRoute]) { lock.airttySync { state.scriptedRoutes.append(contentsOf: routes) } }
    public func scriptPTYOutputs(_ sessions: [[Data]]) { lock.airttySync { state.scriptedPTYOutputs.append(contentsOf: sessions) } }
    public func scriptPTYOutputStrings(_ sessions: [[String]]) { scriptPTYOutputs(sessions.map { $0.map { Data($0.utf8) } }) }
    public func scriptPTYMetadata(_ metadata: [ScriptedPTYMetadata]) { lock.airttySync { state.scriptedPTYMetadata.append(contentsOf: metadata) } }
    public func scriptExecResults(_ results: [(stdout: [Data], stderr: [Data], exitCode: Int32)]) {
        lock.airttySync { state.scriptedExecResults.append(contentsOf: results.map { ExecResult(stdout: $0.stdout, stderr: $0.stderr, exitCode: $0.exitCode) }) }
    }
    public func scriptSFTPReads(_ sessions: [[Data]]) { lock.airttySync { state.scriptedSFTPReads.append(contentsOf: sessions) } }
    public func scriptMonitorLines(_ sessions: [[String]]) { lock.airttySync { state.scriptedMonitorLines.append(contentsOf: sessions) } }
    public func scriptForwardSyncResults(_ results: [Result<[AirTTYForwardStatus], any Error>]) { lock.airttySync { state.scriptedForwardSyncResults.append(contentsOf: results) } }
    public func scriptForwardStatusResults(_ results: [Result<[AirTTYForwardStatus], any Error>]) { lock.airttySync { state.scriptedForwardStatusResults.append(contentsOf: results) } }
    public func scriptEvictResults(_ results: [Result<Int, any Error>]) { lock.airttySync { state.scriptedEvictResults.append(contentsOf: results) } }
    public func scriptErrors(_ errors: [any Error], for operation: Operation) { lock.airttySync { state.scriptedErrors[operation, default: []].append(contentsOf: errors) } }
    public func enqueueError(_ error: any Error, for operation: Operation) { lock.airttySync { state.scriptedErrors[operation, default: []].append(error) } }

    public func scriptPrompts(_ prompts: [AirTTYPrompt]) {
        for cont in lock.airttySync({ state.promptHub.enqueue(prompts) }) { for item in prompts { cont.yield(item) } }
    }
    public func emitPrompt(_ prompt: AirTTYPrompt) { scriptPrompts([prompt]) }
    public func finishPrompts() { lock.airttySync { state.promptHub.finish() }.forEach { $0.finish() } }

    public func scriptPromptClosed(_ events: [AirTTYPromptClosedEvent]) {
        for cont in lock.airttySync({ state.promptClosedHub.enqueue(events) }) { for item in events { cont.yield(item) } }
    }
    public func emitPromptClosed(_ event: AirTTYPromptClosedEvent) { scriptPromptClosed([event]) }
    public func finishPromptClosed() { lock.airttySync { state.promptClosedHub.finish() }.forEach { $0.finish() } }

    public func scriptRouteUpdates(_ routes: [AirTTYRoute], forSession sessionID: String) {
        let conts = lock.airttySync { state.routeHubs[sessionID, default: FakeStreamHub(replayLatest: true)].enqueue(routes) }
        for cont in conts { for route in routes { cont.yield(route) } }
    }
    public func emitRouteUpdate(_ route: AirTTYRoute, forSession sessionID: String) {
        let handles = lock.airttySync { (state.ptyHandles[sessionID], state.execHandles[sessionID], state.sftpHandles[sessionID], state.monitorHandles[sessionID]) }
        if let h = handles.0, !h.isClosed { h.updateRoute(route) }
        if let h = handles.1, !h.isClosed { h.updateRoute(route) }
        if let h = handles.2, !h.isClosed { h.updateRoute(route) }
        if let h = handles.3, !h.isClosed { h.updateRoute(route) }
        scriptRouteUpdates([route], forSession: sessionID)
    }
    public func finishRouteUpdates(forSession sessionID: String) {
        lock.airttySync { state.routeHubs[sessionID, default: FakeStreamHub(replayLatest: true)].finish() }.forEach { $0.finish() }
    }

    public func scriptStateUpdates(_ states: [AirTTYSessionState], forSession sessionID: String) {
        let conts = lock.airttySync { state.stateHubs[sessionID, default: FakeStreamHub(replayLatest: true)].enqueue(states) }
        for cont in conts { for item in states { cont.yield(item) } }
    }
    public func emitStateUpdate(_ state: AirTTYSessionState, forSession sessionID: String) { scriptStateUpdates([state], forSession: sessionID) }
    public func finishStateUpdates(forSession sessionID: String) {
        lock.airttySync { state.stateHubs[sessionID, default: FakeStreamHub(replayLatest: true)].finish() }.forEach { $0.finish() }
    }

    public func reset() {
        let (pConts, cConts, rConts, sConts) = lock.airttySync {
            () -> ([AsyncStream<AirTTYPrompt>.Continuation], [AsyncStream<AirTTYPromptClosedEvent>.Continuation], [AsyncStream<AirTTYRoute>.Continuation], [AsyncStream<AirTTYSessionState>.Continuation]) in
            let prompts = state.promptHub.finish()
            let closed = state.promptClosedHub.finish()
            var routes: [AsyncStream<AirTTYRoute>.Continuation] = []
            for key in Array(state.routeHubs.keys) { routes.append(contentsOf: state.routeHubs[key]?.finish() ?? []) }
            var states: [AsyncStream<AirTTYSessionState>.Continuation] = []
            for key in Array(state.stateHubs.keys) { states.append(contentsOf: state.stateHubs[key]?.finish() ?? []) }
            state = State()
            return (prompts, closed, routes, states)
        }
        pConts.forEach { $0.finish() }; cConts.forEach { $0.finish() }
        rConts.forEach { $0.finish() }; sConts.forEach { $0.finish() }
    }

    // MARK: ConnectionService

    public var prompts: AsyncStream<AirTTYPrompt> {
        makeStream(subscribe: { $0.promptHub.subscribe($1, id: $2) }, unsubscribe: { _ = $0.promptHub.continuations.removeValue(forKey: $1) })
    }
    public var promptClosed: AsyncStream<AirTTYPromptClosedEvent> {
        makeStream(subscribe: { $0.promptClosedHub.subscribe($1, id: $2) }, unsubscribe: { _ = $0.promptClosedHub.continuations.removeValue(forKey: $1) })
    }
    public func routeUpdates(sessionID: String) -> AsyncStream<AirTTYRoute> {
        makeStream(
            subscribe: { $0.routeHubs[sessionID, default: FakeStreamHub(replayLatest: true)].subscribe($1, id: $2) },
            unsubscribe: { _ = $0.routeHubs[sessionID]?.continuations.removeValue(forKey: $1) }
        )
    }
    public func stateUpdates(sessionID: String) -> AsyncStream<AirTTYSessionState> {
        makeStream(
            subscribe: { $0.stateHubs[sessionID, default: FakeStreamHub(replayLatest: true)].subscribe($1, id: $2) },
            unsubscribe: { _ = $0.stateHubs[sessionID]?.continuations.removeValue(forKey: $1) }
        )
    }

    public func plan(_ target: AirTTYTarget) async throws -> AirTTYRoutePlan {
        try lock.airttySync {
            state.plannedTargets.append(target)
            if let error = state.popError(for: .plan) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedPlans) { return try scripted.get() }
            let step = AirTTYRouteStep(kind: defaultRoute.kind, engine: defaultRoute.engine, via: defaultRoute.via, bypassTUN: defaultRoute.bypassTUN, peerService: defaultRoute.peerService)
            return AirTTYRoutePlan(target: target, candidates: [step], reason: "fake default plan")
        }
    }

    public func openPTY(_ target: AirTTYTarget, size: TerminalSize, term: String, resume: AirTTYPTYResume?, interactive: Bool) async throws -> any PTYHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedPTYRequests.append(OpenedPTYRequest(sessionID: id, target: target, size: size, term: term, resume: resume, interactive: interactive))
            if let error = state.popError(for: .openPTY) { throw error }
            let meta = airttyPopFirst(&state.scriptedPTYMetadata) ?? ScriptedPTYMetadata(
                ptySessionID: resume?.ptySessionID ?? "fake-pty-\(id)",
                resumed: resume != nil,
                detachOffset: resume?.resumeOffset ?? 0,
                exitCode: 0
            )
            let handle = FakePTYHandle(
                sessionID: id, ptySessionID: meta.ptySessionID, resumed: meta.resumed,
                route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute,
                initialOutputs: airttyPopFirst(&state.scriptedPTYOutputs) ?? [],
                detachOffset: meta.detachOffset, exitCode: meta.exitCode
            )
            state.ptyHandles[id] = handle
            return handle
        }
    }

    public func openExec(_ target: AirTTYTarget, command: String, timeoutSeconds: Int, interactive: Bool) async throws -> any ExecHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedExecRequests.append(OpenedExecRequest(sessionID: id, target: target, command: command, timeoutSeconds: timeoutSeconds, interactive: interactive))
            if let error = state.popError(for: .openExec) { throw error }
            let res = airttyPopFirst(&state.scriptedExecResults) ?? ExecResult(stdout: [], stderr: [], exitCode: 0)
            let handle = FakeExecHandle(sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute, stdoutChunks: res.stdout, stderrChunks: res.stderr, exitCode: res.exitCode)
            state.execHandles[id] = handle
            return handle
        }
    }

    public func openSFTP(_ target: AirTTYTarget, interactive: Bool) async throws -> any SFTPHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedSFTPRequests.append(OpenedSFTPRequest(sessionID: id, target: target, interactive: interactive))
            if let error = state.popError(for: .openSFTP) { throw error }
            let handle = FakeSFTPHandle(sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute, initialReads: airttyPopFirst(&state.scriptedSFTPReads) ?? [])
            state.sftpHandles[id] = handle
            return handle
        }
    }

    public func openMonitor(_ target: AirTTYTarget, options: AirTTYMonitorOptions, interactive: Bool) async throws -> any MonitorHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedMonitorRequests.append(OpenedMonitorRequest(sessionID: id, target: target, options: options, interactive: interactive))
            if let error = state.popError(for: .openMonitor) { throw error }
            let handle = FakeMonitorHandle(sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute, initialLines: airttyPopFirst(&state.scriptedMonitorLines) ?? [])
            state.monitorHandles[id] = handle
            return handle
        }
    }

    public func syncForwards(serverID: String, target: AirTTYTarget?, rules: [ForwardSpec], sessionID: String?, interactive: Bool) async throws -> [AirTTYForwardStatus] {
        try lock.airttySync {
            state.recordedForwardSyncs.append(RecordedForwardSync(serverID: serverID, target: target, rules: rules, sessionID: sessionID, interactive: interactive))
            if let error = state.popError(for: .syncForwards) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedForwardSyncResults) {
                let statuses = try scripted.get()
                state.storedForwards[serverID] = statuses
                return statuses
            }
            if target == nil && rules.isEmpty {
                state.storedForwards.removeValue(forKey: serverID)
                return []
            }
            let statuses = rules.map { AirTTYForwardStatus(ruleID: $0.id, state: $0.enabled ? .active : .stopped, boundAddress: "\($0.bindHost):\($0.bindPort)") }
            state.storedForwards[serverID] = statuses
            return statuses
        }
    }

    public func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] {
        try lock.airttySync {
            state.recordedForwardStatusQueries.append(serverID)
            if let error = state.popError(for: .forwardStatuses) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedForwardStatusResults) { return try scripted.get() }
            if let serverID { return state.storedForwards[serverID] ?? [] }
            return state.storedForwards.keys.sorted().flatMap { state.storedForwards[$0] ?? [] }
        }
    }

    public func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws {
        try lock.airttySync {
            state.recordedPromptAnswers.append(RecordedPromptAnswer(promptID: promptID, answer: answer))
            if let error = state.popError(for: .respond) { throw error }
        }
    }

    public func reconnectNow(sessionID: String) async throws {
        try lock.airttySync {
            state.recordedReconnectSessionIDs.append(sessionID)
            if let error = state.popError(for: .reconnectNow) { throw error }
        }
    }

    @discardableResult
    public func evictIdle(serverID: String) async throws -> Int {
        try lock.airttySync {
            state.recordedEvictServerIDs.append(serverID)
            if let error = state.popError(for: .evictIdle) { throw error }
            if let scripted = airttyPopFirst(&state.scriptedEvictResults) { return try scripted.get() }
            return 0
        }
    }

    public func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async {
        lock.airttySync { state.recordedEnvironmentEvents.append(event) }
    }

    private func makeStream<T: Sendable>(
        subscribe: (inout State, AsyncStream<T>.Continuation, UInt64) -> ([T], Bool),
        unsubscribe: @escaping @Sendable (inout State, UInt64) -> Void
    ) -> AsyncStream<T> {
        AsyncStream { continuation in
            let (id, toYield, finished) = lock.airttySync { () -> (UInt64, [T], Bool) in
                let token = nextSubscriberID; nextSubscriberID += 1
                let (queued, done) = subscribe(&state, continuation, token)
                return (token, queued, done)
            }
            for item in toYield { continuation.yield(item) }
            if finished {
                continuation.finish()
            } else {
                continuation.onTermination = { [weak self] _ in
                    guard let self else { return }
                    self.lock.airttySync { unsubscribe(&self.state, id) }
                }
            }
        }
    }
}
#endif
