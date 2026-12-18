import Foundation
import os
import XCTest
import SSHMonTestSupport
@testable import SSHMonCore

final class P209ProviderBusinessTests: XCTestCase, @unchecked Sendable {
    func testMaintenanceRegistersBeforePostAndOnlyAnswersDirectedNeed() async throws {
        let server = ConnectionSocketScript()
        let gate = ConnectionScriptGate()
        try await withSocketScriptCleanup(server: server, gates: [gate]) { cleanup in
            let epoch = "provider"
            let key = "POST /v1/conn/test"
            let answer = "POST /v1/conn/prompts/pr-1"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(key, .response(body: try wireFixture("test.response.json")).waitBeforeResponse(gate))
            await server.enqueue(answer, .response(status: "204 No Content"))
            let target = try JSONDecoder().decode(AirTTYTicketRequest.self, from: wireFixture("p2-09/ticket.pty.request.json")).target
            let source = AirTTYQuickConnectCredentialSource(target: target, oneTimeTarget: .init(password: "canary-secret"))
            let client = ConnectionClient(transport: server)
            let confirmation = AirTTYAuthorizationConfirmation()
            let work = Task {
                try await client.maintenance.test(target, interactive: false, credentialSource: source,
                                                  requestContext: .init(source: .foreground, confirmation: confirmation))
            }
            cleanup { work.cancel(); await client.events.stop() }
            let sse = try await server.request(scriptEvents, timeout: .seconds(3))
            let request = try await server.request(key, timeout: .seconds(3))
            XCTAssertEqual(request.headers["airtty-instance"], sse.headers["airtty-instance"])
            XCTAssertFalse(request.headers.keys.contains { $0.hasPrefix("airtty-auth-") })
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            XCTAssertNil(json["credentials"])
            XCTAssertNil(json["configVersion"])
            XCTAssertFalse(String(decoding: request.body, as: UTF8.self).contains("canary-secret"))
            let id = try XCTUnwrap(json["requestId"] as? String)
            let revision = try XCTUnwrap((json["target"] as? [String: Any])?["credentialRevision"] as? String)
            XCTAssertEqual(revision, source.snapshot.revisions.target)
            let prompt = try fixtureJSON("p2-09/events.prompt.credential.json",
                replacing: ["requestIds": [id], "credentialRevision": revision])
            let body = String(decoding: prompt, as: UTF8.self).split(whereSeparator: \.isNewline).joined()
            try await sse.write(ConnectionScriptReply.chunk(Data("event: prompt\ndata: \(body)\n\n".utf8)))
            let reply = try await server.request(answer, timeout: .seconds(3))
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
            XCTAssertEqual(fields["password"] as? String, "canary-secret")
            XCTAssertEqual(Set(fields.keys), ["promptId", "result", "accepted", "password"])
            gate.release()
            _ = try await work.value
            // HTTP and SSE use independent sockets. The result can arrive after the response.
            let result = try wireFixture("p2-09/events.authResult.json")
            let line = String(decoding: result, as: UTF8.self).split(whereSeparator: \.isNewline).joined()
            try await sse.write(ConnectionScriptReply.chunk(Data("event: authResult\ndata: \(line)\n\n".utf8)))
            let accepted = try await withAirTTYTestDeadline("late provider confirmation") { await confirmation.result() }
            XCTAssertEqual(accepted?.promptID, "pr-1")
        }
    }
}
