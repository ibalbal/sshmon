import Darwin
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

enum ConnectionTestFailure: Error, Equatable {
    case request(String)
    case unexpectedEOF
}

func connectionTestEventually(
    _ label: String,
    _ condition: @escaping @Sendable () async throws -> Bool
) async throws {
    try await withAirTTYTestDeadline(label) {
        while try await !condition() {
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

struct ConnectionScriptRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
    let socket: FileDescriptorStream

    var key: String { "\(method) \(target)" }

    static func read(from socket: FileDescriptorStream) async throws -> Self {
        let separator = Data("\r\n\r\n".utf8)
        var buffer = Data()
        while buffer.range(of: separator) == nil {
            let bytes = try await socket.read(maxBytes: 4096)
            guard !bytes.isEmpty, buffer.count < 65_536 else { throw ConnectionTestFailure.unexpectedEOF }
            buffer.append(bytes)
        }
        let delimiter = buffer.range(of: separator)!
        let parts = String(decoding: buffer[..<delimiter.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = parts[0].split(separator: " ")
        guard start.count == 3, start[2] == "HTTP/1.1" else { throw ConnectionTestFailure.request("invalid request line") }
        var headers = [String: String]()
        for line in parts.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw ConnectionTestFailure.request("invalid header") }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let bodyLength = headers["content-length"].flatMap(Int.init) ?? 0
        var body = Data(buffer[delimiter.upperBound...])
        guard body.count <= bodyLength else { throw ConnectionTestFailure.request("unexpected bytes after request") }
        body.append(try await readExactly(bodyLength - body.count, from: socket))
        return Self(method: String(start[0]), target: String(start[1]), headers: headers, body: body, socket: socket)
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

    func readFrame() async throws -> (UInt8, Data) {
        let header = try await Self.readExactly(5, from: socket)
        let size = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard size <= 1_048_576 else { throw ConnectionTestFailure.request("frame exceeds wire limit") }
        return (header[0], try await Self.readExactly(size, from: socket))
    }

    func sendSSE(_ event: String, _ id: String, _ json: Data) async throws {
        try await socket.write(ConnectionScriptReply.chunk(sseBytes(event, id, json)))
    }
}

struct ConnectionScriptReply: Sendable {
    let wireData: Data
    var instance: String?

    static func hello(
        instance: String, handshake: AirTTYProtocolHandshake = .local
    ) throws -> Self {
        let hello = AirTTYControlHello(protocol: handshake, instanceId: instance)
        var reply = response(body: try AirTTYConnectionJSON.makeEncoder().encode(hello))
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

    static func response(status: String = "200 OK", body: Data = Data(), chunked: Bool = false) -> Self {
        let framing = chunked ? "Transfer-Encoding: chunked" : "Content-Length: \(body.count)"
        let head = Data("HTTP/1.1 \(status)\r\n\(framing)\r\nContent-Type: application/json\r\n\r\n".utf8)
        if chunked {
            let parts = [Data(body.prefix(3)), Data(body.dropFirst(3))].filter { !$0.isEmpty }
            let chunks = parts.reduce(Data()) { $0 + chunk($1) } + Data("0\r\nX-Fixture-Trailer: yes\r\n\r\n".utf8)
            return Self(wireData: head + chunks)
        }
        return Self(wireData: head + body)
    }

    static func upgrade(_ bytes: Data = Data()) -> Self {
        let head = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n\r\n".utf8)
        return Self(wireData: head + bytes)
    }

    static func stream(epoch: String?, _ initial: Data = Data()) -> Self {
        let epochHeader = epoch.map { "AirTTY-Event-Epoch: \($0)\r\n" } ?? ""
        let head = Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n"
            + "Transfer-Encoding: chunked\r\n" + epochHeader + "\r\n").utf8)
        return Self(wireData: head + (initial.isEmpty ? Data() : chunk(initial)), instance: epoch)
    }

    static func chunk(_ payload: Data) -> Data {
        Data("\(String(payload.count, radix: 16))\r\n".utf8) + payload + Data("\r\n".utf8)
    }
}

actor ConnectionSocketScript: ConnectionTransport {
    private struct RequestWaiter {
        let key: String
        let index: Int
        let continuation: AsyncStream<ConnectionScriptRequest>.Continuation
    }

    private var replies: [String: [ConnectionScriptReply]] = [:]
    private var requests: [String: [ConnectionScriptRequest]] = [:]
    private var requestWaiters: [UUID: RequestWaiter] = [:]
    private var sockets: [FileDescriptorStream] = []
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
        let server = try FileDescriptorStream(owning: descriptors[1])
        sockets.append(server)
        Task {
            do {
                let request = try await ConnectionScriptRequest.read(from: server)
                let reply: ConnectionScriptReply
                if let scripted = replies[request.key]?.first {
                    replies[request.key]?.removeFirst()
                    reply = scripted
                } else if request.key == scriptHello {
                    reply = try .hello(instance: instance)
                } else {
                    reply = .response(status: "500 Unexpected Fixture Request")
                }
                if let next = reply.instance { instance = next }
                try await server.write(reply.withInstance(instance))
                record(request)
            } catch {
                server.close()
            }
        }
        return client
    }

    private func record(_ request: ConnectionScriptRequest) {
        let index = requests[request.key]?.count ?? 0
        requests[request.key, default: []].append(request)
        for (key, waiter) in requestWaiters where waiter.key == request.key && waiter.index == index {
            requestWaiters.removeValue(forKey: key)
            waiter.continuation.yield(request)
            waiter.continuation.finish()
        }
    }

    func request(_ key: String, index: Int = 0) async throws -> ConnectionScriptRequest {
        if let recorded = requests[key], recorded.indices.contains(index) { return recorded[index] }
        if !stopped {
            let id = UUID()
            let (stream, continuation) = AsyncStream<ConnectionScriptRequest>.makeStream()
            requestWaiters[id] = RequestWaiter(key: key, index: index, continuation: continuation)
            defer { requestWaiters.removeValue(forKey: id) }
            for await request in stream { return request }
            try Task.checkCancellation()
        }
        throw ConnectionTestFailure.request("missing \(key) [\(index)], received \(requests.keys.sorted())")
    }

    func requestCount(_ key: String) -> Int { requests[key]?.count ?? 0 }

    func stop() {
        stopped = true
        for waiter in requestWaiters.values { waiter.continuation.finish() }
        requestWaiters.removeAll()
        for socket in sockets { socket.close() }
        sockets.removeAll()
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
let scriptEvents = "GET /v1/conn/events"
func scriptUpgrade(_ kind: String) -> String {
    "GET /v1/conn/stream/\(kind)?ticket=example-single-use-ticket"
}

let connectionTestTarget = AirTTYTarget(serverID: "airtty-test", host: "192.0.2.10", username: "example")
let connectionTestSize = TerminalSize(cols: 80, rows: 24)
