import Foundation
import os

public final class ConnectionClient: ConnectionService, AirTTYDeferredHandoffService, Sendable {
    private static let logger = Logger(subsystem: "com.airtty", category: "connection")
    let http: AirTTYConnectionHTTP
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

    public var ptySessions: any PTYSessionService { AirTTYClientPTYSessions(http: http, events: events) }
    public var trust: any TrustService { self }
    public var preferences: any ConnectionPreferencesService { self }
    public var maintenance: any ConnectionMaintenanceService { self }

    public func plan(_ target: AirTTYConnectionTarget) async throws -> AirTTYRoutePlan {
        try await post("/plan", target)
    }

    public func openPTY(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        try await openPTY(
            target, size: size, term: term, name: name, labels: labels, resume: resume,
            interactive: interactive, credentialSource: credentialSource, requestContext: requestContext, forAttachment: false
        )
    }

    func openPTYForAttachment(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        try await openPTY(
            target, size: size, term: term, name: name, labels: labels, resume: resume,
            interactive: interactive, credentialSource: credentialSource, requestContext: requestContext, forAttachment: true
        )
    }

    private func openPTY(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        term: String,
        name: String?,
        labels: [String: String],
        resume: AirTTYPTYResume?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext,
        forAttachment: Bool
    ) async throws -> any PTYHandle {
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
            // Reuse a live activity on reattachment. After an App restart the
            // new source is registered for later pulls only, never read here.
            let retainedID: String?
            if let resume {
                retainedID = try await events.resumeProvider(resume.ptySessionID, target: target)
            } else {
                retainedID = nil
            }
            return try await withProvider(
                target: target, source: credentialSource, interactive: interactive,
                enabled: resume == nil || (retainedID == nil && credentialSource != nil), context: requestContext
            ) { operation in
                let activityID = retainedID ?? operation.id
                let options = AirTTYPTYTicketOptions(
                    cols: size.cols, rows: size.rows, term: term, name: name, labels: labels, resume: resume
                )
                let request = AirTTYTicketRequest(
                    target: resume == nil ? operation.target : target, kind: .pty, pty: options,
                    interactive: interactive, requestID: activityID, quickConnectActionID: resume == nil ? operation.actionID : nil
                )
                let hooks = ptyReadHooks.withLock { $0 }
                return try await withStream(
                    request, operation: operation
                ) { wire, ticket -> AirTTYClientPTY in
                    let (session, route) = try await AirTTYClientPTY.start(on: wire, negotiator: http.negotiator)
                    try await attachments.validateResume(session, for: resume)
                    if let id = operation.id {
                        let owner = session.ptySessionId.map(AirTTYProviderActivity.pty) ?? .stream(ticket.sessionID)
                        await events.bindProvider(owner, to: id)
                    }
                    let handle = try AirTTYClientPTY(
                        wire: wire,
                        ticket: ticket,
                        session: session,
                        route: route,
                        events: events,
                        negotiator: http.negotiator,
                        deliveryMode: forAttachment ? .attachment : .directP1,
                        readHooks: hooks,
                        providerID: activityID
                    )
                    return handle
                } publish: { (handle: AirTTYClientPTY) in
                    await hooks?.onBeforeAdopt?()
                    try await attachments.adopt(
                        handle, replacing: resume?.ptySessionID, releaseImmediately: !forAttachment
                    )
                }
            }
        } catch {
            if let resume, (error as? AirTTYConnError)?.endsPTYResume == true {
                await events.bindProvider(.pty(resume.ptySessionID), to: nil)
                await attachments.sessionLost(resume.ptySessionID)
            }
            throw error
        }
    }

    public func openExec(
        _ target: AirTTYConnectionTarget,
        command: String,
        timeoutSeconds: Int,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any ExecHandle {
        try await withProvider(target: target, source: credentialSource, interactive: interactive, context: requestContext) { operation in
            let request = AirTTYTicketRequest(
                target: operation.target, kind: .exec,
                exec: AirTTYExecTicketOptions(command: command, timeoutSeconds: timeoutSeconds),
                interactive: interactive, requestID: operation.id, quickConnectActionID: operation.actionID
            )
            return try await withStream(request, operation: operation) { wire, ticket in
                let route = try await AirTTYClientExec.start(on: wire)
                return AirTTYClientExec(wire: wire, sessionID: ticket.sessionID, route: route)
            }
        }
    }

    public func openSFTP(
        _ target: AirTTYConnectionTarget,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any SFTPHandle {
        try await withProvider(target: target, source: credentialSource, interactive: interactive, context: requestContext) { operation in
            let request = AirTTYTicketRequest(
                target: operation.target, kind: .sftp,
                interactive: interactive, requestID: operation.id, quickConnectActionID: operation.actionID
            )
            let ticket = try await streamTicket(request, operation: operation)
            guard let step = ticket.plan.candidates.first else {
                await revokeUnconsumedTicket(sessionID: ticket.sessionID)
                throw AirTTYConnectionHTTP.protocolError("SFTP ticket has no route candidate")
            }
            let route = AirTTYRoute(
                kind: step.kind, engine: step.engine, via: step.via, rttMs: -1,
                bypassTUN: step.bypassTUN, peerService: step.peerService, observedAt: Date()
            )
            return try await startSFTP(request, ticket: ticket, route: route)
        }
    }

    public func openMonitor(
        _ target: AirTTYConnectionTarget,
        options: AirTTYMonitorOptions,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle {
        try await withProvider(target: target, source: credentialSource, interactive: interactive, context: requestContext) { operation in
            let request = AirTTYTicketRequest(
                target: operation.target, kind: .monitor, monitor: options,
                interactive: interactive, requestID: operation.id, quickConnectActionID: operation.actionID
            )
            return try await withStream(request, operation: operation) { wire, ticket in
                let route = try await AirTTYClientMonitor.start(on: wire)
                if let id = operation.id { await events.bindProvider(.stream(ticket.sessionID), to: id) }
                return AirTTYClientMonitor(wire: wire, sessionID: ticket.sessionID, route: route,
                                           onClose: operation.endStream(in: events))
            }
        }
    }

    private func withStream<Handle: Sendable>(
        _ request: AirTTYTicketRequest,
        operation: AirTTYProviderOperation,
        makeHandle: (AirTTYHTTPResponse, AirTTYTicketResponse) async throws -> Handle,
        publish: (Handle) async throws -> Void = { _ in }
    ) async throws -> Handle {
        let ticket = try await streamTicket(request, operation: operation)
        let wire = try await upgrade(request, ticket: ticket)
        do {
            let handle = try await makeHandle(wire, ticket)
            try Task.checkCancellation()
            try await publish(handle)
            return handle
        } catch {
            wire.close()
            await revokeUnconsumedTicket(sessionID: ticket.sessionID)
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }

    public func syncForwards(
        serverID: String,
        target: AirTTYConnectionTarget?,
        rules: [ForwardSpec],
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        mayAuthenticate: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus] {
        guard let target else {
            let result: AirTTYForwardsSyncResponse
            do {
                result = try await post("/forwards/sync",
                    AirTTYForwardsSyncRequest(serverID: serverID, target: nil, rules: rules, interactive: false))
            } catch let error as AirTTYConnError where error.code == .invalidRequest && rules.contains(where: \.enabled) {
                // A failed local plan drained this route. No future recovery may use its source.
                await events.bindProvider(.forwards(serverID), to: nil)
                throw error
            }
            guard result.ok else { throw AirTTYConnectionHTTP.protocolError(result.error) }
            await events.bindProvider(.forwards(serverID), to: nil)
            return result.statuses
        }
        return try await withProvider(
            target: target, source: credentialSource, interactive: interactive && mayAuthenticate,
            enabled: rules.contains(where: \.enabled), context: requestContext
        ) { operation in
            let request = AirTTYForwardsSyncRequest(
                serverID: serverID, target: operation.target, rules: rules,
                sessionID: operation.id, interactive: interactive && mayAuthenticate,
                requestID: operation.id, quickConnectActionID: operation.actionID
            )
            let result: AirTTYForwardsSyncResponse = try await post("/forwards/sync", request, operation: operation)
            guard result.ok else { throw AirTTYConnectionHTTP.protocolError(result.error) }
            let running = result.statuses.contains { $0.state == .active || $0.state == .reconnecting || $0.state == .authRequired }
            await events.bindProvider(.forwards(serverID), to: running ? operation.id : nil)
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
            body: AirTTYConnectionJSON.makeEncoder().encode(answer),
            beforeWrite: try await events.answerGate(promptID, answer: answer)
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
        _ request: Request,
        operation: AirTTYProviderOperation? = nil
    ) async throws -> Response {
        try await http.json(
            "POST",
            AirTTYConnectionHTTP.path(endpoint),
            body: AirTTYConnectionJSON.makeEncoder().encode(request),
            beforeWrite: operation?.writeGate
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

    public func reset(target: AirTTYConnectionTarget) async throws {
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

    public func engineOptions(target: AirTTYConnectionTarget) async throws -> AirTTYEngineOptions {
        try await post("/engine-options", AirTTYEngineOptionsRequest(target: target))
    }

    public func test(
        _ target: AirTTYConnectionTarget,
        timeoutSeconds: Int?,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYProbeReport {
        try await withProvider(target: target, source: credentialSource, interactive: interactive, context: requestContext) { operation in
            let request = AirTTYTestRequest(
                target: operation.target, sessionID: operation.id,
                timeoutSeconds: timeoutSeconds, interactive: interactive, requestID: operation.id, quickConnectActionID: operation.actionID
            )
            return try await post("/test", request, operation: operation)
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
        _ target: AirTTYConnectionTarget,
        publicKey: String,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> AirTTYDeployKeyResult {
        try await withProvider(target: target, source: credentialSource, interactive: interactive, context: requestContext) { operation in
            let request = AirTTYDeployKeyRequest(
                target: operation.target, publicKey: publicKey, sessionID: operation.id,
                interactive: interactive, requestID: operation.id, quickConnectActionID: operation.actionID
            )
            return try await post("/deploy-key", request, operation: operation)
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
