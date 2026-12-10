import Foundation

/// Serializes writes, multiplexes responses, and shares one bulk byte budget across the channel.
final class AirTTYSFTPRequestQueue: @unchecked Sendable {
    enum Payload: Sendable {
        case control
        case read(bytes: Int, blockSize: Int)
        case write(bytes: Int, blockSize: Int)

        var inFlightBytes: Int {
            switch self {
            case .control: 0
            case .read(let bytes, _), .write(let bytes, _): bytes
            }
        }

        func blockSize(default defaultBlock: Int) -> Int {
            switch self {
            case .control: defaultBlock
            case .read(_, let blockSize), .write(_, let blockSize): blockSize
            }
        }

        func acknowledgedBytes(type: UInt8, response: Data, packetSize: Int) -> Int {
            switch self {
            case .control:
                return packetSize
            case .read(let bytes, _):
                guard type == SFTPPacketType.data.rawValue, response.count >= 8 else { return 0 }
                let length = Int(Self.uint32(response, at: response.startIndex + 4))
                guard length <= response.count - 8 else { return 0 }
                return min(bytes, length)
            case .write(let bytes, _):
                guard type == SFTPPacketType.status.rawValue, response.count >= 8,
                      Self.uint32(response, at: response.startIndex + 4) == SFTPError.statusOK else { return 0 }
                return bytes
            }
        }

        private static func uint32(_ data: Data, at index: Data.Index) -> UInt32 {
            data[index..<(index + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
        }
    }

    typealias Response = (UInt8, Data)

    struct Request: Sendable {
        let id: UInt32
        let responses: AsyncThrowingStream<Response, any Error>
    }

    private struct QueuedRequest {
        let id: UInt32
        let packet: Data
        let payload: Payload
        let response: AsyncThrowingStream<Response, any Error>.Continuation
    }

    private struct InFlightRequest {
        let sentAt: UInt64
        let packetSize: Int
        let payload: Payload
        var response: AsyncThrowingStream<Response, any Error>.Continuation?
    }

    private enum WriterState {
        case idle, draining, interrupted
    }

    private let handle: any SFTPHandle
    private let lock = NSLock()
    private var delay: AirTTYSFTPDelayController
    private var terminal: Result<Void, any Error>?
    private var ends: [UUID: AsyncThrowingStream<Void, any Error>.Continuation] = [:]
    private var queued: [QueuedRequest] = []
    private var inFlight: [UInt32: InFlightRequest] = [:]
    private var bulkBytesInFlight = 0
    private var writer: WriterState = .idle
    private var controlBlockSize = SFTPStreamClient.fallbackReadChunkSize

    init(handle: any SFTPHandle, delay: AirTTYSFTPDelayController) {
        self.handle = handle
        self.delay = delay
    }

    var isOpen: Bool { lock.withLock { terminal == nil } }

    func useControlBlockSize(_ bytes: Int) {
        lock.withLock { controlBlockSize = bytes }
    }

    func windowBytes(blockSize: Int) -> Int {
        lock.withLock { delay.windowBytes(blockSize: blockSize) }
    }

    func enqueue(id: UInt32, packet: Data, payload: Payload) throws -> Request {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncThrowingStream<Response, any Error>.makeStream()
        try lock.withLock {
            if let terminal {
                try terminal.get()
                throw SFTPError.disconnected
            }
            queued.append(QueuedRequest(id: id, packet: packet, payload: payload, response: continuation))
            drainIfIdle()
        }
        return Request(id: id, responses: stream)
    }

    func response(to request: Request) async throws -> Response {
        try await withTaskCancellationHandler {
            var iterator = request.responses.makeAsyncIterator()
            let response = try await iterator.next()
            if Task.isCancelled { throw SFTPError.cancelled }
            guard let response else { throw SFTPError.disconnected }
            return response
        } onCancel: {
            self.cancel([request.id])
        }
    }

    func cancel(_ ids: [UInt32]) {
        let cancelled = Set(ids)
        let responses = lock.withLock {
            var continuations = queued.filter { cancelled.contains($0.id) }.map(\.response)
            queued.removeAll { cancelled.contains($0.id) }
            for id in cancelled {
                if let response = inFlight[id]?.response {
                    continuations.append(response)
                    // A sent request still uses the window until its reply arrives.
                    inFlight[id]?.response = nil
                }
            }
            drainIfIdle()
            return continuations
        }
        for response in responses { response.finish(throwing: SFTPError.cancelled) }
    }

    func receive(id: UInt32, type: UInt8, data: Data) {
        let response = lock.withLock {
            guard let request = inFlight.removeValue(forKey: id) else { return nil as InFlightRequest? }
            bulkBytesInFlight -= request.payload.inFlightBytes
            delay.recordResponse(
                sentAt: request.sentAt,
                acknowledgedBytes: request.payload.acknowledgedBytes(type: type, response: data, packetSize: request.packetSize),
                blockSize: request.payload.blockSize(default: controlBlockSize)
            )
            drainIfIdle()
            return request
        }?.response
        response?.yield((type, data))
        response?.finish()
    }

    /// Called with the lock held by a producer or by the reader after it receives a response.
    private func drainIfIdle() {
        guard terminal == nil, writer == .idle, !queued.isEmpty else { return }
        writer = .draining
        Task { [self] in await drain() }
    }

    private func drain() async {
        while let packet = lock.withLock({ nextPacket() }) {
            do {
                try await handle.write(packet)
            } catch {
                // A failed write can precede the terminal read. That read supplies the stream reason.
                lock.withLock { writer = .interrupted }
                return
            }
        }
    }

    private func nextPacket() -> Data? {
        guard terminal == nil, let first = queued.first else {
            writer = .idle
            return nil
        }

        let budget = delay.windowBytes(blockSize: first.payload.blockSize(default: controlBlockSize))
        let index: Int
        if first.payload.inFlightBytes == 0 || bulkBytesInFlight + first.payload.inFlightBytes <= budget {
            index = 0
        } else if let controlIndex = queued.firstIndex(where: { $0.payload.inFlightBytes == 0 }) {
            index = controlIndex
        } else {
            writer = .idle
            return nil
        }

        let request = queued.remove(at: index)
        bulkBytesInFlight += request.payload.inFlightBytes
        inFlight[request.id] = InFlightRequest(
            sentAt: delay.now(),
            packetSize: request.packet.count,
            payload: request.payload,
            response: request.response
        )
        return request.packet
    }

    func waitForEnd() async throws {
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<Void, any Error>.makeStream()
        let end = lock.withLock {
            if terminal == nil { ends[id] = continuation }
            return terminal
        }
        if let end { try end.get(); return }

        defer { lock.withLock { _ = ends.removeValue(forKey: id) } }
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    }

    @discardableResult
    func finish(_ result: Result<Void, any Error>) -> Bool {
        let pending = lock.withLock {
            guard terminal == nil else { return nil as (
                [AsyncThrowingStream<Response, any Error>.Continuation],
                [AsyncThrowingStream<Void, any Error>.Continuation]
            )? }
            terminal = result
            let responses = queued.map(\.response) + inFlight.values.compactMap(\.response)
            let observers = Array(ends.values)
            queued.removeAll()
            inFlight.removeAll()
            ends.removeAll()
            return (responses, observers)
        }
        guard let (requests, observers) = pending else { return false }
        let error: (any Error)?
        switch result {
        case .success: error = nil
        case .failure(let reason): error = reason
        }
        for request in requests { request.finish(throwing: error ?? SFTPError.disconnected) }
        for observer in observers { observer.finish(throwing: error) }
        return true
    }
}
