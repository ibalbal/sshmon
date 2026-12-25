import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionStreamTerminationTests: XCTestCase {
    func testPTYStartupReportsStructuredFailureBeforeSessionOrRoute() async throws {
        let failure = try ptyFailure()
        let terminal = streamFrame(8, try wireFixture("q41/pty.error.json"))
        let session = streamFrame(8, try wireFixture("pty-session-control.json"))
        for initial in [terminal, session + terminal] {
            let (client, server) = try await stream("pty", initial)
            do {
                _ = try await client.openPTY(
                    connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                    requestContext: .init(source: .background)
                )
                XCTFail("Expected a structured PTY startup failure")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error, failure)
            }
            await server.stop()
        }
    }

    func testPTYExitAndBareEOFAreDistinguishedWithoutSSE() async throws {
        let ready = streamFrame(8, try wireFixture("pty-session-control.json"))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        let generation = streamFrame(
            8,
            try fixtureJSON("p2/pty.control.outputGeneration.json", replacing: ["shellGeneration": 1, "atOffset": 4096])
        ) + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 4096))
        for sendsExit in [true, false] {
            let exit = sendsExit ? streamFrame(3, Data(#"{"exitCode":7}"#.utf8)) : Data()
            let output = Data("PTY output before exit".utf8)
            let (client, server) = try await stream("pty", ready + generation + streamFrame(1, output) + exit)
            let pty = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                requestContext: .init(source: .background)
            )
            let peer = try await server.request(scriptUpgrade("pty"))
            try await peer.sendEOF()
            let received = await collectBytes(pty.output)
            XCTAssertEqual(received, output)
            do {
                let code = try await pty.waitExit()
                XCTAssertTrue(sendsExit, "Bare PTY EOF must fail")
                XCTAssertEqual(code, 7)
            } catch let error as AirTTYConnError {
                XCTAssertFalse(sendsExit, "PTY exit should return the process exit code")
                XCTAssertEqual(error.code, .daemonUnavailable)
                XCTAssertEqual(error.stage, .channel)
                XCTAssertTrue(error.retryable)
            }
            await server.stop()
        }
    }

    func testExecStructuredFailuresBeforeAndAfterRoute() async throws {
        let cases: [(String, AirTTYConnectionErrorCode, Bool)] = [
            ("q41/exec.error.json", .authFailed, false),
            ("q41/exec.timeout.json", .timedOut, true),
            ("q41/exec.output-limit.json", .outputLimitExceeded, true)
        ]
        let route = streamFrame(4, try wireFixture("stream.exec.route.json"))
        for (filename, code, sendRoute) in cases {
            let payload = try wireFixture(filename)
            let failure = try XCTUnwrap(AirTTYConnectionJSON.makeDecoder().decode(AirTTYExecExitPayload.self, from: payload).error)
            XCTAssertEqual(failure.code, code)
            let (client, server) = try await stream("exec", (sendRoute ? route : Data()) + streamFrame(3, payload))
            if sendRoute {
                let exec = try await client.openExec(
                    connectionTestTarget, command: "echo x", interactive: false,
                    requestContext: .init(source: .background)
                )
                do {
                    _ = try await exec.waitExit()
                    XCTFail("Expected a structured exec failure")
                } catch let error as AirTTYConnError {
                    XCTAssertEqual(error, failure)
                }
            } else {
                do {
                    _ = try await client.openExec(
                        connectionTestTarget, command: "echo x", interactive: false,
                        requestContext: .init(source: .background)
                    )
                    XCTFail("Expected a structured exec startup failure")
                } catch let error as AirTTYConnError {
                    XCTAssertEqual(error, failure)
                }
            }
            await server.stop()
        }
    }

    func testExecBareEOFFailsWithoutSSE() async throws {
        let (client, server) = try await stream("exec", streamFrame(4, wireFixture("stream.exec.route.json")))
        let exec = try await client.openExec(
            connectionTestTarget, command: "echo x", interactive: false,
            requestContext: .init(source: .background)
        )
        let peer = try await server.request(scriptUpgrade("exec"))
        try await peer.sendEOF()
        do {
            _ = try await exec.waitExit()
            XCTFail("Bare exec EOF must fail")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
            XCTAssertEqual(error.stage, .channel)
            XCTAssertTrue(error.retryable)
        }
        await server.stop()
    }

    func testMonitorStartupReportsStructuredFailureWithoutRoute() async throws {
        let terminal = try monitorLine("q41/monitor.error.json")
        let failure = try monitorFailure()
        let (client, server) = try await stream("monitor", terminal)
        do {
            _ = try await client.openMonitor(
                connectionTestTarget, options: .init(), interactive: false,
                requestContext: .init(source: .background)
            )
            XCTFail("Expected a structured monitor startup failure")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }
        await server.stop()
    }

    func testMonitorThrowsAfterDeliveringMetricsOnWireErrorOrEOF() async throws {
        let route = try monitorLine("stream.monitor.route.json")
        let terminal = try monitorLine("q41/monitor.error.json")
        let failure = try monitorFailure()
        let metricLine = "SM2\t" + #"{"sequence":1,"uptime":23,"bootID":"test"}"#
        let ready = route + Data((metricLine + "\n").utf8)
        for payload in [terminal, Data(terminal.dropLast()), Data()] {
            let (client, server) = try await stream("monitor", ready + payload)
            let monitor = try await client.openMonitor(
                connectionTestTarget, options: .init(), interactive: false,
                requestContext: .init(source: .background)
            )
            let peer = try await server.request(scriptUpgrade("monitor"))
            try await peer.sendEOF()
            let (lines, error) = try await withAirTTYTestDeadline(
                "Monitor termination after metrics", unblock: { peer.socket.close() }
            ) {
                var lines = [String]()
                do {
                    for try await line in monitor.lines { lines.append(line) }
                    XCTFail("Expected monitor stream to throw after its last metric")
                    return (lines, nil as AirTTYConnError?)
                } catch let error as AirTTYConnError {
                    return (lines, error)
                }
            }
            XCTAssertEqual(lines, [metricLine])
            if payload == terminal {
                XCTAssertEqual(error, failure)
            } else {
                XCTAssertEqual(error?.code, .daemonUnavailable)
                XCTAssertEqual(error?.stage, .channel)
                XCTAssertEqual(error?.retryable, true)
            }
            await server.stop()
        }
    }

    func testMonitorClientCloseDoesNotEmitError() async throws {
        let (client, server) = try await stream("monitor", monitorLine("stream.monitor.route.json"))
        let monitor = try await client.openMonitor(
            connectionTestTarget, options: .init(), interactive: false,
            requestContext: .init(source: .background)
        )
        await monitor.close()
        var iterator = monitor.lines.makeAsyncIterator()
        let line = try await iterator.next()
        XCTAssertNil(line)
        await server.stop()
    }

    private func stream(_ kind: String, _ initial: Data) async throws -> (ConnectionClient, ConnectionSocketScript) {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(scriptUpgrade(kind), .upgrade(initial))
        await server.enqueue(scriptEvents, .stream(epoch: "termination"))
        return (ConnectionClient(transport: server), server)
    }

    private func ptyFailure() throws -> AirTTYConnError {
        try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYErrorControlMessage.self, from: wireFixture("q41/pty.error.json")
        ).error
    }

    private func monitorLine(_ fixture: String) throws -> Data {
        let json = String(decoding: try wireFixture(fixture), as: UTF8.self)
            .split(whereSeparator: \.isNewline).joined()
        return Data(("SM2\t" + json + "\n").utf8)
    }

    private func monitorFailure() throws -> AirTTYConnError {
        let message = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYMonitorFailure.self, from: wireFixture("q41/monitor.error.json")
        )
        XCTAssertEqual(message.kind, "error")
        return message.error
    }
}
