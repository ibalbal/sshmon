import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

struct ConnectionScriptRequest: Sendable {
    fileprivate struct Parsed: Sendable {
        let method: String
        let target: String
        let headers: [String: String]
        let body: Data
        var key: String { "\(method) \(target)" }
    }

    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
    let socket: FileDescriptorStream
    private let responseCompleted: ConnectionScriptGate
    private let writeCloser: ScriptWriteCloser

    var key: String { "\(method) \(target)" }

    fileprivate init(
        parsed: Parsed,
        socket: FileDescriptorStream,
        responseCompleted: ConnectionScriptGate,
        writeCloser: ScriptWriteCloser
    ) {
        self.method = parsed.method
        self.target = parsed.target
        self.headers = parsed.headers
        self.body = parsed.body
        self.socket = socket
        self.responseCompleted = responseCompleted
        self.writeCloser = writeCloser
    }

    fileprivate static func readParsed(from socket: FileDescriptorStream) async throws -> Parsed {
        let separator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        while buffer.range(of: separator) == nil {
            let bytes = try await socket.read(maxBytes: 4096)
            guard !bytes.isEmpty else {
                throw buffer.isEmpty
                    ? ConnectionTestFailure.clientClosedBeforeRequest
                    : ConnectionTestFailure.unexpectedEOF
            }
            guard buffer.count + bytes.count < 65_536 else {
                throw ConnectionTestFailure.request("request headers exceed limit")
            }
            buffer.append(bytes)
        }
        let delimiter = buffer.range(of: separator)!
        let parts = String(decoding: buffer[..<delimiter.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = parts[0].split(separator: " ")
        guard start.count == 3, start[2] == "HTTP/1.1" else {
            throw ConnectionTestFailure.request("invalid request line")
        }
        var headers = [String: String]()
        for line in parts.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw ConnectionTestFailure.request("invalid header")
            }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let bodyLength = headers["content-length"].flatMap(Int.init) ?? 0
        var body = Data(buffer[delimiter.upperBound...])
        guard body.count <= bodyLength else {
            throw ConnectionTestFailure.request("unexpected bytes after request")
        }
        body.append(try await readExactly(bodyLength - body.count, from: socket))
        return Parsed(method: String(start[0]), target: String(start[1]), headers: headers, body: body)
    }

    static func readExactly(_ bytes: Int, from socket: FileDescriptorStream) async throws -> Data {
        var result = Data()
        while result.count < bytes {
            let data = try await socket.read(maxBytes: bytes - result.count)
            guard !data.isEmpty else { throw ConnectionTestFailure.unexpectedEOF }
            result.append(data)
        }
        return result
    }

    /// Waits for the scripted response (pre-response steps, initial wire bytes, and post-response `steps`) to finish.
    func waitForResponseComplete() async throws {
        try await responseCompleted.wait()
    }

    func waitForResponseComplete(timeout: Duration) async throws {
        try await responseCompleted.wait("socket script response complete \(key)", timeout: timeout)
    }

    func readFrame() async throws -> (UInt8, Data) {
        let header = try await Self.readExactly(5, from: socket)
        let size = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard size <= 1_048_576 else { throw ConnectionTestFailure.request("frame exceeds wire limit") }
        return (header[0], try await Self.readExactly(size, from: socket))
    }

    func readFrame(timeout: Duration) async throws -> (UInt8, Data) {
        struct Frame: Sendable {
            let type: UInt8
            let payload: Data
        }
        let frame = try await withAirTTYTestDeadline("socket script readFrame \(key)", timeout: timeout, unblock: {
            self.close()
        }) {
            let (type, payload) = try await self.readFrame()
            return Frame(type: type, payload: payload)
        }
        return (frame.type, frame.payload)
    }

    func write(_ data: Data) async throws {
        try await responseCompleted.wait()
        try await socket.write(data)
    }

    func writeFrame(_ type: UInt8, _ payload: Data = Data()) async throws {
        try await responseCompleted.wait()
        try await socket.write(streamFrame(type, payload))
    }

    func sendSSE(_ event: String, _ id: String, _ json: Data) async throws {
        try await responseCompleted.wait()
        try await socket.write(ConnectionScriptReply.chunk(sseBytes(event, id, json)))
    }

    /// Waits for the scripted response to finish, then shuts down the write half (`SHUT_WR`) to inject EOF.
    func sendEOF() async throws {
        try await responseCompleted.wait()
        writeCloser.shutdownWrite()
    }

    /// Immediately shuts down the write half (`SHUT_WR`) without waiting for scripted response completion.
    func shutdownWriteNow() {
        writeCloser.shutdownWrite()
    }

    /// Immediately shuts down the read half (`SHUT_RD`) while keeping the write half open.
    func shutdownReadNow() {
        writeCloser.shutdownRead()
    }

    /// Immediately closes both directions of the peer socket.
    func close() {
        socket.close()
        writeCloser.close()
    }
}

actor ConnectionSocketScript: ConnectionTransport {
    private struct RequestWaiter {
        let key: String
        let index: Int
        let continuation: AsyncThrowingStream<ConnectionScriptRequest, any Error>.Continuation
    }

    private var replies: [String: [ConnectionScriptReply]] = [:]
    private var requests: [String: [ConnectionScriptRequest]] = [:]
    private var requestWaiters: [UUID: RequestWaiter] = [:]
    private var sockets: [FileDescriptorStream] = []
    private var writeClosers: [ScriptWriteCloser] = []
    private var responseGates: [ConnectionScriptGate] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var scriptErrors: [any Error] = []
    private var stopped = false
    private var instance = "airtty-example-epoch"

    func enqueue(_ key: String, _ reply: ConnectionScriptReply) {
        if key == scriptEvents, requests.isEmpty, replies[key] == nil, let epoch = reply.instance {
            instance = epoch
        }
        replies[key, default: []].append(reply)
    }

    func connect() throws -> FileDescriptorStream {
        guard !stopped else { throw CancellationError() }
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let client: FileDescriptorStream
        do {
            client = try FileDescriptorStream(owning: descriptors[0])
        } catch {
            Darwin.close(descriptors[1])
            throw error
        }
        let writeCloser: ScriptWriteCloser
        do {
            writeCloser = try ScriptWriteCloser(duplicating: descriptors[1])
        } catch {
            client.close()
            Darwin.close(descriptors[1])
            throw error
        }
        let server: FileDescriptorStream
        do {
            server = try FileDescriptorStream(owning: descriptors[1])
        } catch {
            writeCloser.close()
            client.close()
            throw error
        }
        sockets.append(server)
        writeClosers.append(writeCloser)
        let id = UUID()
        tasks[id] = Task { await self.serve(id: id, server: server, writeCloser: writeCloser) }
        return client
    }

    private func serve(id: UUID, server: FileDescriptorStream, writeCloser: ScriptWriteCloser) async {
        defer { tasks.removeValue(forKey: id) }
        var activeReply: ConnectionScriptReply?
        var activeGate: ConnectionScriptGate?
        do {
            let parsed = try await ConnectionScriptRequest.readParsed(from: server)
            try Task.checkCancellation()
            let reply: ConnectionScriptReply
            if let scripted = replies[parsed.key]?.first {
                replies[parsed.key]?.removeFirst()
                reply = scripted
            } else if parsed.key == scriptHello {
                reply = try .hello(instance: instance)
            } else if parsed.key == scriptEvents, replies[scriptEvents] == nil {
                // A business-only script still needs a live provider for each SSH request.
                reply = .stream(epoch: instance, try AttachmentWireFixture.sseSnapshot(epoch: instance))
            } else {
                reply = .response(status: "500 Unexpected Fixture Request")
            }
            activeReply = reply
            if reply.beforeResponse.isEmpty, let next = reply.instance { instance = next }
            let gate = ConnectionScriptGate()
            activeGate = gate
            responseGates.append(gate)
            let request = ConnectionScriptRequest(
                parsed: parsed,
                socket: server,
                responseCompleted: gate,
                writeCloser: writeCloser
            )
            // Record incoming request immediately after reading, before running pre-response barriers or writing bytes.
            record(request)

            let writer = ConnectionScriptWriter(socket: server, writeCloser: writeCloser)
            for step in reply.beforeResponse {
                try Task.checkCancellation()
                try await Self.execute(step, request: request, writer: writer)
            }
            try Task.checkCancellation()
            if let next = reply.instance { instance = next }
            let headBytes = try reply.withInstance(instance)
            try await server.write(headBytes)
            for step in reply.steps {
                try Task.checkCancellation()
                try await Self.execute(step, request: request, writer: writer)
            }
            gate.release()
        } catch {
            if stopped || Task.isCancelled || error is CancellationError {
                activeGate?.fail(CancellationError())
                server.close()
                writeCloser.close()
                return
            }
            if activeGate == nil, let failure = error as? ConnectionTestFailure, failure == .clientClosedBeforeRequest {
                server.close()
                writeCloser.close()
                return
            }
            if activeReply?.allowClientDisconnect == true, Self.isClientDisconnect(error) {
                activeGate?.release()
                server.close()
                writeCloser.close()
                return
            }
            server.close()
            writeCloser.close()
            activeGate?.fail(error)
            recordScriptError(error)
        }
    }

    private nonisolated static func execute(
        _ step: ConnectionScriptStep,
        request: ConnectionScriptRequest,
        writer: ConnectionScriptWriter
    ) async throws {
        switch step {
        case .write(let data):
            try await writer.write(data)
        case .writeFrame(let type, let payload):
            try await writer.writeFrame(type, payload)
        case .writeChunked(let data, let chunkSize, let afterChunk):
            let size = max(1, chunkSize)
            var offset = data.startIndex
            var index = 0
            while offset < data.endIndex {
                try Task.checkCancellation()
                let end = min(offset + size, data.endIndex)
                try await writer.write(Data(data[offset..<end]))
                offset = end
                if let afterChunk {
                    try await afterChunk(index, offset - data.startIndex)
                }
                index += 1
            }
        case .wait(let gate):
            try await gate.wait()
        case .signal(let gate):
            gate.release()
        case .run(let action):
            try await action(request, writer)
        case .sendEOF:
            writer.sendEOF()
        case .shutdownRead:
            writer.shutdownRead()
        case .close:
            writer.close()
        }
    }

    private nonisolated static func isClientDisconnect(_ error: any Error) -> Bool {
        if case AirTTYSocketError.unavailable = error { return true }
        if let posixSocket = error as? AirTTYPOSIXSocketError, posixSocket.socketError == .unavailable { return true }
        if let posix = error as? POSIXError {
            return posix.code == .EPIPE || posix.code == .ECONNRESET
        }
        return false
    }

    private func record(_ request: ConnectionScriptRequest) {
        let index = requests[request.key]?.count ?? 0
        requests[request.key, default: []].append(request)
        for (id, waiter) in requestWaiters where waiter.key == request.key && waiter.index == index {
            requestWaiters.removeValue(forKey: id)
            waiter.continuation.yield(request)
            waiter.continuation.finish()
        }
    }

    private func recordScriptError(_ error: any Error) {
        scriptErrors.append(error)
        let pending = requestWaiters
        requestWaiters.removeAll()
        for waiter in pending.values {
            waiter.continuation.finish(throwing: error)
        }
    }

    func request(_ key: String, index: Int = 0) async throws -> ConnectionScriptRequest {
        if let recorded = requests[key], recorded.indices.contains(index) { return recorded[index] }
        if let failure = scriptErrors.first { throw failure }
        if !stopped {
            let id = UUID()
            let (stream, continuation) = AsyncThrowingStream<ConnectionScriptRequest, any Error>.makeStream()
            requestWaiters[id] = RequestWaiter(key: key, index: index, continuation: continuation)
            defer { requestWaiters.removeValue(forKey: id) }
            for try await request in stream { return request }
            try Task.checkCancellation()
            if let failure = scriptErrors.first { throw failure }
        }
        throw ConnectionTestFailure.request("missing \(key) [\(index)], received \(requests.keys.sorted())")
    }

    func request(_ key: String, index: Int = 0, timeout: Duration) async throws -> ConnectionScriptRequest {
        try await withAirTTYTestDeadline("socket script request \(key) [\(index)]", timeout: timeout) {
            try await self.request(key, index: index)
        }
    }

    func waitForResponse(_ key: String, index: Int = 0) async throws {
        let recorded = try await request(key, index: index)
        try await recorded.waitForResponseComplete()
    }

    func requestCount(_ key: String) -> Int { requests[key]?.count ?? 0 }

    func consumeScriptErrors() -> [any Error] {
        let errors = scriptErrors
        scriptErrors.removeAll()
        return errors
    }

    func finish() async throws {
        await shutdownAll()
        if let first = scriptErrors.first {
            scriptErrors.removeAll()
            throw first
        }
    }

    func stop(file: StaticString = #filePath, line: UInt = #line) async {
        await shutdownAll()
        if !scriptErrors.isEmpty {
            let errors = scriptErrors
            scriptErrors.removeAll()
            for error in errors {
                XCTFail("Unexpected ConnectionSocketScript error: \(error)", file: file, line: line)
            }
        }
    }

    private func shutdownAll() async {
        stopped = true
        let waiters = requestWaiters
        requestWaiters.removeAll()
        for waiter in waiters.values { waiter.continuation.finish() }
        let gates = responseGates
        responseGates.removeAll()
        for gate in gates { gate.fail(CancellationError()) }
        let activeSockets = sockets
        sockets.removeAll()
        for socket in activeSockets { socket.close() }
        let activeClosers = writeClosers
        writeClosers.removeAll()
        for closer in activeClosers { closer.close() }
        let running = Array(tasks.values)
        tasks.removeAll()
        for task in running { task.cancel() }
        for task in running { await task.value }
    }
}
