import Darwin
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

enum ConnectionTestFailure: Error, Equatable {
    case request(String)
    case unexpectedEOF
    case clientClosedBeforeRequest
}

/// Deterministic one-shot barrier for coordinating test assertions with socket script phases.
/// `release()` and `fail(_:)` are synchronous so they can safely run in deadline `unblock` closures.
final class ConnectionScriptGate: Sendable {
    private enum State {
        case pending([UUID: CheckedContinuation<Void, any Error>])
        case opened
        case failed(any Error)
    }

    private let state = OSAllocatedUnfairLock(initialState: State.pending([:]))

    var isOpened: Bool {
        state.withLock {
            if case .opened = $0 { return true }
            return false
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case park, open, fail(any Error) }
                let action: Action = state.withLock { current in
                    switch current {
                    case .opened:
                        return .open
                    case .failed(let error):
                        return .fail(error)
                    case .pending(var waiters):
                        if Task.isCancelled { return .fail(CancellationError()) }
                        waiters[id] = continuation
                        current = .pending(waiters)
                        return .park
                    }
                }
                switch action {
                case .park: break
                case .open: continuation.resume()
                case .fail(let error): continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            let waiter: CheckedContinuation<Void, any Error>? = state.withLock { current in
                guard case .pending(var waiters) = current,
                      let removed = waiters.removeValue(forKey: id) else { return nil }
                current = .pending(waiters)
                return removed
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func wait(_ label: String, timeout: Duration = .seconds(5)) async throws {
        try await withAirTTYTestDeadline(label, timeout: timeout, unblock: {
            self.fail(CancellationError())
        }) {
            try await self.wait()
        }
    }

    func release() {
        let waiters: [CheckedContinuation<Void, any Error>] = state.withLock { current in
            guard case .pending(let pending) = current else { return [] }
            current = .opened
            return Array(pending.values)
        }
        for waiter in waiters { waiter.resume() }
    }

    func fail(_ error: any Error) {
        let waiters: [CheckedContinuation<Void, any Error>] = state.withLock { current in
            guard case .pending(let pending) = current else { return [] }
            current = .failed(error)
            return Array(pending.values)
        }
        for waiter in waiters { waiter.resume(throwing: error) }
    }
}

/// Owns a duplicated server-side descriptor so scripts can inject write-side EOF (`SHUT_WR`)
/// without closing the read direction or risking fd-reuse races with `FileDescriptorStream`.
final class ScriptWriteCloser: Sendable {
    private let fd = OSAllocatedUnfairLock(initialState: Int32(-1))

    init(duplicating descriptor: Int32) throws {
        let duplicated = Darwin.dup(descriptor)
        guard duplicated >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.fcntl(duplicated, F_SETFD, FD_CLOEXEC) == 0 else {
            let code = errno
            Darwin.close(duplicated)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd.withLock { $0 = duplicated }
    }

    deinit { close() }

    func shutdownWrite() {
        fd.withLock { descriptor in
            guard descriptor >= 0 else { return }
            _ = Darwin.shutdown(descriptor, SHUT_WR)
        }
    }

    func shutdownRead() {
        fd.withLock { descriptor in
            guard descriptor >= 0 else { return }
            _ = Darwin.shutdown(descriptor, SHUT_RD)
        }
    }

    func close() {
        fd.withLock { descriptor in
            guard descriptor >= 0 else { return }
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

struct ConnectionScriptWriter: Sendable {
    let socket: FileDescriptorStream
    private let writeCloser: ScriptWriteCloser

    init(socket: FileDescriptorStream, writeCloser: ScriptWriteCloser) {
        self.socket = socket
        self.writeCloser = writeCloser
    }

    func write(_ data: Data) async throws {
        try await socket.write(data)
    }

    func writeFrame(_ type: UInt8, _ payload: Data = Data()) async throws {
        try await socket.write(streamFrame(type, payload))
    }

    func sendSSE(_ event: String, _ id: String, _ json: Data) async throws {
        try await socket.write(ConnectionScriptReply.chunk(sseBytes(event, id, json)))
    }

    func sendEOF() {
        writeCloser.shutdownWrite()
    }

    func shutdownRead() {
        writeCloser.shutdownRead()
    }

    func close() {
        socket.close()
        writeCloser.close()
    }
}

enum ConnectionScriptStep: Sendable {
    case write(Data)
    case writeFrame(UInt8, Data = Data())
    case writeChunked(
        Data,
        chunkSize: Int,
        afterChunk: (@Sendable (_ chunkIndex: Int, _ totalWritten: Int) async throws -> Void)? = nil
    )
    case wait(ConnectionScriptGate)
    case signal(ConnectionScriptGate)
    case run(@Sendable (ConnectionScriptRequest, ConnectionScriptWriter) async throws -> Void)
    case sendEOF
    case shutdownRead
    case close
}

struct ConnectionScriptReply: Sendable {
    let wireData: Data
    var instance: String?
    var beforeResponse: [ConnectionScriptStep]
    var steps: [ConnectionScriptStep]
    var allowClientDisconnect: Bool

    init(
        wireData: Data,
        instance: String? = nil,
        beforeResponse: [ConnectionScriptStep] = [],
        steps: [ConnectionScriptStep] = [],
        allowClientDisconnect: Bool = false
    ) {
        self.wireData = wireData
        self.instance = instance
        self.beforeResponse = beforeResponse
        self.steps = steps
        self.allowClientDisconnect = allowClientDisconnect
    }

    /// Appends steps executed after reading the request and before writing HTTP status, headers, and body.
    func beforeResponse(_ steps: [ConnectionScriptStep]) -> Self {
        var copy = self
        copy.beforeResponse.append(contentsOf: steps)
        return copy
    }

    /// Blocks on `gate` before writing HTTP status, headers, or body bytes to the socket.
    func waitBeforeResponse(_ gate: ConnectionScriptGate) -> Self {
        beforeResponse([.wait(gate)])
    }

    static func hello(
        instance: String,
        handshake: AirTTYProtocolHandshake = .local,
        beforeResponse: [ConnectionScriptStep] = []
    ) throws -> Self {
        let hello = AirTTYControlHello(protocol: handshake, instanceId: instance)
        var reply = response(
            body: try AirTTYConnectionJSON.makeEncoder().encode(hello),
            beforeResponse: beforeResponse
        )
        reply.instance = instance
        return reply
    }

    static let legacyNetd = response(status: "404 Not Found")

    func withInstance(_ instance: String) throws -> Data {
        guard let first = wireData.range(of: Data("\r\n".utf8)) else {
            throw ConnectionTestFailure.request("invalid scripted response")
        }
        var data = wireData
        data.insert(contentsOf: "AirTTY-Instance: \(instance)\r\n".utf8, at: first.upperBound)
        return data
    }

    static func response(
        status: String = "200 OK",
        body: Data = Data(),
        chunked: Bool = false,
        beforeResponse: [ConnectionScriptStep] = [],
        steps: [ConnectionScriptStep] = [],
        allowClientDisconnect: Bool = false
    ) -> Self {
        let framing = chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(body.count)"
        let head = Data("HTTP/1.1 \(status)\r\n\(framing)\r\nContent-Type: application/json\r\n\r\n".utf8)
        if chunked {
            let parts = [Data(body.prefix(3)), Data(body.dropFirst(3))].filter { !$0.isEmpty }
            let chunks = parts.reduce(Data()) { $0 + chunk($1) } + Data("0\r\nX-Fixture-Trailer: yes\r\n\r\n".utf8)
            return Self(
                wireData: head + chunks,
                beforeResponse: beforeResponse,
                steps: steps,
                allowClientDisconnect: allowClientDisconnect
            )
        }
        return Self(
            wireData: head + body,
            beforeResponse: beforeResponse,
            steps: steps,
            allowClientDisconnect: allowClientDisconnect
        )
    }

    static func upgrade(
        _ bytes: Data = Data(),
        beforeResponse: [ConnectionScriptStep] = [],
        steps: [ConnectionScriptStep] = [],
        allowClientDisconnect: Bool = false
    ) -> Self {
        let head = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n\r\n".utf8)
        return Self(
            wireData: head + bytes,
            beforeResponse: beforeResponse,
            steps: steps,
            allowClientDisconnect: allowClientDisconnect
        )
    }

    static func stream(
        epoch: String?,
        _ initial: Data = Data(),
        beforeResponse: [ConnectionScriptStep] = [],
        steps: [ConnectionScriptStep] = [],
        allowClientDisconnect: Bool = false
    ) -> Self {
        let epochHeader = epoch.map { "AirTTY-Event-Epoch: \($0)\r\n" } ?? ""
        let head = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n"
            + "Transfer-Encoding: chunked\r\n" + epochHeader + "\r\n").utf8)
        return Self(
            wireData: head + (initial.isEmpty ? Data() : chunk(initial)),
            instance: epoch,
            beforeResponse: beforeResponse,
            steps: steps,
            allowClientDisconnect: allowClientDisconnect
        )
    }

    static func chunk(_ payload: Data) -> Data {
        Data("\(String(payload.count, radix: 16))\r\n".utf8) + payload + Data("\r\n".utf8)
    }
}

func wireFixture(_ name: String) throws -> Data {
    try ConnectionContractHarness.loadContractFixture(named: name)
}

func fixtureJSON(_ filename: String, replacing fields: [String: Any]) throws -> Data {
    var value = try XCTUnwrap(JSONSerialization.jsonObject(with: wireFixture(filename)) as? [String: Any])
    for (key, field) in fields { value[key] = field }
    return try JSONSerialization.data(withJSONObject: value)
}

func sseBytes(_ event: String, _ id: String, _ data: Data) -> Data {
    // The golden files are formatted for humans. Go sends JSON compactly on a single SSE data line.
    let json = String(decoding: data, as: UTF8.self)
        .split(whereSeparator: \.isNewline).joined()
    return Data("id: \(id)\nevent: \(event)\ndata: \(json)\n\n".utf8)
}

func streamFrame(_ type: UInt8, _ payload: Data = Data()) -> Data {
    let size = UInt32(payload.count).bigEndian
    return [type].withUnsafeBytes { Data($0) } + withUnsafeBytes(of: size) { Data($0) } + payload
}

let scriptHello = "GET /v1/conn/hello"
let scriptTicket = "POST /v1/conn/ticket"
let scriptEvents = "GET /v1/conn/events?provider=1"
func scriptUpgrade(_ kind: String) -> String {
    "GET /v1/conn/stream/\(kind)?ticket=example-single-use-ticket"
}

let connectionTestTarget = AirTTYConnectionTarget(serverID: "airtty-test", host: "192.0.2.10", username: "example")
let connectionTestSize = TerminalSize(cols: 80, rows: 24)

/// Runs a socket-script test body and guarantees gate failure, registered task/attachment cleanup,
/// and `server.stop()` on both success and failure paths (M8).
func withSocketScriptCleanup(
    server: ConnectionSocketScript,
    gates: [ConnectionScriptGate] = [],
    file: StaticString = #filePath,
    line: UInt = #line,
    body: (_ register: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void) async throws -> Void
) async throws {
    let actions = OSAllocatedUnfairLock<[@Sendable () async -> Void]>(initialState: [])
    var caught: (any Error)?
    do {
        try await body { action in actions.withLock { $0.append(action) } }
    } catch {
        caught = error
    }
    for gate in gates { gate.fail(CancellationError()) }
    if caught != nil { await server.stop(file: file, line: line) }
    for cleanup in actions.withLock({ defer { $0.removeAll() }; return $0 }).reversed() {
        await cleanup()
    }
    if caught == nil { await server.stop(file: file, line: line) }
    if let caught { throw caught }
}

