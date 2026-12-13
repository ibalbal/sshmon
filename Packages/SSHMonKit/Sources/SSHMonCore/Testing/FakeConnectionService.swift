#if DEBUG
import Foundation

extension NSLock {
    func airttySync<T>(_ body: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try body() }
}

func airttyPopFirst<T>(_ queue: inout [T]) -> T? { queue.isEmpty ? nil : queue.removeFirst() }

/// `ConnectionService` 的 `#if DEBUG` 内存测试替身，支持脚本化路由、输出、状态、提示与错误注入。
public final class FakeConnectionService: ConnectionService, @unchecked Sendable {
    public struct OpenedPTYRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYTarget
        public let size: TerminalSize
        public let term: String
        public let name: String?
        public let labels: [String: String]
        public let resume: AirTTYPTYResume?
        public let interactive: Bool

        public init(sessionID: String, target: AirTTYTarget, size: TerminalSize, term: String, name: String? = nil, labels: [String: String] = [:], resume: AirTTYPTYResume? = nil, interactive: Bool = true) {
            self.sessionID = sessionID; self.target = target; self.size = size
            self.name = name; self.labels = labels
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
        public let shellGeneration: UInt64
        public let detachOffset: UInt64
        public let exitCode: Int32?

        public init(
            ptySessionID: String? = nil, resumed: Bool = false, shellGeneration: UInt64 = 1,
            detachOffset: UInt64 = 0, exitCode: Int32? = 0
        ) {
            self.shellGeneration = shellGeneration
            self.ptySessionID = ptySessionID; self.resumed = resumed
            self.detachOffset = detachOffset; self.exitCode = exitCode
        }
    }

    public enum Operation: Hashable, Sendable {
        case plan, openPTY, openExec, openSFTP, openMonitor
        case syncForwards, forwardStatuses, respond, reconnectNow, evictIdle
    }

    private struct ExecResult {
        let stdout: [Data]
        let stderr: [Data]
        let exit: Result<Int32, any Error>
    }

    private struct State {
        var protocolState: AirTTYControlProtocolState = .compatible(.init(protocol: .local, instanceId: "fake"))
        var nextSessionNumber = 1
        var scriptedRenegotiateResults: [Result<AirTTYControlHello, any Error>] = []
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
        var recordedRenegotiateCount = 0
        var ptyHandles: [String: FakePTYHandle] = [:]
        var ptyAttachments: [String: FakePTYHandle] = [:]
        var execHandles: [String: FakeExecHandle] = [:]
        var sftpHandles: [String: FakeSFTPHandle] = [:]
        var monitorHandles: [String: FakeMonitorHandle] = [:]

        mutating func nextSessionID() -> String {
            defer { nextSessionNumber += 1 }
            return "fake-session-\(nextSessionNumber)"
        }

        mutating func popError(for operation: Operation) -> (any Error)? {
            if case .upgradeRequired(let error) = protocolState { return error }
            guard var queue = scriptedErrors[operation], !queue.isEmpty else { return nil }
            let error = queue.removeFirst()
            if let error = error as? AirTTYConnError, error.code == .upgradeRequired, error.stage == .channel {
                protocolState = .upgradeRequired(error)
            }
            scriptedErrors[operation] = queue.isEmpty ? nil : queue
            return error
        }
    }

    public var protocolState: AirTTYControlProtocolState { lock.airttySync { state.protocolState } }
    public var events: ConnectionEventStore { lock.airttySync { eventStore } }
    public var ptySessions: any PTYSessionService { fakePTYSessions }
    public var fakePTYSessions: FakePTYSessionService { lock.airttySync { ptySessionStore } }
    private var ptySessionStore: FakePTYSessionService
    public let ptyOpenAttempts: AsyncStream<OpenedPTYRequest>
    public let openedPTYHandles: AsyncStream<FakePTYHandle>
    public let openedMonitorHandles: AsyncStream<FakeMonitorHandle>
    public let fakeTrust: FakeTrustService
    public let fakePreferences: FakeConnectionPreferencesService
    public let fakeMaintenance: FakeConnectionMaintenanceService
    public var trust: any TrustService { fakeTrust }
    public var preferences: any ConnectionPreferencesService { fakePreferences }
    public var maintenance: any ConnectionMaintenanceService { fakeMaintenance }

    private let defaultRoute: AirTTYRoute
    private let lock = NSLock()
    private var eventStore = ConnectionEventStore()
    private var state = State()
    private let ptyAttemptContinuation: AsyncStream<OpenedPTYRequest>.Continuation
    private let ptyOpenContinuation: AsyncStream<FakePTYHandle>.Continuation
    private let monitorOpenContinuation: AsyncStream<FakeMonitorHandle>.Continuation

    public init(
        defaultRoute: AirTTYRoute = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 10, bypassTUN: false, observedAt: Date(timeIntervalSince1970: 1_765_171_200)),
        trust: FakeTrustService = FakeTrustService(),
        preferences: FakeConnectionPreferencesService = FakeConnectionPreferencesService(),
        maintenance: FakeConnectionMaintenanceService = FakeConnectionMaintenanceService()
    ) {
        ptySessionStore = FakePTYSessionService(events: eventStore)
        (ptyOpenAttempts, ptyAttemptContinuation) = AsyncStream.makeStream(
            of: OpenedPTYRequest.self, bufferingPolicy: .bufferingNewest(32)
        )
        (openedPTYHandles, ptyOpenContinuation) = AsyncStream.makeStream(
            of: FakePTYHandle.self, bufferingPolicy: .bufferingNewest(32)
        )
        (openedMonitorHandles, monitorOpenContinuation) = AsyncStream.makeStream(
            of: FakeMonitorHandle.self, bufferingPolicy: .bufferingNewest(32)
        )
        self.defaultRoute = defaultRoute; self.fakeTrust = trust
        self.fakePreferences = preferences; self.fakeMaintenance = maintenance
    }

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
    public var recordedRenegotiateCount: Int { lock.airttySync { state.recordedRenegotiateCount } }
    public var ptyHandles: [String: FakePTYHandle] { lock.airttySync { state.ptyHandles } }
    public var execHandles: [String: FakeExecHandle] { lock.airttySync { state.execHandles } }
    public var sftpHandles: [String: FakeSFTPHandle] { lock.airttySync { state.sftpHandles } }
    public var monitorHandles: [String: FakeMonitorHandle] { lock.airttySync { state.monitorHandles } }

    public func scriptPlans(_ plans: [Result<AirTTYRoutePlan, any Error>]) { lock.airttySync { state.scriptedPlans.append(contentsOf: plans) } }
    public func scriptRoutes(_ routes: [AirTTYRoute]) { lock.airttySync { state.scriptedRoutes.append(contentsOf: routes) } }
    public func scriptPTYOutputs(_ sessions: [[Data]]) { lock.airttySync { state.scriptedPTYOutputs.append(contentsOf: sessions) } }
    public func scriptPTYOutputStrings(_ sessions: [[String]]) { scriptPTYOutputs(sessions.map { $0.map { Data($0.utf8) } }) }
    public func scriptPTYMetadata(_ metadata: [ScriptedPTYMetadata]) { lock.airttySync { state.scriptedPTYMetadata.append(contentsOf: metadata) } }
    public func scriptExecResults(_ results: [(stdout: [Data], stderr: [Data], exitCode: Int32)]) {
        lock.airttySync { state.scriptedExecResults.append(contentsOf: results.map { ExecResult(stdout: $0.stdout, stderr: $0.stderr, exit: .success($0.exitCode)) }) }
    }
    public func scriptExecFailure(_ error: any Error, stdout: [Data] = [], stderr: [Data] = []) {
        lock.airttySync { state.scriptedExecResults.append(ExecResult(stdout: stdout, stderr: stderr, exit: .failure(error))) }
    }
    public func scriptSFTPReads(_ sessions: [[Data]]) { lock.airttySync { state.scriptedSFTPReads.append(contentsOf: sessions) } }
    public func scriptMonitorLines(_ sessions: [[String]]) { lock.airttySync { state.scriptedMonitorLines.append(contentsOf: sessions) } }
    public func scriptForwardSyncResults(_ results: [Result<[AirTTYForwardStatus], any Error>]) { lock.airttySync { state.scriptedForwardSyncResults.append(contentsOf: results) } }
    public func scriptForwardStatusResults(_ results: [Result<[AirTTYForwardStatus], any Error>]) { lock.airttySync { state.scriptedForwardStatusResults.append(contentsOf: results) } }
    public func scriptEvictResults(_ results: [Result<Int, any Error>]) { lock.airttySync { state.scriptedEvictResults.append(contentsOf: results) } }
    public func scriptErrors(_ errors: [any Error], for operation: Operation) { lock.airttySync { state.scriptedErrors[operation, default: []].append(contentsOf: errors) } }
    public func enqueueError(_ error: any Error, for operation: Operation) { lock.airttySync { state.scriptedErrors[operation, default: []].append(error) } }
    public func scriptProtocolState(_ next: AirTTYControlProtocolState) { lock.airttySync { state.protocolState = next } }
    public func scriptRenegotiateResults(_ results: [Result<AirTTYControlHello, any Error>]) { lock.airttySync { state.scriptedRenegotiateResults.append(contentsOf: results) } }

    public func scriptPrompts(_ prompts: [AirTTYPrompt]) async { for prompt in prompts { await emitPrompt(prompt) } }
    public func emitPrompt(_ prompt: AirTTYPrompt) async { await events.apply(.prompt(prompt)) }
    public func scriptPromptClosed(_ closedEvents: [AirTTYPromptClosedEvent]) async { for event in closedEvents { await emitPromptClosed(event) } }
    public func emitPromptClosed(_ event: AirTTYPromptClosedEvent) async { await events.apply(.promptClosed(event)) }
    public func scriptRouteUpdates(_ routes: [AirTTYRoute], forSession sessionID: String) async { for route in routes { await emitRouteUpdate(route, forSession: sessionID) } }
    public func emitRouteUpdate(_ route: AirTTYRoute, forSession sessionID: String) async {
        let handles = lock.airttySync { (state.ptyHandles[sessionID], state.execHandles[sessionID], state.sftpHandles[sessionID], state.monitorHandles[sessionID]) }
        if let handle = handles.0, !handle.isClosed { handle.updateRoute(route) }
        if let handle = handles.1, !handle.isClosed { handle.updateRoute(route) }
        if let handle = handles.2, !handle.isClosed { handle.updateRoute(route) }
        if let handle = handles.3, !handle.isClosed { handle.updateRoute(route) }
        await events.apply(.route(AirTTYRouteEvent(sessionID: sessionID, route: route)))
    }
    public func scriptStateUpdates(_ states: [AirTTYSessionState], forSession sessionID: String) async { for state in states { await emitStateUpdate(state, forSession: sessionID) } }
    public func emitStateUpdate(_ state: AirTTYSessionState, forSession sessionID: String) async {
        lock.airttySync { self.state.ptyHandles[sessionID] }?.applyPhase(state.phase)
        await events.apply(.state(AirTTYStateEvent(sessionID: sessionID, state: state.phase, error: state.error, attempt: state.attempt, retryInSeconds: state.retryInSeconds, exitCode: state.exitCode)))
    }
    public func emitLink(_ link: AirTTYDaemonLink) async { await events.updateLink(link) }

    @discardableResult
    public func renegotiate() async throws -> AirTTYControlHello {
        try lock.airttySync {
            if case .upgradeRequired(let error) = state.protocolState {
                guard error.upgrade?.target == .localNetd else { throw error }
                state.protocolState = .unnegotiated
            }
            if let hello = state.protocolState.hello { return hello }
            state.recordedRenegotiateCount += 1
            do {
                let hello = try airttyPopFirst(&state.scriptedRenegotiateResults)?.get()
                    ?? AirTTYControlHello(protocol: .local, instanceId: "fake")
                let result = AirTTYProtocolHandshake.local.evaluate(hello.protocol)
                let offered = Set(hello.protocol.capabilities ?? [])
                let missing = AirTTYProtocolHandshake.baseline.filter { !offered.contains($0) }
                guard result != .upgradeRequired && missing.isEmpty else {
                    throw AirTTYConnError(
                        code: .upgradeRequired, message: "connection.upgrade.localNetd", stage: .channel,
                        upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: AirTTYProtocolHandshake.local.minProtocolVersion, missingCapabilities: missing.isEmpty ? nil : missing)
                    )
                }
                state.protocolState = result == .compatible ? .compatible(hello) : .degraded(hello)
                return hello
            } catch {
                switch error {
                case let failure as AirTTYConnError where failure.code == .upgradeRequired: state.protocolState = .upgradeRequired(failure)
                case let failure as AirTTYConnError where failure.code == .daemonUnavailable || failure.code == .timedOut: state.protocolState = .unreachable
                default: state.protocolState = .unnegotiated
                }
                throw error
            }
        }
    }

    public func reset() async {
        let previous = lock.airttySync {
            let previous = eventStore
            eventStore = ConnectionEventStore()
            ptySessionStore = FakePTYSessionService(events: eventStore)
            state = State()
            return previous
        }
        await previous.replace(with: ConnectionEventState())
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

    public func openPTY(_ target: AirTTYTarget, size: TerminalSize, term: String, name: String?, labels: [String: String], resume: AirTTYPTYResume?, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> any PTYHandle {
        let previous = lock.airttySync { resume.flatMap { state.ptyAttachments[$0.ptySessionID] } }
        if let previous, !previous.isDetached {
            _ = await previous.detach()
        }

        let handle: FakePTYHandle
        do {
            handle = try makePTY(target, size: size, term: term, name: name, labels: labels, resume: resume, interactive: interactive)
        } catch {
            if let resume, (error as? AirTTYConnError)?.endsPTYResume == true {
                let lost = lock.airttySync { state.ptyAttachments.removeValue(forKey: resume.ptySessionID) }
                _ = lost?.relinquishInput(toSameSession: false)
            }
            throw error
        }
        if let previous {
            let same = handle.resumed && handle.ptySessionID == resume?.ptySessionID
                && handle.shellGeneration > 0 && handle.shellGeneration == previous.shellGeneration
            let pending = previous.relinquishInput(toSameSession: same)
            if same {
                do {
                    try await handle.write(pending)
                    previous.finishInputTransfer(bytes: pending.count, sent: true)
                } catch {
                    previous.finishInputTransfer(bytes: pending.count, sent: false)
                    throw error
                }
            }
        }
        await fakePTYSessions.opened(handle, target: target, size: size, name: name, labels: labels)
        ptyOpenContinuation.yield(handle)
        return handle
    }

    private func makePTY(
        _ target: AirTTYTarget, size: TerminalSize, term: String, name: String?, labels: [String: String], resume: AirTTYPTYResume?, interactive: Bool
    ) throws -> FakePTYHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            let attempt = OpenedPTYRequest(
                sessionID: id, target: target, size: size, term: term, name: name, labels: labels, resume: resume, interactive: interactive
            )
            state.openedPTYRequests.append(attempt)
            ptyAttemptContinuation.yield(attempt)
            if let error = state.popError(for: .openPTY) { throw error }
            let meta = airttyPopFirst(&state.scriptedPTYMetadata) ?? ScriptedPTYMetadata(
                ptySessionID: resume?.ptySessionID ?? "fake-pty-\(id)",
                resumed: resume != nil,
                shellGeneration: resume.flatMap { state.ptyAttachments[$0.ptySessionID]?.shellGeneration } ?? 1,
                detachOffset: resume?.resumeOffset ?? 0,
                exitCode: 0
            )
            let handle = FakePTYHandle(
                sessionID: id, ptySessionID: meta.ptySessionID, resumed: meta.resumed,
                shellGeneration: meta.shellGeneration, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute,
                initialOutputs: airttyPopFirst(&state.scriptedPTYOutputs) ?? [],
                detachOffset: meta.detachOffset, exitCode: meta.exitCode
            )
            state.ptyHandles[id] = handle
            if let id = resume?.ptySessionID { state.ptyAttachments.removeValue(forKey: id) }
            if let id = handle.ptySessionID { state.ptyAttachments[id] = handle }
            return handle
        }
    }

    public func openExec(_ target: AirTTYTarget, command: String, timeoutSeconds: Int, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> any ExecHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedExecRequests.append(OpenedExecRequest(sessionID: id, target: target, command: command, timeoutSeconds: timeoutSeconds, interactive: interactive))
            if let error = state.popError(for: .openExec) { throw error }
            let result = airttyPopFirst(&state.scriptedExecResults) ?? ExecResult(stdout: [], stderr: [], exit: .success(0))
            let handle = FakeExecHandle(
                sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute,
                stdoutChunks: result.stdout, stderrChunks: result.stderr, exit: result.exit
            )
            state.execHandles[id] = handle
            return handle
        }
    }

    public func openSFTP(_ target: AirTTYTarget, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> any SFTPHandle {
        try lock.airttySync {
            let id = state.nextSessionID()
            state.openedSFTPRequests.append(OpenedSFTPRequest(sessionID: id, target: target, interactive: interactive))
            if let error = state.popError(for: .openSFTP) { throw error }
            let handle = FakeSFTPHandle(sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute, initialReads: airttyPopFirst(&state.scriptedSFTPReads) ?? [])
            state.sftpHandles[id] = handle
            return handle
        }
    }

    public func openMonitor(_ target: AirTTYTarget, options: AirTTYMonitorOptions, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> any MonitorHandle {
        let handle = try lock.airttySync {
            let id = state.nextSessionID()
            state.openedMonitorRequests.append(OpenedMonitorRequest(sessionID: id, target: target, options: options, interactive: interactive))
            if let error = state.popError(for: .openMonitor) { throw error }
            let handle = FakeMonitorHandle(sessionID: id, route: airttyPopFirst(&state.scriptedRoutes) ?? defaultRoute, initialLines: airttyPopFirst(&state.scriptedMonitorLines) ?? [])
            state.monitorHandles[id] = handle
            return handle
        }
        monitorOpenContinuation.yield(handle)
        return handle
    }

    public func syncForwards(serverID: String, target: AirTTYTarget?, rules: [ForwardSpec], sessionID: String?, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> [AirTTYForwardStatus] {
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
            let previous = state.storedForwards[serverID] ?? []
            let statuses = rules.enumerated().map { index, rule in
                let bound = "\(rule.bindHost):\(rule.bindPort == 0 ? 49_152 + index : rule.bindPort)"
                let existing = previous.first(where: { $0.ruleID == rule.id })?.boundAddress
                return AirTTYForwardStatus(
                    ruleID: rule.id, state: rule.enabled ? .active : .stopped, boundAddress: existing ?? bound
                )
            }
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
            return try airttyPopFirst(&state.scriptedEvictResults)?.get() ?? 0
        }
    }
    public func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async { lock.airttySync { state.recordedEnvironmentEvents.append(event) } }
}

extension FakePTYHandle {
    // The scripted host resumes exactly at the requested offset.
    func replayStart(resume: AirTTYPTYResume?) -> UInt64 {
        guard resumed, let resume, resume.ptySessionID == ptySessionID else { return 0 }
        return resume.resumeOffset
    }
}
#endif
