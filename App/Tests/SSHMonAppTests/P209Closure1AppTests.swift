import Darwin
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class P209Closure1AppTests: XCTestCase {
    // MARK: - Item 1 [P0 / R2]: Interactive & One-Time Password Confirmation Binding

    func testR2_InteractivePasswordConfirmationAfterHostMutationDoesNotOverwriteNewPassword() async throws {
        let serverID = UUID()
        let reference = AirTTYCredentialRef.server(serverID)
        let unmutatedID = UUID()
        let unmutatedRef = AirTTYCredentialRef.server(unmutatedID)
        let serverA = ServerDefinition(
            id: serverID,
            name: "host-a",
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            authentication: .password,
            usesSSHConfig: false
        )
        let serverC = ServerDefinition(
            id: unmutatedID,
            name: "host-c",
            host: "192.0.2.30",
            port: 22,
            username: "ops",
            authentication: .password,
            usesSSHConfig: false
        )
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [serverA, serverC], jumps: [])

        let store = InMemoryTagCredentialStore()
        let transport = LocalScriptedPresentationTransport()
        let client = ConnectionClient(transport: transport)
        let presentation = AirTTYConnectionPresentation.shared
        observeSharedPresentation(client, credentialStore: store, bindingRegistry: registry)

        let targetA = AirTTYConnectionTarget(
            serverID: serverID.uuidString,
            host: serverA.host,
            port: serverA.port,
            username: serverA.username,
            authMethod: "password",
            credentialRef: reference
        )
        let sessionID = "sess-c1-r2-interactive"
        let promptID = "prompt-c1-r2-interactive"
        let promptA = AirTTYPrompt(
            promptID: promptID,
            sessionID: sessionID,
            kind: .password,
            host: targetA.host,
            port: targetA.port,
            username: targetA.username,
            title: "Password",
            promptText: "Password:"
        )

        try await transport.present(promptA, target: targetA, snapshot: registry.snapshot(for: targetA), client: client)
        try await waitForAirTTYTerminalState("interactive prompt presented") {
            presentation.presentation.current?.prompt.id == promptID
        }
        let item = try XCTUnwrap(presentation.presentation.current)

        // Submit interactive password A with remember=true while auth is still in flight.
        presentation.answer(
            AirTTYPromptAnswer(accepted: true, secret: "tag:host-a", remember: true),
            for: item
        )
        try await transport.waitForPromptResponse(promptID: promptID, timeout: .seconds(5))

        let resolvedBefore = presentation.resolvedPasswordSaves
        // Before server A finishes authenticating, record A (same UUID) is edited to host B with password B.
        var serverB = serverA
        serverB.host = "203.0.113.55"
        try registry.performServerMutation(serverB) {
            try store.save(password: "tag:host-b", for: reference)
        }

        try await transport.accept(promptA)
        try await waitForAirTTYTerminalState("late confirmation resolved") {
            presentation.resolvedPasswordSaves == resolvedBefore + 1
        }

        XCTAssertEqual(
            store.tag(for: reference),
            "tag:host-b",
            "Late password confirmation for mutated server A MUST NOT overwrite host B's Keychain entry"
        )

        // Positive control: unmutated server C confirms and writes its password cleanly.
        let targetC = AirTTYConnectionTarget(
            serverID: unmutatedID.uuidString,
            host: serverC.host,
            port: serverC.port,
            username: serverC.username,
            authMethod: "password",
            credentialRef: unmutatedRef
        )
        let sessionC = "sess-c1-r2-positive"
        let promptCID = "prompt-c1-r2-positive"
        let promptC = AirTTYPrompt(
            promptID: promptCID,
            sessionID: sessionC,
            kind: .password,
            host: targetC.host,
            port: targetC.port,
            username: targetC.username,
            title: "Password",
            promptText: "Password:"
        )
        try await transport.present(promptC, target: targetC, snapshot: registry.snapshot(for: targetC), client: client)
        try await waitForAirTTYTerminalState("positive prompt presented") {
            presentation.presentation.current?.prompt.id == promptCID
        }
        let itemC = try XCTUnwrap(presentation.presentation.current)
        presentation.answer(
            AirTTYPromptAnswer(accepted: true, secret: "tag:host-c", remember: true),
            for: itemC
        )
        try await transport.waitForPromptResponse(promptID: promptCID, timeout: .seconds(5))
        try await transport.accept(promptC)
        try await waitForAirTTYTerminalState("positive confirmation resolved") {
            presentation.resolvedPasswordSaves == resolvedBefore + 2
        }
        XCTAssertEqual(store.tag(for: unmutatedRef), "tag:host-c")

        await transport.stop()
    }

    func testR2_ConnectionControllerOneTimePasswordConfirmationAfterHostMutationDoesNotOverwriteNewPassword() async throws {
        let serverID = UUID()
        let reference = AirTTYCredentialRef.server(serverID)
        let serverA = ServerDefinition(
            id: serverID,
            name: "host-a",
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            authentication: .password,
            usesSSHConfig: false
        )
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [serverA], jumps: [])

        let store = InMemoryTagCredentialStore()
        let dummyTransport = LocalScriptedPresentationTransport()
        let presentationClient = ConnectionClient(transport: dummyTransport)
        observeSharedPresentation(presentationClient, credentialStore: store, bindingRegistry: registry)
        let presentation = AirTTYConnectionPresentation.shared
        let resolvedBefore = presentation.resolvedPasswordSaves

        let service = P209MonitorService()
        var monitorHandles = service.base.openedMonitorHandles.makeAsyncIterator()
        let hostState = HostState(server: serverA, isDemo: false, defaults: .init())
        let controller = ConnectionController(
            model: hostState,
            service: service,
            credentialBindingRegistry: registry
        )

        let submission = PasswordSubmission(
            host: serverA.host,
            username: serverA.username,
            password: "tag:host-a",
            remember: true
        )
        controller.connect(automatic: false, password: submission)
        let opened = await monitorHandles.next()
        let handle = try XCTUnwrap(opened)

        // Before monitor A reaches .connected, mutate server A (same UUID) to host B and save host B's password.
        var serverB = serverA
        serverB.host = "203.0.113.55"
        hostState.updateServer(serverB)
        try registry.performServerMutation(serverB) {
            try store.save(password: "tag:host-b", for: reference)
        }

        try service.acceptPassword()
        try await waitForAirTTYTerminalState("one-time confirmation resolved") {
            presentation.resolvedPasswordSaves == resolvedBefore + 1
        }

        XCTAssertEqual(
            store.tag(for: reference),
            "tag:host-b",
            "Late one-time password confirmation from ConnectionController MUST NOT overwrite mutated host B's Keychain entry"
        )
        await handle.close()
        await controller.shutdown()
        await dummyTransport.stop()
    }
}

final class InMemoryTagCredentialStore: AirTTYCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AirTTYCredentialRef: String] = [:]

    var isAvailable: Bool { true }

    func save(password: String, for reference: AirTTYCredentialRef) throws {
        lock.withLock { values[reference] = password }
    }

    func tag(for reference: AirTTYCredentialRef) -> String? {
        lock.withLock { values[reference] }
    }
}

actor LocalScriptedPresentationTransport: ConnectionTransport {
    private let instance = "c1-r2-epoch"
    private var sockets: [FileDescriptorStream] = []
    private var tasks: [Task<Void, Never>] = []
    private let responses = AsyncStream<String>.makeStream()
    private var stopped = false

    func connect() throws -> FileDescriptorStream {
        guard !stopped else { throw CancellationError() }
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AirTTYSocketError.unavailable
        }
        let client = try FileDescriptorStream(owning: fds[0])
        let server = try FileDescriptorStream(owning: fds[1])
        sockets.append(server)
        tasks.append(Task { await self.handle(server) })
        return client
    }

    private var stream: FileDescriptorStream?

    private func send(_ name: String, body: Data) async throws {
        let socket = try XCTUnwrap(stream)
        let event = Data("event: \(name)\ndata: ".utf8) + body + Data("\n\n".utf8)
        try await socket.write(Data("\(String(event.count, radix: 16))\r\n".utf8) + event + Data("\r\n".utf8))
    }

    func present(_ prompt: AirTTYPrompt, target: AirTTYConnectionTarget,
                 snapshot: AirTTYAuthSnapshot, client: ConnectionClient) async throws {
        let epoch = try await client.events.providerEpoch()
        await client.events.updateLink(.up(epoch: epoch))
        let request = AirTTYProviderRequest(
            epoch: epoch, target: target, snapshot: snapshot,
            context: .init(source: .foreground, owner: UUID(uuidString: target.serverID)), interactive: true,
            isCurrent: { true }, read: { _, _ in .missing }, accepted: { _, _ in }
        )
        try await client.events.registerProviderRequest(prompt.sessionID, request: request)
        let encoded = try AirTTYConnectionJSON.makeEncoder().encode(prompt)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["requestIds"] = [prompt.sessionID]
        fields["serverId"] = target.serverID
        fields["flightId"] = "flight"
        fields["attemptId"] = "attempt"
        try await send("prompt", body: JSONSerialization.data(withJSONObject: fields))
    }

    func accept(_ prompt: AirTTYPrompt) async throws {
        let encoder = AirTTYConnectionJSON.makeEncoder()
        try await send("promptClosed", body: encoder.encode(
            AirTTYPromptClosedEvent(promptID: prompt.id, sessionID: prompt.sessionID, reason: .answered)
        ))
        try await send("authResult", body: encoder.encode(AirTTYAuthResult(
            flightID: "flight", attemptID: "attempt",
            endpoints: [.init(index: 0, promptID: prompt.id, passwordAccepted: true)]
        )))
    }

    func waitForPromptResponse(promptID: String, timeout: Duration) async throws {
        _ = try await nextAirTTYTestEvent(responses.stream, "directed password reply", timeout: timeout) { $0 == promptID }
    }

    func stop() async {
        stopped = true
        for sock in sockets { sock.close() }
        sockets.removeAll()
        responses.continuation.finish()
        for t in tasks { t.cancel() }
        for t in tasks { await t.value }
        tasks.removeAll()
    }

    private func handle(_ socket: FileDescriptorStream) async {
        defer { socket.close() }
        var buffer = Data()
        let sep = Data("\r\n\r\n".utf8)
        while buffer.range(of: sep) == nil {
            guard let chunk = try? await socket.read(maxBytes: 4096), !chunk.isEmpty else { return }
            buffer.append(chunk)
        }
        guard let delim = buffer.range(of: sep) else { return }
        let head = String(decoding: buffer[..<delim.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let path = String(parts[1])

        if method == "GET", path == "/v1/conn/hello" {
            let hello = AirTTYControlHello(protocol: .local, instanceId: instance)
            if let body = try? AirTTYConnectionJSON.makeEncoder().encode(hello) {
                let resp = Data(("HTTP/1.1 200 OK\r\nAirTTY-Instance: \(instance)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n").utf8) + body
                try? await socket.write(resp)
            }
            return
        }
        if method == "GET", path == "/v1/conn/events?provider=1" {
            let resp = Data(("HTTP/1.1 200 OK\r\nAirTTY-Instance: \(instance)\r\nAirTTY-Event-Epoch: \(instance)\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n").utf8)
            stream = socket
            try? await socket.write(resp)
            _ = try? await socket.read(maxBytes: 1)
            return
        }
        if method == "POST", path.hasPrefix("/v1/conn/prompts/") {
            let promptID = String(path.dropFirst("/v1/conn/prompts/".count))
            let resp = Data(("HTTP/1.1 200 OK\r\nAirTTY-Instance: \(instance)\r\nContent-Length: 0\r\n\r\n").utf8)
            try? await socket.write(resp)
            responses.continuation.yield(promptID)
            return
        }
    }
}

/// Exposes the confirmation at the same boundary at which ConnectionClient handles authResult.
final class P209MonitorService: ConnectionService {
    let base = FakeConnectionService()
    let confirmation = RW1Box<AirTTYAuthorizationConfirmation?>(nil)
    let configVersion = RW1Box<String?>(nil)
    func acceptPassword() throws {
        try XCTUnwrap(confirmation.value).finish(.init(index: 0, promptID: "manual", passwordAccepted: true))
    }
    func openMonitor(_ target: AirTTYConnectionTarget, options: AirTTYMonitorOptions, interactive: Bool,
                     credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle {
        confirmation.mutate { $0 = requestContext.confirmation }
        configVersion.mutate { $0 = credentialSource?.snapshot.configVersion }
        return try await base.openMonitor(target, options: options, interactive: interactive,
                                          credentialSource: credentialSource, requestContext: requestContext)
    }
    var ptySessions: any PTYSessionService { base.ptySessions }
    var trust: any TrustService { base.trust }
    var events: ConnectionEventStore { base.events }
    var preferences: any ConnectionPreferencesService { base.preferences }
    var maintenance: any ConnectionMaintenanceService { base.maintenance }
    func plan(_ target: AirTTYConnectionTarget) async throws -> AirTTYRoutePlan { try await base.plan(target) }
    func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws { try await base.respond(promptID: promptID, answer) }
    func reconnectNow(sessionID: String) async throws { try await base.reconnectNow(sessionID: sessionID) }
    func evictIdle(serverID: String) async throws -> Int { try await base.evictIdle(serverID: serverID) }
    func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async { await base.notifyEnvironment(event) }
    func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] { try await base.forwardStatuses(serverID: serverID) }
    func syncForwards(serverID: String, target: AirTTYConnectionTarget?, rules: [ForwardSpec],
                      interactive: Bool, credentialSource: (any AirTTYCredentialSource)?, mayAuthenticate: Bool,
                      requestContext: AirTTYConnectionRequestContext) async throws -> [AirTTYForwardStatus] {
        try await base.syncForwards(serverID: serverID, target: target, rules: rules, interactive: interactive,
                                    credentialSource: credentialSource, mayAuthenticate: mayAuthenticate, requestContext: requestContext)
    }
}
