import Foundation
import SSHMonTestSupport
import os
import XCTest
@testable import SSHMonCore

@MainActor
final class P209ProviderEventTests: XCTestCase {
    func testProviderHandshakeMatchesGoAndRejectsLegacy() throws {
        let local = AirTTYProtocolHandshake.local
        let hello = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYControlHello.self, from: wireFixture("p2-11/hello.response.json")
        )
        XCTAssertEqual(local.protocolVersion, hello.protocol.protocolVersion)
        XCTAssertEqual(local.minProtocolVersion, hello.protocol.minProtocolVersion)
        XCTAssertEqual(Set(local.capabilities ?? []), Set(hello.protocol.capabilities ?? []))
        var legacy = local
        legacy.protocolVersion = "1.0"
        legacy.minProtocolVersion = "1.0"
        XCTAssertEqual(local.evaluate(legacy), .upgradeRequired)
    }

    func testMissingProviderStopsBeforeSubscription() async throws {
        try await withAttachmentServer { server in
            let hello = try AirTTYConnectionJSON.makeDecoder().decode(
                AirTTYControlHello.self, from: wireFixture("p2-09/hello.response.providerMissing.json")
            )
            await server.enqueue(scriptHello, try .hello(instance: hello.instanceId, handshake: hello.protocol))
            let http = AirTTYConnectionHTTP(transport: server)
            do {
                try await http.events(lastEventID: nil) { _, _ in XCTFail() } receive: { _ in XCTFail() }
                XCTFail("Missing provider capability accepted")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .upgradeRequired)
                XCTAssertEqual(error.upgrade?.missingCapabilities, ["conn.credentialProvider"])
            }
            let subscriptions = await server.requestCount(scriptEvents)
            XCTAssertEqual(subscriptions, 0)
        }
    }
}

private func directedBytes(_ name: String, _ body: Data) -> Data {
    let json = String(decoding: body, as: UTF8.self).split(whereSeparator: \.isNewline).joined()
    return Data("event: \(name)\ndata: \(json)\n\n".utf8)
}

extension P209ProviderEventTests {
    private func request(
        epoch: String, alias: String? = nil, current: @escaping @Sendable () -> Bool = { true },
        read: @escaping @Sendable (AirTTYCredentialPrompt) async -> AirTTYCredentialAnswer.Result = { _ in
            XCTFail("Unexpected read")
            return .unavailable
        }, accepted: @escaping @Sendable (String, Int) -> Void = { _, _ in XCTFail("Unexpected confirmation") }
    ) throws -> AirTTYProviderRequest {
        var target = try JSONDecoder().decode(AirTTYTicketRequest.self, from: wireFixture("p2-09/ticket.pty.request.json")).target
        if let alias {
            target.sshConfigAlias = alias
            target.host = alias
            target.port = 2200
            target.username = "local"
        }
        let snapshot = AirTTYAuthSnapshot(binding: .init(target: target), configVersion: "test",
            revisions: .init(target: target.credentialRevision, hops: [:]))
        return .init(epoch: epoch, target: target, snapshot: snapshot, context: .init(source: .foreground),
                     interactive: true, isCurrent: current, read: { prompt, _ in await read(prompt) }, accepted: accepted)
    }

    func testDirectedPullForResolvedSSHConfigAliasUsesSubscriptionIdentityAndLeavesPublicCursorAlone() async throws {
        try await withAttachmentServer { server in
            let epoch = "provider-epoch"
            let key = "POST /v1/conn/prompts/pr-1"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch, seq: 42)))
            let client = ConnectionClient(transport: server)
            let sse = try await server.request(scriptEvents, timeout: .seconds(3))
            let instance = try XCTUnwrap(sse.headers["airtty-instance"])
            XCTAssertNotEqual(instance, epoch)
            XCTAssertFalse(instance.isEmpty)
            XCTAssertEqual(sse.headers["airtty-protocol"], "2.0")
            let updates = await client.events.updates()
            try await nextAirTTYTestEvent(updates, "provider registered") { $0.link == .up(epoch: epoch) }
            let data = try wireFixture("p2-09/events.prompt.credential.json")
            let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: data)
            let count = OSAllocatedUnfairLock(initialState: 0)
            let request = try request(epoch: epoch, alias: "prod", read: { value in
                XCTAssertEqual(value, prompt)
                count.withLock { $0 += 1 }
                return .available([.password("fixture-only")])
            })
            let id = try XCTUnwrap(prompt.requestIDs.first)
            try await client.events.registerProviderRequest(id, request: request)
            for (offset, expected) in ["available", "stale", "unavailable"].enumerated() {
                await server.enqueue(key, .response(status: "204 No Content"))
                let body = offset == 1 ? try fixtureJSON("p2-09/events.prompt.credential.json",
                    replacing: ["credentialRevision": UUID().uuidString.lowercased()]) : data
                if offset == 2 { await client.events.finishProviderRequest(id) }
                try await sse.write(ConnectionScriptReply.chunk(directedBytes("prompt", body)))
                let reply = try await server.request(key, index: offset, timeout: .seconds(3))
                XCTAssertEqual(reply.headers["airtty-instance"], instance)
                let golden = try wireFixture("p2-09/prompts.credential.\(expected).request.json")
                XCTAssertEqual(try JSONSerialization.jsonObject(with: reply.body) as? NSDictionary,
                               try JSONSerialization.jsonObject(with: golden) as? NSDictionary)
                let closed = try fixtureJSON("events.promptClosed.json", replacing: ["promptId": "pr-1"])
                try await sse.write(ConnectionScriptReply.chunk(directedBytes("promptClosed", closed)))
            }
            try await sse.write(ConnectionScriptReply.chunk(directedBytes("authResult", wireFixture("p2-09/events.authResult.json"))))
            try await sse.sendSSE("daemonStatus", "\(epoch):43", wireFixture("q51/daemon-status-event.json"))
            let state = try await nextAirTTYTestEvent(updates, "public cursor still live") { $0.daemonStatusRevision == 42 }
            XCTAssertTrue(state.prompts.isEmpty)
            XCTAssertEqual(count.withLock { $0 }, 1)
            let cursor = await client.events.lastEventID
            XCTAssertEqual(cursor, "\(epoch):43")
            await client.events.stop()
        }
    }

    func testResolvedTransitStillRequiresRecordAtExactIndexAndRevision() throws {
        var target = try request(epoch: "epoch").target
        let revision = UUID().uuidString.lowercased()
        target.jumpChain = ["outer", "inner"].map {
            .init(id: $0, host: $0, port: 2200, username: "user", credentialRevision: revision)
        }
        let snapshot = AirTTYAuthSnapshot(binding: .init(target: target), configVersion: "test",
            revisions: .init(target: target.credentialRevision, hops: ["outer": revision, "inner": revision]))
        let owner = AirTTYProviderRequest(epoch: "epoch", target: target, snapshot: snapshot,
            context: .init(source: .foreground), interactive: true, isCurrent: { true },
            read: { _, _ in .unavailable }, accepted: { _, _ in })
        func prompt(_ id: String, revision: String) throws -> AirTTYCredentialPrompt {
            let endpoint: [String: Any] = ["role": "transit", "index": 1, "recordId": id,
                                          "host": "192.0.2.20", "port": 22, "username": "resolved"]
            return try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: fixtureJSON(
                "p2-09/events.prompt.credential.json", replacing: ["endpoint": endpoint, "credentialRevision": revision]))
        }
        XCTAssertNil(try owner.rejection(prompt("inner", revision: revision)))
        guard case .unavailable = try owner.rejection(prompt("outer", revision: revision)) else {
            return XCTFail("Same revision cannot authorize another hop")
        }
        guard case .stale = try owner.rejection(prompt("inner", revision: UUID().uuidString.lowercased())) else {
            return XCTFail("Wrong revision")
        }
    }

    func testWrongEndpointKindAndRevisionFailBeforeRead() throws {
        let request = try request(epoch: "epoch")
        let file = "p2-09/events.prompt.credential.json"
        let data = try wireFixture(file)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let endpoint = try XCTUnwrap(object["endpoint"] as? [String: Any])
        for (key, value) in ["index": 1, "recordId": "other", "role": "transit"] as [String: Any] {
            var changed = endpoint
            changed[key] = value
            let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: fixtureJSON(file, replacing: ["endpoint": changed]))
            guard case .unavailable = request.rejection(prompt) else { return XCTFail(key) }
        }
        for needs in [[], ["password", "privateKey"], ["passphrase"], ["password", "password"], ["externalKeyCertificates"]] {
            let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: fixtureJSON(file, replacing: ["need": needs]))
            guard case .unavailable = request.rejection(prompt) else { return XCTFail("\(needs)") }
        }
        let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: data)
        let stale = try self.request(epoch: "epoch", current: { false })
        guard case .stale = stale.rejection(prompt) else { return XCTFail("Stale snapshot") }
        let extra = AirTTYCredentialAnswer.Result.available([.password("one"), .privateKey("two")])
        guard case .unavailable = extra.restricted(to: prompt, declaration: request.snapshot.binding.declaration)
            else { return XCTFail("Unrequested material was not blocked") }
    }

    func testRejectsPublicPromptAndUnnumberedState() throws {
        XCTAssertThrowsError(try AirTTYSSEEventPayload(type: .prompt, data: wireFixture("events.prompt.json")))
        XCTAssertThrowsError(try AirTTYProviderEvent(event: "state", data: wireFixture("events.state.json")))
        XCTAssertThrowsError(try AirTTYProviderEvent(event: "prompt", data: wireFixture("events.prompt.json")))
    }
}

extension P209ProviderEventTests {
    func testInteractiveRequiresOwnerAndOnlySubmittedCandidateIsConfirmedOnce() async throws {
        try await withAttachmentServer { server in
            let epoch = "auth-epoch"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            let client = ConnectionClient(transport: server)
            let sse = try await server.request(scriptEvents, timeout: .seconds(3))
            let updates = await client.events.updates()
            try await nextAirTTYTestEvent(updates, "provider live") { $0.link == .up(epoch: epoch) }
            let confirmed = OSAllocatedUnfairLock(initialState: [String]())
            let owner = try request(epoch: epoch, alias: "prod", accepted: { id, index in
                confirmed.withLock { $0.append("\(id):\(index)") }
            })
            try await client.events.registerProviderRequest("local", request: owner)
            func message(_ id: String, _ requests: [String]) throws -> Data {
                try directedBytes("prompt", fixtureJSON("events.prompt.challenge.json", replacing: [
                    "kind": "password", "promptId": id, "serverId": "airtty-example",
                    "flightId": "flight-1", "attemptId": "attempt-1", "requestIds": requests
                ]))
            }
            let prompts = try message("foreign", ["other"]) + message("pr-1", ["other", "local"])
            try await sse.write(ConnectionScriptReply.chunk(prompts))
            let state = try await nextAirTTYTestEvent(updates, "selected prompt") { $0.prompts["pr-1"] != nil }
            XCTAssertEqual(Set(state.prompts.keys), ["pr-1"])
            let key = "POST /v1/conn/prompts/pr-1"
            await server.enqueue(key, .response(status: "204 No Content"))
            try await client.respond(promptID: "pr-1", .init(accepted: true, secret: "fixture-only", remember: true))
            let post = try await server.request(key, timeout: .seconds(3))
            XCTAssertEqual(post.headers["airtty-instance"], sse.headers["airtty-instance"])
            let closed = try fixtureJSON("events.promptClosed.json", replacing: ["promptId": "pr-1"])
            let wrong = try fixtureJSON("p2-09/events.authResult.json", replacing: ["attemptId": "another"])
            try await sse.write(ConnectionScriptReply.chunk(directedBytes("promptClosed", closed) + directedBytes("authResult", wrong)))
            try await sse.sendSSE("state", "\(epoch):1", connectedState())
            try await nextAirTTYTestEvent(updates, "answered but unconfirmed") { !$0.sessions.isEmpty }
            XCTAssertTrue(confirmed.withLock { $0.isEmpty })
            let result = try directedBytes("authResult", wireFixture("p2-09/events.authResult.json"))
            try await sse.write(ConnectionScriptReply.chunk(result + result))
            try await sse.sendSSE("daemonStatus", "\(epoch):2", wireFixture("q51/daemon-status-event.json"))
            try await nextAirTTYTestEvent(updates, "result drained") { $0.daemonStatusRevision == 42 }
            XCTAssertEqual(confirmed.withLock { $0 }, ["pr-1:0"])
            await client.events.finishProviderRequest("local")
            await client.events.stop()
        }
    }

    func testFinishingRequestCancelsSuspendedReadWithoutHoldingSSE() async throws {
        try await withAttachmentServer { server in
            let epoch = "cancel-epoch"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            let client = ConnectionClient(transport: server)
            let sse = try await server.request(scriptEvents, timeout: .seconds(3))
            let updates = await client.events.updates()
            try await nextAirTTYTestEvent(updates, "provider live") { $0.link == .up(epoch: epoch) }
            let started = ConnectionScriptGate(), release = ConnectionScriptGate(), cancelled = ConnectionScriptGate()
            defer { release.release() }
            let owner = try request(epoch: epoch, read: { _ in
                started.release()
                await withTaskCancellationHandler {
                    try? await release.wait()
                } onCancel: {
                    cancelled.release()
                }
                return .available([.password("late")])
            })
            let data = try wireFixture("p2-09/events.prompt.credential.json")
            let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: data)
            let id = try XCTUnwrap(prompt.requestIDs.first)
            try await client.events.registerProviderRequest(id, request: owner)
            try await sse.write(ConnectionScriptReply.chunk(directedBytes("prompt", data)))
            try await started.wait("read entered")
            try await sse.sendSSE("daemonStatus", "\(epoch):1", wireFixture("q51/daemon-status-event.json"))
            try await nextAirTTYTestEvent(updates, "reader still draining") { $0.daemonStatusRevision == 42 }
            await client.events.finishProviderRequest(id)
            try await cancelled.wait("reader cancelled")
            release.release()
            let posts = await server.requestCount("POST /v1/conn/prompts/pr-1")
            XCTAssertEqual(posts, 0)
            await client.events.stop()
        }
    }
}
