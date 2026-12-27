import Foundation

public enum AirTTYHTTPError: Error, Sendable {
    case invalidRequest
    case malformedResponse
    case unexpectedEOF
    case responseTooLarge
}

/// Transport disconnect before complete HTTP response headers were received.
package enum AirTTYHTTPPreHeaderFailure: Error, Sendable {
    case eof
    case connectionReset
}

/// Synchronous check run after the socket connected and immediately before the request bytes are written
/// (B.21 K9-4 window 2). Throwing closes the socket with nothing sent.
package typealias AirTTYWriteGate = @Sendable () throws -> Void

/// Synchronous check against the connected socket immediately before request bytes are written.
package typealias AirTTYSocketWriteGate = @Sendable (FileDescriptorStream) throws -> Void

/// One request per socket, including SSE subscriptions and upgraded streams.
public struct AirTTYHTTPClient: Sendable {
    private let transport: any ConnectionTransport

    public init(transport: any ConnectionTransport) {
        self.transport = transport
    }

    public func open(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        maximumWireBytes: Int? = nil
    ) async throws -> AirTTYHTTPResponse {
        try await open(
            method: method, path: path, headers: headers, body: body,
            timeout: timeout, maximumWireBytes: maximumWireBytes, cancelDrain: nil
        )
    }

    func open(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        maximumWireBytes: Int? = nil,
        cancelDrain: AirTTYCancelDrainController?,
        beforeWrite: AirTTYWriteGate? = nil,
        requestController: AirTTYRequestController? = nil,
        beforeSocketWrite: AirTTYSocketWriteGate? = nil
    ) async throws -> AirTTYHTTPResponse {
        let socket = try await connectSocket(requestController: requestController)
        do {
            if let requestController { try requestController.attach(socket) }
            if let cancelDrain { try cancelDrain.attachBeforeSend(socket) }
            if let remaining = requestController?.remainingSeconds() {
                try socket.setTimeout(remaining)
            } else if let timeout {
                try socket.setTimeout(timeout)
            }
            let request = try Self.request(method, path, headers, body, transportHeaders: socket.httpHeaders)
            try beforeWrite?()
            try beforeSocketWrite?(socket)
            if let requestController { try requestController.checkState() }
            if let cancelDrain { try cancelDrain.markRequestSending() }
            let input = AirTTYHTTPInput(socket: socket, maximumWireBytes: maximumWireBytes)
            let head: (statusCode: Int, headers: [String: String])
            do {
                try await socket.write(request)
                head = try await input.readResponseHead(method: method)
            } catch let posix as AirTTYPOSIXSocketError where posix.errno == POSIXErrorCode.ECONNRESET.rawValue {
                throw AirTTYHTTPPreHeaderFailure.connectionReset
            } catch AirTTYHTTPError.unexpectedEOF {
                throw AirTTYHTTPPreHeaderFailure.eof
            }
            if head.statusCode == 101 {
                guard let expected = headers.first(where: { $0.key.lowercased() == "upgrade" })?.value,
                      head.headers["upgrade"]?.caseInsensitiveCompare(expected) == .orderedSame,
                      head.headers["connection"]?.split(separator: ",").contains(where: {
                          $0.trimmingCharacters(in: .whitespaces).lowercased() == "upgrade"
                      }) == true else { throw AirTTYHTTPError.malformedResponse }
            }
            if let requestController { try requestController.checkState() }
            if cancelDrain == nil {
                try Task.checkCancellation()
            }
            return AirTTYHTTPResponse(statusCode: head.statusCode, headers: head.headers, socket: socket, input: input)
        } catch {
            requestController?.detach(socket)
            socket.close()
            throw requestController?.mapError(error) ?? error
        }
    }

    private func connectSocket(requestController: AirTTYRequestController?) async throws -> FileDescriptorStream {
        guard let requestController else { return try await transport.connect() }
        try requestController.checkState()
        let latch = ConnectLatch()
        let task = Task { [transport] in
            let result: Result<FileDescriptorStream, any Error>
            do { result = .success(try await transport.connect()) }
            catch { result = .failure(error) }
            latch.complete(result)
        }
        let hookID = requestController.addAbortHook {
            task.cancel()
            latch.complete(.failure(requestController.abortError ?? CancellationError()))
        }
        defer { requestController.removeAbortHook(hookID) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                latch.install(continuation)
            }
        } onCancel: {
            task.cancel()
            latch.complete(.failure(CancellationError()))
        }
    }

    private static func request(
        _ method: String,
        _ path: String,
        _ suppliedHeaders: [String: String],
        _ body: Data?,
        transportHeaders: [String: String]
    ) throws -> Data {
        guard isToken(method), path.hasPrefix("/"), path.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw AirTTYHTTPError.invalidRequest
        }
        var headers = ["host": "localhost", "accept": "application/json", "connection": "close"]
        for (name, value) in suppliedHeaders {
            let key = name.lowercased()
            guard isToken(name), isHeaderValue(value), key != "content-length", key != "transfer-encoding" else {
                throw AirTTYHTTPError.invalidRequest
            }
            headers[key] = value
        }
        for (key, value) in transportHeaders {
            headers[key.lowercased()] = value
        }
        if let body {
            headers["content-type"] = headers["content-type"] ?? "application/json"
            headers["content-length"] = String(body.count)
        }
        var lines = ["\(method) \(path) HTTP/1.1"]
        lines += headers.sorted(by: { $0.key < $1.key }).map { "\($0.key): \($0.value)" }
        var request = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body { request.append(body) }
        return request
    }

    static func isToken(_ value: String) -> Bool {
        let punctuation = "!#$%&'*+-.^`_|~"
        return !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || punctuation.utf8.contains($0)
        }
    }

    static func isHeaderValue(_ value: String) -> Bool {
        value.utf8.allSatisfy { $0 == 9 || $0 >= 32 && $0 != 127 }
    }
}

public final class AirTTYHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    private let socket: FileDescriptorStream
    private let input: AirTTYHTTPInput

    fileprivate init(statusCode: Int, headers: [String: String], socket: FileDescriptorStream, input: AirTTYHTTPInput) {
        self.statusCode = statusCode
        self.headers = headers
        self.socket = socket
        self.input = input
    }

    deinit { close() }

    public func readBody(maxBytes: Int = 4 * 1_024 * 1_024) async throws -> Data {
        try await input.readBody(maxBytes: maxBytes)
    }

    /// Reads decoded HTTP body bytes or raw bytes on an upgraded connection. Empty data signals EOF.
    public func read(maxBytes: Int) async throws -> Data {
        try await input.read(maxBytes: maxBytes)
    }

    public func readExactly(_ count: Int) async throws -> Data {
        try await input.readExactly(count)
    }

    public func readLine(maxBytes: Int) async throws -> Data? {
        try await input.readLine(maxBytes: maxBytes)
    }

    func readTerminatedLine(maxBytes: Int) async throws -> Data? {
        try await input.readLine(maxBytes: maxBytes, requireTerminator: true)
    }

    public func write(_ bytes: Data) async throws {
        try await socket.write(bytes)
    }

    public func close() {
        socket.close()
    }
}

private actor AirTTYHTTPInput {
    private enum Framing {
        case empty
        case untilEOF
        case fixed(Int)
        case chunked(Int)
    }

    private static let maxHeaderBytes = 64 * 1_024
    private static let readSize = 16 * 1_024
    private static let crlf = Data([13, 10])

    private let socket: FileDescriptorStream
    private var wire = Data()
    private var payload = Data()
    private var framing: Framing = .empty
    private var remainingWireBytes: Int?
    private var reading = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(socket: FileDescriptorStream, maximumWireBytes: Int?) {
        self.socket = socket
        self.remainingWireBytes = maximumWireBytes
    }

    func readResponseHead(method: String) async throws -> (statusCode: Int, headers: [String: String]) {
        var budget = Self.maxHeaderBytes
        while true {
            let statusLine = try await readHeaderLine(budget: &budget)
            let statusParts = statusLine.split(separator: " ", maxSplits: 2)
            guard statusParts.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(String(statusParts[0])),
                  statusParts[1].count == 3, let status = Int(statusParts[1]), (100...599).contains(status) else {
                throw AirTTYHTTPError.malformedResponse
            }
            let headers = try await readHeaders(budget: &budget)
            if status != 101, status < 200 { continue }
            framing = try Self.responseFraming(method: method, status: status, headers: headers)
            return (status, headers)
        }
    }

    private func readHeaders(budget: inout Int) async throws -> [String: String] {
        var headers: [String: String] = [:]
        while true {
            let line = try await readHeaderLine(budget: &budget)
            if line.isEmpty { return headers }
            guard let colon = line.firstIndex(of: ":") else { throw AirTTYHTTPError.malformedResponse }
            let name = line[..<colon].lowercased()
            let value = line.dropFirst(line.distance(from: line.startIndex, to: colon) + 1)
                .trimmingCharacters(in: .whitespaces)
            guard AirTTYHTTPClient.isToken(name), AirTTYHTTPClient.isHeaderValue(value) else {
                throw AirTTYHTTPError.malformedResponse
            }
            if let old = headers[name] {
                if name == "content-length" {
                    guard old == value else { throw AirTTYHTTPError.malformedResponse }
                } else {
                    headers[name] = old + "," + value
                }
            } else {
                headers[name] = value
            }
        }
    }

    private func readHeaderLine(budget: inout Int) async throws -> String {
        let line = try await readWireLine(maxBytes: budget)
        budget -= line.count + Self.crlf.count
        guard budget >= 0 else { throw AirTTYHTTPError.responseTooLarge }
        return String(decoding: line, as: UTF8.self)
    }

    private static func responseFraming(method: String, status: Int, headers: [String: String]) throws -> Framing {
        if status == 101 { return .untilEOF }
        if method == "HEAD" || status == 204 || status == 304 { return .empty }
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", headers["content-length"] == nil else {
                throw AirTTYHTTPError.malformedResponse
            }
            return .chunked(0)
        }
        if let length = headers["content-length"] {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
                  let count = Int(length) else { throw AirTTYHTTPError.malformedResponse }
            return .fixed(count)
        }
        return .untilEOF
    }

    func read(maxBytes: Int) async throws -> Data {
        await beginReading()
        defer { endReading() }
        try Task.checkCancellation()
        guard maxBytes > 0 else { return Data() }
        return try await readPayload(maxBytes: maxBytes)
    }

    func readExactly(_ count: Int) async throws -> Data {
        await beginReading()
        defer { endReading() }
        try Task.checkCancellation()
        var result = Data()
        while result.count < count {
            let part = try await readPayload(maxBytes: count - result.count)
            guard !part.isEmpty else { throw AirTTYHTTPError.unexpectedEOF }
            result.append(part)
        }
        return result
    }

    func readBody(maxBytes: Int) async throws -> Data {
        await beginReading()
        defer { endReading() }
        try Task.checkCancellation()
        guard maxBytes >= 0 else { throw AirTTYHTTPError.responseTooLarge }
        if case .fixed(let count) = framing, count > maxBytes {
            throw AirTTYHTTPError.responseTooLarge
        }
        var result = Data()
        while true {
            let requested = min(Self.readSize - 1, maxBytes - result.count) + 1
            let part = try await readPayload(maxBytes: requested)
            if part.isEmpty { return result }
            guard part.count <= maxBytes - result.count else { throw AirTTYHTTPError.responseTooLarge }
            result.append(part)
        }
    }

    func readLine(maxBytes: Int, requireTerminator: Bool = false) async throws -> Data? {
        await beginReading()
        defer { endReading() }
        try Task.checkCancellation()
        guard maxBytes >= 0 else { throw AirTTYHTTPError.responseTooLarge }
        var searchFrom = payload.startIndex
        while true {
            if let lf = payload[searchFrom...].firstIndex(of: 10) {
                let distance = payload.distance(from: payload.startIndex, to: lf)
                var line = take(&payload, count: distance + 1)
                line.removeLast()
                if line.last == 13 { line.removeLast() }
                guard line.count <= maxBytes else { throw AirTTYHTTPError.responseTooLarge }
                return line
            }
            if payload.count > maxBytes, payload.count - maxBytes > 1 || payload.last != 13 {
                throw AirTTYHTTPError.responseTooLarge
            }
            let part = try await readFramed(maxBytes: Self.readSize)
            if part.isEmpty {
                if payload.isEmpty { return nil }
                if requireTerminator { throw AirTTYHTTPError.unexpectedEOF }
                guard payload.count <= maxBytes else { throw AirTTYHTTPError.responseTooLarge }
                return take(&payload, count: payload.count)
            }
            searchFrom = payload.endIndex
            payload.append(part)
        }
    }

    private func readPayload(maxBytes: Int) async throws -> Data {
        if !payload.isEmpty { return take(&payload, count: min(payload.count, maxBytes)) }
        return try await readFramed(maxBytes: maxBytes)
    }

    private func readFramed(maxBytes: Int) async throws -> Data {
        switch framing {
        case .empty, .fixed(0):
            return Data()
        case .untilEOF:
            return try await readWire(maxBytes: maxBytes)
        case .fixed(let remaining):
            let part = try await readWire(maxBytes: min(remaining, maxBytes), requireData: true)
            framing = .fixed(remaining - part.count)
            return part
        case .chunked(let remaining):
            return try await readChunk(maxBytes: maxBytes, remaining: remaining)
        }
    }

    private func readChunk(maxBytes: Int, remaining: Int) async throws -> Data {
        var remaining = remaining
        if remaining == 0 {
            let line = try await readWireLine(maxBytes: Self.maxHeaderBytes)
            let size = line.prefix { $0 != 59 }
            guard !size.isEmpty, size.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let chunkSize = Int(String(decoding: size, as: UTF8.self), radix: 16) else {
                throw AirTTYHTTPError.malformedResponse
            }
            if chunkSize == 0 {
                var budget = Self.maxHeaderBytes
                _ = try await readHeaders(budget: &budget)
                framing = .empty
                return Data()
            }
            remaining = chunkSize
        }

        let part = try await readWire(maxBytes: min(remaining, maxBytes), requireData: true)
        remaining -= part.count
        if remaining == 0 {
            while wire.count < 2 {
                let more = try await readSocket(maxBytes: Self.readSize)
                guard !more.isEmpty else { throw AirTTYHTTPError.unexpectedEOF }
                wire.append(more)
            }
            guard take(&wire, count: 2) == Self.crlf else { throw AirTTYHTTPError.malformedResponse }
        }
        framing = .chunked(remaining)
        return part
    }

    private func readWire(maxBytes: Int, requireData: Bool = false) async throws -> Data {
        if !wire.isEmpty { return take(&wire, count: min(wire.count, maxBytes)) }
        let bytes = try await readSocket(maxBytes: maxBytes)
        if bytes.isEmpty && requireData { throw AirTTYHTTPError.unexpectedEOF }
        return bytes
    }

    private func readWireLine(maxBytes: Int) async throws -> Data {
        while true {
            if let delimiter = wire.range(of: Self.crlf) {
                let size = wire.distance(from: wire.startIndex, to: delimiter.lowerBound)
                guard size <= maxBytes else { throw AirTTYHTTPError.responseTooLarge }
                let result = take(&wire, count: size)
                wire.removeFirst(Self.crlf.count)
                return result
            }
            guard wire.count <= maxBytes || wire.count - maxBytes == 1 && wire.last == 13 else {
                throw AirTTYHTTPError.responseTooLarge
            }
            let more = try await readSocket(maxBytes: Self.readSize)
            guard !more.isEmpty else { throw AirTTYHTTPError.unexpectedEOF }
            wire.append(more)
        }
    }

    private func readSocket(maxBytes: Int) async throws -> Data {
        guard let remainingWireBytes else { return try await socket.read(maxBytes: maxBytes) }
        guard remainingWireBytes >= 0 else { throw AirTTYHTTPError.responseTooLarge }
        let bytes = try await socket.read(maxBytes: min(maxBytes - 1, remainingWireBytes) + 1)
        guard bytes.count <= remainingWireBytes else { throw AirTTYHTTPError.responseTooLarge }
        self.remainingWireBytes = remainingWireBytes - bytes.count
        return bytes
    }

    private func take(_ data: inout Data, count: Int) -> Data {
        let part = Data(data.prefix(count))
        data.removeFirst(count)
        return part
    }

    // Async socket reads yield the actor. A single reader must retain the framing state
    // until it finishes its operation, including when an HTTP chunk spans socket reads.
    private func beginReading() async {
        if reading {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: { [socket] in
                socket.close()
            }
        } else {
            reading = true
        }
    }

    private func endReading() {
        if waiting.isEmpty {
            reading = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
