import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic counter + threshold barrier for backpressure and ordering tests (zero sleeps/polling).
final class AirTTYTestCounter: Sendable {
    private struct State: Sendable {
        var value = 0
        var waiters: [(id: UUID, target: Int, gate: ConnectionScriptGate)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var value: Int { state.withLock { $0.value } }

    @discardableResult
    func increment(by delta: Int = 1) -> Int {
        let (next, ready): (Int, [ConnectionScriptGate]) = state.withLock { s in
            s.value += delta
            var released: [ConnectionScriptGate] = []
            s.waiters.removeAll { waiter in
                if s.value >= waiter.target {
                    released.append(waiter.gate)
                    return true
                }
                return false
            }
            return (s.value, released)
        }
        for gate in ready { gate.release() }
        return next
    }

    func wait(forAtLeast target: Int, label: String, timeout: Duration = .seconds(5)) async throws {
        let gate: ConnectionScriptGate? = state.withLock { s in
            if s.value >= target { return nil }
            let g = ConnectionScriptGate()
            s.waiters.append((UUID(), target, g))
            return g
        }
        guard let gate else { return }
        try await withAirTTYTestDeadline(label, timeout: timeout, unblock: {
            gate.fail(CancellationError())
        }) {
            try await gate.wait()
        }
    }
}

/// Demand-driven single-iterator puller for `AirTTYTerminalEvent` streams (Swift 6 Sendable).
actor TerminalEventPuller {
    private var iterator: AsyncStream<AirTTYTerminalEvent>.Iterator?

    init(_ stream: AsyncStream<AirTTYTerminalEvent>) {
        self.iterator = stream.makeAsyncIterator()
    }

    func next(_ label: String, timeout: Duration = .seconds(5)) async throws -> AirTTYTerminalEvent? {
        try await withAirTTYTestDeadline(label, timeout: timeout) {
            await self.pullOne()
        }
    }

    func expect(
        _ expected: AirTTYTerminalEvent?,
        _ label: String,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let actual = try await next(label, timeout: timeout)
        XCTAssertEqual(actual, expected, label, file: file, line: line)
    }

    func drainAll(_ label: String, timeout: Duration = .seconds(10)) async throws -> [AirTTYTerminalEvent] {
        try await withAirTTYTestDeadline(label, timeout: timeout) {
            await self.drainLoop()
        }
    }

    private func pullOne() async -> AirTTYTerminalEvent? {
        guard var iter = iterator else { return nil }
        iterator = nil
        let event = await iter.next(isolation: self)
        iterator = iter
        return event
    }

    private func drainLoop() async -> [AirTTYTerminalEvent] {
        var collected: [AirTTYTerminalEvent] = []
        while let event = await pullOne() {
            collected.append(event)
            if Task.isCancelled { break }
        }
        return collected
    }
}

/// Wire frame and SSE helpers shared across real-socket attachment tests.
enum AttachmentWireFixture {
    static let dataFrame: UInt8 = 1
    static let exitFrame: UInt8 = 3
    static let closeFrame: UInt8 = 4
    static let controlFrame: UInt8 = 8
    static let detachFrame: UInt8 = 9

    static func encodeJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    static func decodeTicket(_ request: ConnectionScriptRequest) throws -> AirTTYTicketRequest {
        try AirTTYConnectionJSON.makeDecoder().decode(AirTTYTicketRequest.self, from: request.body)
    }

    static func sessionFrame(
        ptySessionID: String? = "pty-live-1",
        resumed: Bool = false,
        replayFrom: UInt64 = 0,
        replayUntil: UInt64 = 0,
        shellGeneration: UInt64 = 1,
        role: String = "controller",
        writeMode: String = "exclusive",
        controllerDeviceName: String? = "MacBook",
        controlLease: String? = nil,
        accessScope: String? = "owner"
    ) throws -> Data {
        var control: [String: Any] = ["role": role, "writeMode": writeMode]
        if let controllerDeviceName { control["controllerDeviceName"] = controllerDeviceName }
        if let controlLease { control["controlLease"] = controlLease }
        var obj: [String: Any] = [
            "type": "session",
            "resumed": resumed,
            "replayFrom": replayFrom,
            "replayUntil": replayUntil,
            "shellGeneration": shellGeneration,
            "control": control
        ]
        if let ptySessionID { obj["ptySessionId"] = ptySessionID }
        if let accessScope { obj["accessScope"] = accessScope }
        return streamFrame(controlFrame, try encodeJSON(obj))
    }

    static func replayBoundaryFrame(
        currentOffset: UInt64,
        shellGeneration: UInt64 = 1,
        role: String = "controller",
        writeMode: String = "exclusive",
        controllerDeviceName: String? = "MacBook",
        controlLease: String? = nil
    ) throws -> Data {
        var control: [String: Any] = ["role": role, "writeMode": writeMode]
        if let controllerDeviceName { control["controllerDeviceName"] = controllerDeviceName }
        if let controlLease { control["controlLease"] = controlLease }
        return streamFrame(controlFrame, try encodeJSON([
            "type": "replayBoundary",
            "currentOffset": currentOffset,
            "shellGeneration": shellGeneration,
            "control": control
        ]))
    }

    static func routeFrame(kind: String = "direct", engine: String = "sshcore") throws -> Data {
        let obj: [String: Any] = [
            "type": "route",
            "route": [
                "kind": kind,
                "engine": engine,
                "rttMs": 12,
                "bypassTUN": false,
                "observedAt": "2026-12-13T00:00:00Z"
            ]
        ]
        return streamFrame(controlFrame, try encodeJSON(obj))
    }

    static func outputGenerationFrame(_ generation: UInt64, atOffset: UInt64) throws -> Data {
        streamFrame(controlFrame, try encodeJSON([
            "type": "outputGeneration",
            "shellGeneration": generation,
            "atOffset": atOffset
        ]))
    }

    static func outputSizeFrame(_ cols: Int = 80, _ rows: Int = 24, atOffset: UInt64 = 0) throws -> Data {
        streamFrame(controlFrame, try encodeJSON([
            "type": "outputSize",
            "cols": cols,
            "rows": rows,
            "atOffset": atOffset
        ]))
    }

    static func shellReplacedFrame(_ generation: UInt64) throws -> Data {
        streamFrame(controlFrame, try encodeJSON([
            "type": "shellReplaced",
            "shellGeneration": generation
        ]))
    }

    static func overflowResetFrame(baseOffset: UInt64, recoveryBytes: Int = 0) throws -> Data {
        streamFrame(controlFrame, try encodeJSON([
            "type": "overflow_reset",
            "baseOffset": baseOffset,
            "recoveryBytes": recoveryBytes
        ]))
    }

    static func presenceFrame(
        yourRole: String,
        writeMode: String,
        controllerDeviceName: String? = "MacBook",
        controlLease: String? = nil
    ) throws -> Data {
        var obj: [String: Any] = [
            "type": "presence_update",
            "yourRole": yourRole,
            "writeMode": writeMode
        ]
        if let controllerDeviceName { obj["controllerDeviceName"] = controllerDeviceName }
        if let controlLease { obj["controlLease"] = controlLease }
        return streamFrame(controlFrame, try encodeJSON(obj))
    }

    static func closeDeniedFrame(requestID: String, reason: String) throws -> Data {
        streamFrame(controlFrame, try encodeJSON([
            "type": "closeDenied",
            "requestID": requestID,
            "reason": reason
        ]))
    }

    static func decodeCloseRequest(_ payload: Data) throws -> AirTTYPTYCloseRequestPayload {
        try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYCloseRequestPayload.self, from: payload)
    }

    static func controlDeniedFrame(
        reason: String,
        yourRole: String? = nil,
        writeMode: String? = nil,
        controllerDeviceName: String? = nil
    ) throws -> Data {
        var obj: [String: Any] = ["type": "control_denied", "reason": reason]
        if let yourRole { obj["yourRole"] = yourRole }
        if let writeMode { obj["writeMode"] = writeMode }
        if let controllerDeviceName { obj["controllerDeviceName"] = controllerDeviceName }
        return streamFrame(controlFrame, try encodeJSON(obj))
    }

    static func errorControlFrame(_ error: AirTTYConnError) throws -> Data {
        let payload = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYErrorControlMessage(error: error))
        return streamFrame(controlFrame, payload)
    }

    static func exitControlFrame(_ code: Int32) throws -> Data {
        streamFrame(exitFrame, try encodeJSON(["exitCode": code]))
    }

    static func ticketReply(sessionID: String, ticket: String = "example-single-use-ticket") throws -> ConnectionScriptReply {
        let body = try fixtureJSON("ticket.response.json", replacing: ["sessionId": sessionID, "ticket": ticket])
        return .response(body: body)
    }

    static func errorReply(status: String, error: AirTTYConnError) throws -> ConnectionScriptReply {
        .response(status: status, body: try AirTTYConnectionJSON.makeEncoder().encode(error))
    }

    static func sseSnapshot(epoch: String, seq: Int = 0, extra: Data = Data()) throws -> Data {
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": epoch])
        return sseBytes("snapshot", "\(epoch):0", boundary)
            + extra
            + sseBytes("snapshotEnd", "\(epoch):\(seq)", boundary)
    }

    static func sseState(
        sessionID: String, phase: String, attempt: Int? = nil, retryInSeconds: Int? = nil
    ) throws -> Data {
        var obj: [String: Any] = ["sessionId": sessionID, "state": phase]
        if let attempt { obj["attempt"] = attempt }
        if let retryInSeconds { obj["retryInSeconds"] = retryInSeconds }
        return try encodeJSON(obj)
    }

    static func sseRoute(sessionID: String, kind: String = "lan", engine: String = "sshcore") throws -> Data {
        try encodeJSON([
            "sessionId": sessionID,
            "route": [
                "kind": kind,
                "engine": engine,
                "rttMs": 5,
                "bypassTUN": false,
                "observedAt": "2026-12-13T00:00:00Z"
            ]
        ])
    }

    static func ssePrompt(promptID: String, sessionID: String, kind: String = "password") throws -> Data {
        var value = try XCTUnwrap(
            JSONSerialization.jsonObject(with: wireFixture("events.prompt.json")) as? [String: Any]
        )
        value["promptId"] = promptID
        value["sessionId"] = sessionID
        value["kind"] = kind
        if kind == "externalSign" {
            value.removeValue(forKey: "promptText")
        } else {
            value.removeValue(forKey: "signRequest")
            value["promptText"] = ""
        }
        return try JSONSerialization.data(withJSONObject: value)
    }

    static func ssePromptClosed(promptID: String, sessionID: String, reason: String = "answered") throws -> Data {
        try encodeJSON(["promptId": promptID, "sessionId": sessionID, "reason": reason])
    }

    static func waitForLinkUp(
        _ client: ConnectionClient,
        epoch: String,
        label: String = "SSE link up"
    ) async throws {
        let updates = await client.events.updates()
        _ = try await nextAirTTYTestEvent(updates, label) { $0.link == .up(epoch: epoch) }
    }

    static func incompatibleHelloReply(instance: String = "incompatible-daemon") throws -> ConnectionScriptReply {
        let future = AirTTYProtocolHandshake(
            protocolVersion: "3.0", minProtocolVersion: "3.0", capabilities: AirTTYProtocolHandshake.baseline
        )
        return try .hello(instance: instance, handshake: future)
    }
}

/// Captures connected `FileDescriptorStream` instances so real-socket tests can half-close outbound writes (`SHUT_WR`).
final class AirTTYStreamCaptureTransport: ConnectionTransport, @unchecked Sendable {
    let base: any ConnectionTransport
    private let lock = NSLock()
    private var streams: [FileDescriptorStream] = []

    init(_ base: any ConnectionTransport) { self.base = base }
    var lastStream: FileDescriptorStream? { lock.withLock { streams.last } }

    func connect() async throws -> FileDescriptorStream {
        let stream = try await base.connect()
        lock.withLock { streams.append(stream) }
        return stream
    }
}

/// Runs a real-socket test body and guarantees `server.stop()` (releasing gates, closing sockets,
/// and awaiting all server tasks) even when an assertion or operation throws mid-test (M8).
func withAttachmentServer(
    isolation: isolated (any Actor)? = #isolation,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: (ConnectionSocketScript) async throws -> Void
) async throws {
    let server = ConnectionSocketScript()
    do {
        try await body(server)
    } catch {
        await server.stop(file: file, line: line)
        throw error
    }
    await server.stop(file: file, line: line)
}
