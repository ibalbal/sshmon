import Foundation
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
                connectionTestTarget, sessionID: nil, timeoutSeconds: nil, interactive: true,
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
        let path = "POST /v1/conn/prompts/prompt-test"
        await server.enqueue(path, .response(status: "204 No Content", body: Data()))
        let client = ConnectionClient(transport: server)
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
        let target = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYTarget.self, from: wireFixture("plan.request.json"))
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
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let banner = Data([0, 0, 0, 5, 2, 0, 0, 0, 3])
        await server.enqueue(scriptUpgrade("sftp"), .upgrade(banner))
        let client = ConnectionClient(transport: server)
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false,
            requestContext: .init(source: .background)
        )
        let peer = try await server.request(scriptUpgrade("sftp"))
        XCTAssertEqual(peer.headers["upgrade"], "sshmon-bridge")
        XCTAssertEqual(peer.headers["connection"]?.lowercased(), "upgrade")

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
        let (started, signal) = AsyncStream<Void>.makeStream()
        let suspendedRead = Task {
            signal.yield(())
            signal.finish()
            let result: Result<Data, any Error>
            do { result = .success(try await sftp.read(maxBytes: 8)) }
            catch { result = .failure(error) }
            await progress.finish()
            return result
        }
        defer { suspendedRead.cancel() }
        try await nextAirTTYTestEvent(started, "SFTP read started")
        try await Task.sleep(for: .milliseconds(25))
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
        let cases: [(UInt64, UInt64?, UInt64)] = [
            (20, 20, 4100), (8192, 8192, 8199), (20, 8192, 8199), (8192, nil, 8199)
        ]
        for (offset, replayFrom, expected) in cases {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let session: Data
            if let replayFrom {
                session = try fixtureJSON("pty-session-control.json", replacing: ["replayFrom": replayFrom])
            } else {
                session = Data(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true}"#.utf8)
            }
            let initial = streamFrame(8, session)
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
            let replay = streamFrame(1, Data("pre".utf8))
                + streamFrame(8, try wireFixture("p1-03g/pty-overflow-reset.json"))
                + streamFrame(1, Data("12".utf8))
                + streamFrame(1, Data("345real".utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(initial + replay))
            let client = ConnectionClient(transport: server)
            let pty = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: AirTTYPTYResume(ptySessionID: "pty-session-example", resumeOffset: offset),
                interactive: false,
                requestContext: .init(source: .background)
            )
            XCTAssertTrue(pty.resumed)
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
            XCTAssertEqual(cursor, expected)
            let (type, payload) = try await withAirTTYTestDeadline("PTY detach frame", unblock: { peer.socket.close() }) {
                try await peer.readFrame()
            }
            XCTAssertEqual(type, 9)
            XCTAssertTrue(payload.isEmpty)
            let completion = try await pty.waitExit()
            XCTAssertNil(completion)
            await server.stop()
        }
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
    var bytes = Data()
    for await part in stream { bytes.append(part) }
    return bytes
}
