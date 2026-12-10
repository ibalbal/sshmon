import Foundation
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
                    connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false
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
        for sendsExit in [true, false] {
            let exit = sendsExit ? streamFrame(3, Data(#"{"exitCode":7}"#.utf8)) : Data()
            let output = Data("PTY output before exit".utf8)
            let (client, server) = try await stream("pty", ready + streamFrame(1, output) + exit)
            let pty = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false
            )
            let peer = try await server.request(scriptUpgrade("pty"))
            peer.socket.close()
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
                let exec = try await client.openExec(connectionTestTarget, command: "echo x", interactive: false)
                do {
                    _ = try await exec.waitExit()
                    XCTFail("Expected a structured exec failure")
                } catch let error as AirTTYConnError {
                    XCTAssertEqual(error, failure)
                }
            } else {
                do {
                    _ = try await client.openExec(connectionTestTarget, command: "echo x", interactive: false)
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
        let exec = try await client.openExec(connectionTestTarget, command: "echo x", interactive: false)
        let peer = try await server.request(scriptUpgrade("exec"))
        peer.socket.close()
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
        let failure = try monitorFailure(String(decoding: terminal.dropLast(), as: UTF8.self))
        let (client, server) = try await stream("monitor", terminal)
        do {
            _ = try await client.openMonitor(connectionTestTarget, options: .init(), interactive: false)
            XCTFail("Expected a structured monitor startup failure")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }
        await server.stop()
    }

    func testMonitorDeliversOneTerminalLineForWireErrorOrUnterminatedEOF() async throws {
        let route = try monitorLine("stream.monitor.route.json")
        let terminal = try monitorLine("q41/monitor.error.json")
        let failure = try monitorFailure(String(decoding: terminal.dropLast(), as: UTF8.self))
        let metricLine = "SM2\t" + #"{"sequence":1,"uptime":23,"bootID":"test"}"#
        let ready = route + Data((metricLine + "\n").utf8)
        for terminated in [true, false] {
            let payload = terminated ? terminal : Data(terminal.dropLast())
            let (client, server) = try await stream("monitor", ready + payload)
            let monitor = try await client.openMonitor(connectionTestTarget, options: .init(), interactive: false)
            let peer = try await server.request(scriptUpgrade("monitor"))
            peer.socket.close()
            let lines = try await connectionTestDeadline(unblock: { peer.socket.close() }) {
                var lines = [String]()
                for await line in monitor.lines { lines.append(line) }
                return lines
            }
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(lines.first, metricLine)
            let error = try monitorFailure(XCTUnwrap(lines.last))
            if terminated {
                XCTAssertEqual(error, failure)
            } else {
                XCTAssertEqual(error.code, .daemonUnavailable)
                XCTAssertEqual(error.stage, .channel)
                XCTAssertTrue(error.retryable)
            }
            await server.stop()
        }
    }

    func testMonitorClientCloseDoesNotEmitError() async throws {
        let (client, server) = try await stream("monitor", monitorLine("stream.monitor.route.json"))
        let monitor = try await client.openMonitor(connectionTestTarget, options: .init(), interactive: false)
        await monitor.close()
        var iterator = monitor.lines.makeAsyncIterator()
        let line = await iterator.next()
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

    private func monitorFailure(_ line: String) throws -> AirTTYConnError {
        XCTAssertTrue(line.hasPrefix("SM2\t"))
        let message = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYMonitorErrorMessage.self, from: Data(line.dropFirst(4).utf8)
        )
        XCTAssertEqual(message.kind, "error")
        return message.error
    }
}
