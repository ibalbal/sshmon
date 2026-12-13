import Foundation
import os

public final class ConnectionClient: ConnectionService, AirTTYDeferredHandoffService, Sendable {
    private static let logger = Logger(subsystem: "com.airtty", category: "connection")
    private let http: AirTTYConnectionHTTP
    private let attachments = AirTTYPTYAttachments()
    private let ptyReadHooks = OSAllocatedUnfairLock<AirTTYPTYReadHooks?>(initialState: nil)
    public let events: ConnectionEventStore
    var negotiator: AirTTYControlNegotiator { http.negotiator }
    public var protocolState: AirTTYControlProtocolState { get async { await http.negotiator.state } }

    func setPTYReadHooks(_ hooks: AirTTYPTYReadHooks?) {
        ptyReadHooks.withLock { $0 = hooks }
    }

    public func protocolUpdates() async -> AsyncStream<AirTTYControlProtocolState> {
        await http.negotiator.updates()
    }

    @discardableResult
    public func renegotiate() async throws -> AirTTYControlHello {
        try await http.renegotiate()
    }

    public init(transport: any ConnectionTransport) {
        let http = AirTTYConnectionHTTP(transport: transport)
        self.http = http
        let events = ConnectionEventStore(http: http)
        self.events = events
        Task { await events.start() }
    }

    public var ptySessions: any PTYSessionService { AirTTYClientPTYSessions(http: http) }
    public var trust: any TrustService { self }
    public var preferences: any ConnectionPreferencesService { self }
    public var maintenance: any ConnectionMaintenanceService { self }

    public func plan(_ target: AirTTYTarget) async throws -> AirTTYRoutePlan {
        try await post("/plan", target)
    }

    public func openPTY(
        _ target: AirTTYTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        try await openPTY(
            target, size: size, term: term, name: name, labels: labels, resume: resume,
            interactive: interactive, requestContext: requestContext, forAttachment: false
        )
    }

    func openPTYForAttachment(
        _ target: AirTTYTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        try await openPTY(
            target, size: size, term: term, name: name, labels: labels, resume: resume,
            interactive: interactive, requestContext: requestContext, forAttachment: true
        )
    }

    private func openPTY(
        _ target: AirTTYTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext,
        forAttachment: Bool
    ) async throws -> any PTYHandle {
        let options = AirTTYPTYTicketOptions(
            cols: size.cols, rows: size.rows, term: term, name: name, labels: labels, resume: resume
        )
        let request = AirTTYTicketRequest(
            target: target, kind: .pty, pty: options, interactive: interactive
        )
        if let resume {
            if let lease = resume.controlLease, lease.isEmpty || resume.attachIntent != .auto {
                throw AirTTYConnError(
                    code: .invalidRequest, message: "Invalid PTY resume controlLease", retryable: false, stage: .channel
                )
            }
            if case .upgradeRequired(let error) = await http.negotiator.state { throw error }
            await attachments.prepareResume(resume.ptySessionID)
        }
        do {
            return try await withStream(request, context: requestContext) { wire, ticket in
                let (session, route) = try await AirTTYClientPTY.start(on: wire, negotiator: http.negotiator)
                try await attachments.validateResume(session, for: resume)
                let hooks = ptyReadHooks.withLock { $0 }
                let handle = try AirTTYClientPTY(
                    wire: wire,
                    ticket: ticket,
                    session: session,
                    route: route,
                    events: events,
                    negotiator: http.negotiator,
                    deliveryMode: forAttachment ? .attachment : .directP1,
                    readHooks: hooks
                )
                await hooks?.onBeforeAdopt?()
                try await attachments.adopt(
                    handle, replacing: resume?.ptySessionID, releaseImmediately: !forAttachment
                )
                return handle
            }
        } catch {
            if let resume, (error as? AirTTYConnError)?.endsPTYResume == true {
                await attachments.sessionLost(resume.ptySessionID)
            }
            throw error
        }
    }

    public func openExec(
        _ target: AirTTYTarget,
        command: String,
        timeoutSeconds: Int,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any ExecHandle {
        let options = AirTTYExecTicketOptions(command: command, timeoutSeconds: timeoutSeconds)
        let request = AirTTYTicketRequest(
            target: target, kind: .exec, exec: options, interactive: interactive
        )
        return try await withStream(request, context: requestContext) { wire, ticket in
            let route = try await AirTTYClientExec.start(on: wire)
            return AirTTYClientExec(wire: wire, sessionID: ticket.sessionID, route: route)
        }
    }

    public func openSFTP(
        _ target: AirTTYTarget, interactive: Bool, requestContext: AirTTYConnectionRequestContext
    ) async throws -> any SFTPHandle {
        let request = AirTTYTicketRequest(
            target: target, kind: .sftp, interactive: interactive
        )
        let ticket = try await streamTicket(request)
        guard let step = ticket.plan.candidates.first else {
            throw AirTTYConnectionHTTP.protocolError("SFTP ticket has no route candidate")
        }
        let route = AirTTYRoute(
            kind: step.kind, engine: step.engine, via: step.via, rttMs: -1,
            bypassTUN: step.bypassTUN, peerService: step.peerService, observedAt: Date()
        )
        let checkpoint = await events.sftpCheckpoint
        let wire = try await upgrade(request, ticket: ticket, context: requestContext)
        return AirTTYClientSFTP(
            wire: wire, sessionID: ticket.sessionID, route: route, events: events, checkpoint: checkpoint
        )
    }

    public func openMonitor(
        _ target: AirTTYTarget,
        options: AirTTYMonitorOptions,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle {
        let request = AirTTYTicketRequest(
            target: target, kind: .monitor, monitor: options, interactive: interactive
        )
        return try await withStream(request, context: requestContext) { wire, ticket in
            let route = try await AirTTYClientMonitor.start(on: wire)
            return AirTTYClientMonitor(wire: wire, sessionID: ticket.sessionID, route: route)
        }
    }

    private func withStream<Handle: Sendable>(
        _ request: AirTTYTicketRequest,
        context: AirTTYConnectionRequestContext,
        makeHandle: (AirTTYHTTPResponse, AirTTYTicketResponse) async throws -> Handle
    ) async throws -> Handle {
        let ticket = try await streamTicket(request)
        let wire = try await upgrade(request, ticket: ticket, context: context)
        do {
            return try await makeHandle(wire, ticket)
        } catch {
            wire.close()
            await events.finishPromptRequest(ticket.sessionID)
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }

    private func streamTicket(_ request: AirTTYTicketRequest) async throws -> AirTTYTicketResponse {
        try await post("/ticket", request)
    }

    private func upgrade(
        _ request: AirTTYTicketRequest, ticket: AirTTYTicketResponse, context: AirTTYConnectionRequestContext
    ) async throws -> AirTTYHTTPResponse {
        if request.interactive == true {
            await events.registerPromptRequest(ticket.sessionID, target: request.target, context: context)
        }
        do {
            return try await http.upgrade(kind: request.kind, ticket: ticket.ticket)
        } catch {
            await events.finishPromptRequest(ticket.sessionID)
            throw error
        }
    }

    private func withPromptRequest<Result>(
        _ sessionID: String?, target: AirTTYTarget?, interactive: Bool, context: AirTTYConnectionRequestContext,
        perform: (String?) async throws -> Result
    ) async throws -> Result {
        guard interactive else { return try await perform(sessionID) }
        let id = sessionID ?? UUID().uuidString
        await events.registerPromptRequest(id, target: target, context: context)
        do {
            let result = try await perform(id)
            await events.finishPromptRequest(id)
            return result
        } catch {
            await events.finishPromptRequest(id)
            throw error
        }
    }

    public func syncForwards(
        serverID: String,
        target: AirTTYTarget?,
        rules: [ForwardSpec],
        sessionID: String?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus] {
        try await withPromptRequest(sessionID, target: target, interactive: interactive, context: requestContext) { id in
            let request = AirTTYForwardsSyncRequest(
                serverID: serverID, target: target, rules: rules, sessionID: id, interactive: interactive
            )
            let result: AirTTYForwardsSyncResponse = try await post("/forwards/sync", request)
            guard result.ok else { throw AirTTYConnectionHTTP.protocolError(result.error) }
            return result.statuses
        }
    }

    public func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] {
        let query = serverID.map { [URLQueryItem(name: "serverId", value: $0)] } ?? []
        let result: AirTTYForwardsStatusResponse = try await http.json(
            "GET", AirTTYConnectionHTTP.path("/forwards/status", query: query)
        )
        return result.statuses
    }

    public func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws {
        try await http.empty(
            "POST", AirTTYConnectionHTTP.path("/prompts/\(AirTTYConnectionHTTP.segment(promptID))"),
            body: AirTTYConnectionJSON.makeEncoder().encode(answer)
        )
    }

    public func reconnectNow(sessionID: String) async throws {
        try await http.empty("POST", AirTTYConnectionHTTP.path(
            "/sessions/\(AirTTYConnectionHTTP.segment(sessionID))/reconnect"
        ))
    }

    @discardableResult
    public func evictIdle(serverID: String) async throws -> Int {
        let response: AirTTYEvictResponse = try await http.json("POST", AirTTYConnectionHTTP.path(
            "/servers/\(AirTTYConnectionHTTP.segment(serverID))/evict"
        ))
        return response.evicted
    }

    public func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async {
        do {
            try await http.empty(
                "POST", AirTTYConnectionHTTP.path("/environment"),
                body: AirTTYConnectionJSON.makeEncoder().encode(AirTTYEnvironmentRequest(event: event))
            )
        } catch {
            Self.logger.error("Failed to deliver environment event \(event.rawValue, privacy: .public): \(String(describing: error))")
        }
    }

    private func post<Request: Encodable, Response: Decodable>(
        _ endpoint: String,
        _ request: Request
    ) async throws -> Response {
        try await http.json(
            "POST", AirTTYConnectionHTTP.path(endpoint), body: AirTTYConnectionJSON.makeEncoder().encode(request)
        )
    }
}

extension ConnectionClient: TrustService, ConnectionPreferencesService, ConnectionMaintenanceService {
    public func list() async throws -> [AirTTYTrustEntry] {
        try await http.json("GET", AirTTYConnectionHTTP.path("/trust"))
    }

    public func accept(host: String, port: Int, publicKey: String, replace: Bool) async throws {
        let request = AirTTYTrustAcceptRequest(host: host, port: port, publicKey: publicKey, replace: replace)
        try await http.empty(
            "POST", AirTTYConnectionHTTP.path("/trust"), body: AirTTYConnectionJSON.makeEncoder().encode(request)
        )
    }

    public func reset(target: AirTTYTarget) async throws {
        try await http.empty(
            "DELETE", AirTTYConnectionHTTP.path("/trust"),
            body: AirTTYConnectionJSON.makeEncoder().encode(AirTTYTrustDeleteRequest(target: target))
        )
    }

    public func remove(id: String) async throws {
        guard id.utf8.count == 16, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw AirTTYConnError(code: .invalidRequest, message: "条目不存在", retryable: false)
        }
        try await http.empty("DELETE", AirTTYConnectionHTTP.path("/trust/\(id)"))
    }

    public func get() async throws -> AirTTYConnectionPreferences {
        try await http.json("GET", AirTTYConnectionHTTP.path("/preferences"))
    }

    public func update(_ preferences: AirTTYConnectionPreferences) async throws {
        let _: AirTTYConnectionPreferences = try await http.json(
            "PUT", AirTTYConnectionHTTP.path("/preferences"), body: AirTTYConnectionJSON.makeEncoder().encode(preferences)
        )
    }

    public func engineOptions(target: AirTTYTarget) async throws -> AirTTYEngineOptions {
        try await post("/engine-options", AirTTYEngineOptionsRequest(target: target))
    }

    public func test(
        _ target: AirTTYTarget,
        sessionID: String?,
        timeoutSeconds: Int?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYProbeReport {
        try await withPromptRequest(sessionID, target: target, interactive: interactive, context: requestContext) { id in
            try await post("/test", AirTTYTestRequest(
                target: target, sessionID: id, timeoutSeconds: timeoutSeconds, interactive: interactive
            ))
        }
    }

    public func generateKey(
        comment: String,
        savePath: String?,
        overwrite: Bool
    ) async throws -> AirTTYGeneratedKeyPair {
        try await post("/keygen", AirTTYKeygenRequest(comment: comment, savePath: savePath, overwrite: overwrite))
    }

    public func deployKey(
        _ target: AirTTYTarget,
        publicKey: String,
        sessionID: String?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYDeployKeyResult {
        try await withPromptRequest(sessionID, target: target, interactive: interactive, context: requestContext) { id in
            try await post("/deploy-key", AirTTYDeployKeyRequest(
                target: target, publicKey: publicKey, sessionID: id, interactive: interactive
            ))
        }
    }

    public func cwd(sessionID: String) async throws -> String {
        let response: AirTTYCWDResponse = try await post("/cwd", AirTTYCWDRequest(sessionID: sessionID))
        guard response.ok else { throw AirTTYConnectionHTTP.protocolError(response.error) }
        return response.cwd
    }

    public func agents() async throws -> [AirTTYAgentSocketCandidate] {
        let response: AirTTYAgentsResponse = try await http.json("GET", AirTTYConnectionHTTP.path("/agents"))
        return response.agents
    }
}

extension AirTTYConnError {
    var endsPTYResume: Bool {
        code == .sessionNotFound || code == .upgradeRequired ||
            (code == .internal && stage == .channel && !retryable)
    }
}
