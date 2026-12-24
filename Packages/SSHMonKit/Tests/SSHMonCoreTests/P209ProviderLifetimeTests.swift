import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

final class P209ProviderLifetimeTests: XCTestCase, @unchecked Sendable {
    func testRecoveryWhileAttachedAndAfterProviderReconnect() async throws {
        try await exercise(.pty)
    }

    func testAccountAdvanceWhilePTYOpenPullsOnceForNewBusiness() async throws {
        try await exercise(.accountAdvance)
    }

    func testDetachedPTYUntilDeletion() async throws { try await exercise(.delete) }
    func testMonitorUntilClose() async throws { try await exercise(.monitor) }
    func testForwardUntilStop() async throws { try await exercise(.forward) }

    func testColdResumeRegistersOnlyForLaterRecovery() async throws {
        try await exercise(.restart)
    }

    private enum Activity { case restart, pty, accountAdvance, delete, monitor, forward }

    private func exercise(_ kind: Activity) async throws {
        let server = ConnectionSocketScript()
        let epoch = "lifetime"
        let sync = "POST /v1/conn/forwards/sync"
        let target = try JSONDecoder().decode(AirTTYTicketRequest.self, from: wireFixture("p2-09/ticket.pty.request.json")).target
        let source = P209R2CountingSource(target: target, credentials: .init(password: "recovery-canary"))
        let context = AirTTYConnectionRequestContext(source: kind == .pty ? .foreground : .background)
        try await withSocketScriptCleanup(server: server) { cleanup in
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            let client = ConnectionClient(transport: server)
            cleanup { await client.events.stop() }
            var sse = try await server.request(scriptEvents, timeout: airTTYTestHangLimit)
            func pty(_ resume: AirTTYPTYResume?) async throws -> any PTYHandle {
                let frame = try AttachmentWireFixture.sessionFrame(ptySessionID: "owned", resumed: resume != nil, replayFrom: 0, replayUntil: 0)
                    + AttachmentWireFixture.routeFrame()
                await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
                await server.enqueue(scriptUpgrade("pty"), .upgrade(frame))
                return try await client.openPTY(target, size: connectionTestSize, term: "xterm", resume: resume,
                    interactive: kind == .pty, credentialSource: resume == nil ? source : nil, requestContext: context)
            }
            func forward(_ on: Bool, using provider: P209R2CountingSource = source) async throws {
                await server.enqueue(sync, .response(body: try wireFixture("forwards.sync.response.json")))
                _ = try await client.syncForwards(serverID: target.serverID, target: on ? target : nil,
                    rules: on ? [.init(id: "f", kind: .local, bindPort: 8080, targetHost: "localhost", targetPort: 80)] : [],
                    interactive: false, credentialSource: provider, requestContext: context)
            }
            var handle: (any PTYHandle)?
            var monitor: (any MonitorHandle)?
            var restored: AirTTYTerminalAttachment?
            switch kind {
            case .restart:
                let frame = try AttachmentWireFixture.sessionFrame(ptySessionID: "owned", resumed: true, replayFrom: 0, replayUntil: 0)
                    + AttachmentWireFixture.routeFrame()
                await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
                await server.enqueue(scriptUpgrade("pty"), .upgrade(frame))
                let attachment = AirTTYTerminalAttachment(service: client, target: target, size: connectionTestSize,
                    term: "xterm", credentialSource: source, requestContext: context)
                restored = attachment
                cleanup { await attachment.detach() }
                var iterator = attachment.events.makeAsyncIterator()
                await attachment.start(.restore(.init(ptySessionID: "owned", resumeOffset: 0)))
                guard case .attached(let info) = await iterator.next(), info.resumed else {
                    return XCTFail("Expected a cold resume")
                }
                XCTAssertEqual(source.readCount, 0)
            case .pty, .accountAdvance, .delete: handle = try await pty(nil)
            case .monitor:
                let json = String(decoding: try wireFixture("stream.monitor.route.json"), as: UTF8.self)
                    .split(whereSeparator: \.isNewline).joined()
                await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
                await server.enqueue(scriptUpgrade("monitor"), .upgrade(Data(("SM2\t" + json + "\n").utf8)))
                monitor = try await client.openMonitor(target, options: .init(), interactive: false,
                    credentialSource: source, requestContext: context)
            case .forward: try await forward(true)
            }
            let request = try await server.request(kind == .forward ? sync : scriptTicket)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            let id = try XCTUnwrap(json["requestId"] as? String)
            func pull(_ label: String, expect: Bool, requestID: String = id,
                      using provider: P209R2CountingSource = source) async throws {
                let answer = "POST /v1/conn/prompts/\(label)"
                await server.enqueue(answer, .response(status: "204 No Content"))
                let prompt = try fixtureJSON("p2-09/events.prompt.credential.json", replacing: [
                    "promptId": label, "requestIds": [requestID], "credentialRevision": provider.snapshot.revisions.target!
                ])
                let data = String(decoding: prompt, as: UTF8.self).split(whereSeparator: \.isNewline).joined()
                let before = provider.readCount
                try await sse.write(ConnectionScriptReply.chunk(Data("event: prompt\ndata: \(data)\n\n".utf8)))
                let reply = try await server.request(answer, timeout: airTTYTestHangLimit)
                // A recorded POST precedes the 204. Ending the provider at that
                // point cancels its HTTP exchange while the script is still writing.
                try await reply.waitForResponseComplete(timeout: airTTYTestHangLimit)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
                XCTAssertEqual(fields["password"] as? String, expect ? "recovery-canary" : nil)
                XCTAssertEqual(provider.readCount - before, expect ? 1 : 0)
                if expect { XCTAssertEqual(provider.lastReadSource, .background) }
            }
            try await pull("live", expect: true)
            switch kind {
            case .restart:
                XCTAssertEqual(source.readCount, 1)
                await restored?.detach()
                await server.enqueue("DELETE /v1/conn/pty-sessions/owned", .response(status: "204 No Content"))
                try await client.ptySessions.terminate(ptySessionID: "owned")
            case .accountAdvance:
                let updates = await client.events.updates()
                try await nextAirTTYTestEvent(updates, "original provider") { $0.link == .up(epoch: epoch) }
                let instance = try XCTUnwrap(sse.headers["airtty-instance"])
                source.invalidate()
                // Account rotation ends the chunked stream without changing the daemon epoch.
                // The new business must survive a failed registration within its wait budget.
                await server.enqueue(scriptEvents, .response(status: "503 Service Unavailable"))
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                try await sse.write(Data("0\r\n\r\n".utf8))
                try await nextAirTTYTestEvent(updates, "old provider ended") { $0.link == .down }
                let fresh = P209R2CountingSource(target: target, credentials: .init(password: "recovery-canary"))
                try await forward(true, using: fresh)
                sse = try await server.request(scriptEvents, index: 2, timeout: airTTYTestHangLimit)
                XCTAssertEqual(sse.headers["airtty-instance"], instance)
                let next = try await server.request(sync)
                XCTAssertEqual(next.headers["airtty-instance"], instance)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: next.body) as? [String: Any])
                let newID = try XCTUnwrap(fields["requestId"] as? String)
                XCTAssertNotEqual(newID, id)
                try await pull("new-account", expect: true, requestID: newID, using: fresh)
                XCTAssertEqual(fresh.readCount, 1)
                XCTAssertEqual(source.readCount, 1)
                await handle?.close()
            case .pty:
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                try await sse.sendEOF()
                sse = try await server.request(scriptEvents, index: 1, timeout: airTTYTestHangLimit)
                _ = await handle?.detach()
                handle = try await pty(.init(ptySessionID: "owned", resumeOffset: 0))
                let resumed = try await server.request(scriptTicket, index: 1)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: resumed.body) as? [String: Any])
                XCTAssertEqual(fields["requestId"] as? String, id)
                try await pull("reconnected", expect: true)
                await handle?.close()
            case .delete:
                _ = await handle?.detach()
                await server.enqueue("DELETE /v1/conn/pty-sessions/owned", .response(status: "204 No Content"))
                try await client.ptySessions.terminate(ptySessionID: "owned")
            case .monitor: await monitor?.close()
            case .forward: try await forward(false)
            }
            try await pull("ended", expect: false)
        }
    }
}
