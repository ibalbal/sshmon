import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionClientSocketTests: XCTestCase {
    func testInteractiveClientSendsInteractiveStreamAndMaintenanceRequests() async throws {
        struct AuthenticationMode: Decodable {
            let interactive: Bool
        }

        let server = ConnectionSocketScript()
        let testPath = "POST /v1/conn/test"
        let failure = AirTTYConnError(code: .hostKeyUnknown, message: "Unknown host key", stage: .auth)
        let errorBody = try AirTTYConnectionJSON.makeEncoder().encode(failure)
        for path in [scriptTicket, testPath] {
            await server.enqueue(path, .response(status: "403 Forbidden", body: errorBody))
        }
        let client = ConnectionClient(transport: server)
        do {
            _ = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: true,
                requestContext: .init(source: .foreground)
            )
            XCTFail("An unknown host key must end the PTY request")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }
        do {
            _ = try await client.maintenance.test(
                connectionTestTarget, timeoutSeconds: nil, interactive: true,
                requestContext: .init(source: .foreground)
            )
            XCTFail("An unknown host key must end the maintenance request")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }
        for path in [scriptTicket, testPath] {
            let request = try await server.request(path)
            let mode = try AirTTYConnectionJSON.makeDecoder().decode(AuthenticationMode.self, from: request.body)
            XCTAssertTrue(mode.interactive, path)
        }
        await server.stop()
    }

    func testExplicitPromptCancellationSendsTheBrokerCancellationReason() async throws {
        let server = ConnectionSocketScript()
        let epoch = "cancellation"
        await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
        let path = "POST /v1/conn/prompts/prompt-test"
        await server.enqueue(path, .response(status: "204 No Content", body: Data()))
        let client = ConnectionClient(transport: server)
        let sse = try await server.request(scriptEvents, timeout: .seconds(3))
        let updates = await client.events.updates()
        try await nextAirTTYTestEvent(updates, "provider active") { $0.link == .up(epoch: epoch) }
        try await registerTestPromptSource(client, epoch: epoch, sessionID: "session-example")
        try await sse.sendDirectedPrompt(fixtureJSON("events.prompt.challenge.json", replacing: ["promptId": "prompt-test"]))
        try await nextAirTTYTestEvent(updates, "directed challenge") { $0.prompts["prompt-test"] != nil }
        let cancel = AirTTYPromptAnswer(promptID: "prompt-test", accepted: false, reason: .cancelled)
        try await client.respond(promptID: "prompt-test", cancel)
        let request = try await server.request(path)
        XCTAssertEqual(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPromptAnswer.self, from: request.body), cancel)
        await server.stop()
    }

    func testTrustRemovalSendsEntryIDWithoutRequestBody() async throws {
        let server = ConnectionSocketScript()
        let entries = try ConnectionContractHarness.loadContractFixture(named: "trust.get.response.json")
        let entryID = try XCTUnwrap(AirTTYConnectionJSON.makeDecoder().decode([AirTTYTrustEntry].self, from: entries).first?.id)
        let path = "DELETE /v1/conn/trust/\(entryID)"
        await server.enqueue(path, .response(status: "204 No Content", body: Data()))
        let client = ConnectionClient(transport: server)
        try await client.trust.remove(id: entryID)
        let request = try await server.request(path)
        XCTAssertTrue(request.body.isEmpty)
        await server.stop()
    }

    func testPTYSocketsClassifyConnectionFailuresBeforeUpgrade() async throws {
        let cases: [(AirTTYSocketError, AirTTYConnectionErrorCode, String, Bool)] = [
            (.unavailable, .daemonUnavailable, "Connection service unavailable", true),
            (.invalidSocketPath, .daemonRejected, "Connection service socket path is invalid", false),
            (.permissionDenied, .daemonRejected, "Connection service socket access was denied", false),
            (.peerUIDMismatch, .daemonRejected, "Connection service socket belongs to a different user", false),
            (.timedOut, .timedOut, "Connection request timed out", true),
        ]
        for (socketError, code, message, retryable) in cases {
            let client = ConnectionClient(transport: FailingConnectionTransport(error: socketError))
            do {
                _ = try await client.openPTY(
                    connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                    requestContext: .init(source: .background)
                )
                XCTFail("Expected PTY socket connection to fail")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error, AirTTYConnError(code: code, message: message, retryable: retryable, stage: .channel))
            }
        }
    }

    func testHTTPRejectsClientOnlyErrorsFromWire() async throws {
        let server = ConnectionSocketScript()
        let client = ConnectionClient(transport: server)
        for code in [AirTTYConnectionErrorCode.daemonUnavailable, .daemonRejected] {
            let errorBody = try AirTTYConnectionJSON.makeEncoder().encode(
                AirTTYConnError(code: code, message: "wire error", stage: .channel)
            )
            await server.enqueue(scriptTicket, .response(status: "503 Service Unavailable", body: errorBody))
            do {
                _ = try await client.openPTY(
                    connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                    requestContext: .init(source: .background)
                )
                XCTFail("Expected a protocol error for a client-only wire error")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .internal)
                XCTAssertEqual(error.stage, .channel)
                XCTAssertFalse(error.retryable)
            }
        }
        await server.stop()
    }

    func testPlanDecodesChunkedGoldenAndSendsExactTarget() async throws {
        let server = ConnectionSocketScript()
        let target = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnectionTarget.self, from: wireFixture("plan.request.json"))
        let expected = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYRoutePlan.self, from: wireFixture("plan.response.json"))
        await server.enqueue("POST /v1/conn/plan", .response(body: try wireFixture("plan.response.json"), chunked: true))
        let client = ConnectionClient(transport: server)

        let plan = try await client.plan(target)
        XCTAssertEqual(plan, expected)
        let request = try await server.request("POST /v1/conn/plan")
        XCTAssertEqual(request.headers["content-type"], "application/json")
        XCTAssertEqual(
            try ContractJSONValue.parse(request.body),
            try ContractJSONValue.parse(wireFixture("plan.request.json"))
        )
        await server.stop()
    }

    func testHTTPPolicyDeniedPreservesWireReasonAndDetail() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(
            scriptUpgrade("sftp"),
            .response(status: "403 Forbidden", body: try wireFixture("q36/error.response.json"))
        )
        let client = ConnectionClient(transport: server)
        do {
            _ = try await client.openSFTP(
                connectionTestTarget, interactive: false,
                requestContext: .init(source: .background)
            )
            XCTFail("Expected the SFTP upgrade to be denied")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, try AirTTYConnectionJSON.makeDecoder().decode(
                AirTTYConnError.self, from: wireFixture("q36/error.response.json")
            ))
            XCTAssertEqual(error.reason, .expired)
            XCTAssertFalse(error.retryable)
        }
        await server.stop()
    }

    func testUpgradePreservesSFTPRemainderAndCloseWakesActualSocketRead() async throws {
        let server = ConnectionSocketScript()
        let observer = SocketConnectObserver(server)
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let banner = Data([0, 0, 0, 5, 2, 0, 0, 0, 3])
        await server.enqueue(scriptEvents, .stream(epoch: "sftp-banner"))
        await server.enqueue(scriptUpgrade("sftp"), try sftpReadyReply(server, epoch: "sftp-banner", bytes: banner))
        let client = ConnectionClient(transport: observer)
        observer.beginCapture()
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false,
            requestContext: .init(source: .foreground)
        )
        let capturedSockets = observer.endCapture()
        let peer = try await server.request(scriptUpgrade("sftp"))
        XCTAssertEqual(peer.headers["upgrade"], "sshmon-bridge")
        XCTAssertEqual(peer.headers["connection"]?.lowercased(), "upgrade")

        do {
            let received = try await withAirTTYTestDeadline("SFTP upgrade banner", unblock: { peer.socket.close() }) {
                var data = Data()
                while data.count < banner.count {
                    let bytes = try await sftp.read(maxBytes: banner.count - data.count)
                    guard !bytes.isEmpty else { throw ConnectionTestFailure.unexpectedEOF }
                    data.append(bytes)
                }
                return data
            }
            XCTAssertEqual(received, banner)
            let input = Data([0, 0, 0, 5, 1, 0, 0, 0, 3])
            try await sftp.write(input)
            let serverInput = try await withAirTTYTestDeadline("SFTP request on peer", unblock: { peer.socket.close() }) {
                try await ConnectionScriptRequest.readExactly(input.count, from: peer.socket)
            }
            XCTAssertEqual(serverInput, input)

            let progress = SocketReadProgress()
            let readEnteredRecv = ConnectionScriptGate()
            for socket in capturedSockets {
                socket.setBeforeReceiveHook { readEnteredRecv.release() }
            }
            let suspendedRead = Task {
                let result: Result<Data, any Error>
                do { result = .success(try await sftp.read(maxBytes: 8)) }
                catch { result = .failure(error) }
                await progress.finish()
                return result
            }
            defer {
                for socket in capturedSockets { socket.setBeforeReceiveHook(nil) }
                suspendedRead.cancel()
            }
            try await withAirTTYTestDeadline(
                "SFTP read entered socket recv",
                unblock: { readEnteredRecv.fail(CancellationError()); peer.socket.close() }
            ) {
                try await readEnteredRecv.wait()
            }
            let finishedBeforeClose = await progress.finished
            XCTAssertFalse(finishedBeforeClose, "The peer is open and sent no bytes")
            let completion = try await withAirTTYTestDeadline(
                "SFTP read released by close", timeout: .seconds(1), unblock: { peer.socket.close() }
            ) {
                await sftp.close()
                return await suspendedRead.value
            }
            switch completion {
            case .success(let data): XCTAssertTrue(data.isEmpty)
            case .failure(let error): XCTAssertTrue(error is CancellationError, "Unexpected close error: \(error)")
            }
            // The test peer is still open. Only the client's close woke the blocking read.
            await server.stop()
        } catch {
            await sftp.close()
            peer.socket.close()
            await server.stop()
            throw error
        }
    }

    func testExecReplaysGoldenRouteAndDecodesIndependentOutputStreams() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let route = try wireFixture("stream.exec.route.json")
        let exit = Data(#"{"exitCode":17}"#.utf8)
        let stdout = Data("exec output\n".utf8)
        let stderr = Data("exec diagnostic\n".utf8)
        let bytes = streamFrame(4, route) + streamFrame(1, stdout) + streamFrame(2, stderr) + streamFrame(3, exit)
        await server.enqueue(scriptUpgrade("exec"), .upgrade(bytes))
        let client = ConnectionClient(transport: server)

        let exec = try await client.openExec(
            connectionTestTarget, command: "echo output", interactive: false,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(exec.route, try AirTTYConnectionJSON.makeDecoder().decode(AirTTYRoute.self, from: route))
        let peer = try await server.request(scriptUpgrade("exec"))
        let actualStdout = try await withAirTTYTestDeadline("Exec stdout", unblock: { peer.socket.close() }) {
            await collectBytes(exec.stdout)
        }
        let actualStderr = try await withAirTTYTestDeadline("Exec stderr", unblock: { peer.socket.close() }) {
            await collectBytes(exec.stderr)
        }
        let actualExit = try await exec.waitExit()
        XCTAssertEqual(actualStdout, stdout)
        XCTAssertEqual(actualStderr, stderr)
        XCTAssertEqual(actualExit, 17)
        await server.stop()
    }

    func testMonitorDecodesGoldenRouteBeforeMetricsAndSendsControlLines() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let route = try wireFixture("stream.monitor.route.json")
        let routeJSON = String(decoding: route, as: UTF8.self).split(whereSeparator: \.isNewline).joined()
        let routeLine = "SM2\t" + routeJSON + "\n"
        let metric = "SM2\t" + #"{"sequence":1,"uptime":23,"bootID":"fixture"}"#
        let wire = Data((routeLine + routeLine + metric + "\r\n").utf8)
        await server.enqueue(scriptUpgrade("monitor"), .upgrade(wire))
        let client = ConnectionClient(transport: server)

        let monitor = try await client.openMonitor(
            connectionTestTarget, options: AirTTYMonitorOptions(), interactive: false,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(monitor.route.engine, .sshcore)
        XCTAssertEqual(monitor.route.rttMs, 12)
        let peer = try await server.request(scriptUpgrade("monitor"))
        let observed = try await withAirTTYTestDeadline("Monitor metrics line", unblock: { peer.socket.close() }) {
            for try await line in monitor.lines { return line }
            throw ConnectionTestFailure.unexpectedEOF
        }
        XCTAssertEqual(observed, metric)
        try await monitor.setDetailActive(true)
        try await monitor.setDetailActive(false)
        let controls = Data("detail\nbasic\n".utf8)
        let actualControls = try await withAirTTYTestDeadline("Monitor detail controls", unblock: { peer.socket.close() }) {
            try await ConnectionScriptRequest.readExactly(controls.count, from: peer.socket)
        }
        XCTAssertEqual(actualControls, controls)
        await monitor.close()
        await server.stop()
    }

    func testPTYOverflowRecoveryUsesMaximumOffsetAndDeductsAcrossFrames() async throws {
        // Monotonic resumed cases + replacement session baseline reset (resumed: false).
        let cases: [(offset: UInt64, replayFrom: UInt64, resumed: Bool, expected: UInt64)] = [
            (20, 20, true, 4100), (8192, 8192, true, 8199),
            (20, 8192, true, 8199), (8192, 0, false, 4100)
        ]
        for entry in cases {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let session = try fixtureJSON(
                "pty-session-control.json",
                replacing: ["resumed": entry.resumed, "replayFrom": entry.replayFrom, "replayUntil": entry.replayFrom]
            )
            let generation = try fixtureJSON(
                "p2/pty.control.outputGeneration.json",
                replacing: ["shellGeneration": 1, "atOffset": entry.replayFrom]
            )
            let initial = streamFrame(8, session)
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
            let replay = streamFrame(8, generation)
                + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: entry.replayFrom))
                + streamFrame(1, Data("pre".utf8))
                + streamFrame(8, try wireFixture("p1-03g/pty-overflow-reset.json"))
                + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: max(entry.replayFrom + 3, 4096)))
                + streamFrame(1, Data("12".utf8))
                + streamFrame(1, Data("345real".utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(initial + replay))
            let client = ConnectionClient(transport: server)
            let pty = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: AirTTYPTYResume(ptySessionID: "pty-session-example", resumeOffset: entry.offset),
                interactive: false,
                requestContext: .init(source: .background)
            )
            XCTAssertEqual(pty.resumed, entry.resumed)
            XCTAssertEqual(pty.ptySessionID, "pty-session-example")

            let peer = try await server.request(scriptUpgrade("pty"))
            let output = try await withAirTTYTestDeadline("Resumed PTY output", unblock: { peer.socket.close() }) {
                var bytes = Data()
                for await chunk in pty.output {
                    bytes.append(chunk)
                    if bytes.count >= 12 { return bytes }
                }
                return bytes
            }
            XCTAssertEqual(output, Data("pre12345real".utf8))
            let cursor = await pty.detach()
            XCTAssertEqual(cursor, entry.expected)
            let (type, payload) = try await withAirTTYTestDeadline("PTY detach frame", unblock: { peer.socket.close() }) {
                try await peer.readFrame()
            }
            XCTAssertEqual(type, 9)
            XCTAssertTrue(payload.isEmpty)
            let completion = try await pty.waitExit()
            XCTAssertNil(completion)
            await server.stop()
        }

        // Same hosted session resume with regressed replayFrom (0 < 8192) must fail with protocol error (M6).
        let badServer = ConnectionSocketScript()
        await badServer.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let badSession = try fixtureJSON("pty-session-control.json", replacing: ["resumed": true, "replayFrom": 0, "replayUntil": 0])
        await badServer.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, badSession) + streamFrame(8, try wireFixture("stream.pty.route.json"))))
        do {
            let unexpected = try await ConnectionClient(transport: badServer).openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: AirTTYPTYResume(ptySessionID: "pty-session-example", resumeOffset: 8192),
                interactive: false, requestContext: .init(source: .background)
            )
            await unexpected.close()
            XCTFail("Expected non-retryable protocol error when resumed replayFrom regresses")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .internal); XCTAssertEqual(error.stage, .channel); XCTAssertFalse(error.retryable)
        }
        await badServer.stop()
    }

    func testSocketScriptRecordsRequestBeforePhasedWritesAndInjectsActiveEOF() async throws {
        let server = ConnectionSocketScript()
        let allowBatch1 = ConnectionScriptGate()
        let batch1Written = ConnectionScriptGate()
        let allowEOF = ConnectionScriptGate()
        let batch1 = Data("phased-chunk-1".utf8)
        let batch2 = Data("phased-chunk-2".utf8)
        let reply = ConnectionScriptReply.upgrade(steps: [
            .wait(allowBatch1),
            .writeChunked(batch1 + batch2, chunkSize: 7),
            .signal(batch1Written),
            .wait(allowEOF),
            .sendEOF,
        ])
        await server.enqueue(scriptUpgrade("sftp"), reply)
        let http = AirTTYHTTPClient(transport: server)
        let stream = try await http.open(
            method: "GET",
            path: "/v1/conn/stream/sftp?ticket=example-single-use-ticket",
            headers: ["Connection": "Upgrade", "Upgrade": "sshmon-bridge"]
        )
        defer { stream.close() }

        // Request must already be recorded while phased steps are still blocked on allowBatch1.
        let peer = try await withAirTTYTestDeadline("request recorded before phased steps") {
            try await server.request(scriptUpgrade("sftp"))
        }
        XCTAssertFalse(batch1Written.isOpened)
        allowBatch1.release()
        try await withAirTTYTestDeadline("phased batch written", unblock: { allowBatch1.release() }) {
            try await batch1Written.wait()
        }

        let expected = batch1 + batch2
        let received = try await withAirTTYTestDeadline("phased bytes", unblock: { peer.close() }) {
            try await stream.readExactly(expected.count)
        }
        XCTAssertEqual(received, expected)

        // Inject write-side EOF via SHUT_WR and confirm response completion barrier opens.
        allowEOF.release()
        try await withAirTTYTestDeadline("response completion barrier", unblock: { peer.close() }) {
            try await peer.waitForResponseComplete()
        }
        let eof = try await withAirTTYTestDeadline("active EOF observed by client", unblock: { peer.close() }) {
            try await stream.read(maxBytes: 16)
        }
        XCTAssertTrue(eof.isEmpty)

        // Write half is closed, but the server read half remains open for client-to-server bytes.
        let trailing = Data("after-half-close".utf8)
        try await stream.write(trailing)
        let readAfterEOF = try await withAirTTYTestDeadline("server reads after SHUT_WR", unblock: { peer.close() }) {
            try await ConnectionScriptRequest.readExactly(trailing.count, from: peer.socket)
        }
        XCTAssertEqual(readAfterEOF, trailing)
        stream.close()
        try await server.finish()
    }

    func testSocketScriptPropagatesUnexpectedScriptErrors() async throws {
        struct ScriptFailure: Error, Equatable {}

        let server = ConnectionSocketScript()
        await server.enqueue(scriptUpgrade("sftp"), .upgrade(steps: [
            .run { _, _ in throw ScriptFailure() },
        ]))
        let http = AirTTYHTTPClient(transport: server)
        let stream = try await http.open(
            method: "GET",
            path: "/v1/conn/stream/sftp?ticket=example-single-use-ticket",
            headers: ["Connection": "Upgrade", "Upgrade": "sshmon-bridge"]
        )
        defer { stream.close() }
        let peer = try await server.request(scriptUpgrade("sftp"))
        do { try await peer.waitForResponseComplete(); XCTFail("Expected script error via waitForResponseComplete") } catch is ScriptFailure {}
        do { try await server.finish(); XCTFail("Expected script error via finish()") } catch is ScriptFailure {}
    }
}

private final class SocketConnectObserver: ConnectionTransport {
    private struct State { var capture = false; var sockets: [FileDescriptorStream] = [] }
    private let base: any ConnectionTransport
    private let state = OSAllocatedUnfairLock(initialState: State())
    init(_ base: any ConnectionTransport) { self.base = base }
    func beginCapture() { state.withLock { $0.capture = true; $0.sockets.removeAll() } }
    func endCapture() -> [FileDescriptorStream] { state.withLock { $0.capture = false; return $0.sockets } }
    func connect() async throws -> FileDescriptorStream {
        let stream = try await base.connect()
        state.withLock { if $0.capture { $0.sockets.append(stream) } }
        return stream
    }
}

private struct FailingConnectionTransport: ConnectionTransport {
    let error: AirTTYSocketError
    func connect() async throws -> FileDescriptorStream { throw error }
}

private actor SocketReadProgress {
    private(set) var finished = false
    func finish() { finished = true }
}

func collectBytes(_ stream: AsyncStream<Data>) async -> Data {
    var bytes = Data(); for await part in stream { bytes.append(part) }; return bytes
}
