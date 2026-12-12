import Foundation

struct AirTTYStreamFrame: Sendable {
    static let maxBytes = 1024 * 1024

    let type: UInt8
    let payload: Data

    static func read(on wire: AirTTYHTTPResponse) async throws -> Self {
        let header = try await wire.readExactly(5)
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard length <= maxBytes else {
            throw AirTTYConnectionHTTP.protocolError("Stream frame exceeds 1 MiB")
        }
        return Self(type: header[header.startIndex], payload: try await wire.readExactly(length))
    }

    static func encode(_ type: UInt8, _ bytes: Data = Data()) -> Data {
        precondition(bytes.count <= maxBytes)
        var length = UInt32(bytes.count).bigEndian
        var data = Data([type])
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }

    func decode<Value: Decodable>(_ type: Value.Type) throws -> Value {
        try AirTTYConnectionJSON.makeDecoder().decode(type, from: payload)
    }
}

/// Single producer with demand-driven delivery and a fixed capacity.
actor AirTTYStreamBuffer<Element: Sendable> {
    private let capacity: Int
    private var buffered: [Element] = []
    private var consumer: CheckedContinuation<Element?, Never>?
    private var producer: CheckedContinuation<Void, Never>?
    private var finished = false
    private var producing = true

    init(capacity: Int) {
        self.capacity = capacity
    }

    nonisolated func stream() -> AsyncStream<Element> {
        stream(compactMap: { $0 })
    }

    nonisolated func stream<Output: Sendable>(
        compactMap transform: @escaping @Sendable (Element) -> Output?
    ) -> AsyncStream<Output> {
        AsyncStream(unfolding: {
            while let value = await self.next() {
                if let output = transform(value) { return output }
            }
            return nil
        }, onCancel: {
            Task { await self.finish() }
        })
    }

    func waitForCapacity() async -> Bool {
        if producing && !finished && buffered.count == capacity {
            await withCheckedContinuation { producer = $0 }
        }
        return producing && !finished
    }

    func append(_ element: Element) {
        guard !finished else { return }
        if let consumer {
            self.consumer = nil
            consumer.resume(returning: element)
        } else {
            buffered.append(element)
        }
    }

    private func next() async -> Element? {
        if !buffered.isEmpty {
            let element = buffered.removeFirst()
            let waiting = producer
            producer = nil
            waiting?.resume()
            return element
        }
        guard !finished, consumer == nil else { return nil }
        return await withCheckedContinuation { consumer = $0 }
    }

    // Reject the next read while allowing an already admitted frame to reach its consumer.
    func stopProducing() {
        producing = false
        producer?.resume()
        producer = nil
    }

    func finish() {
        finished = true
        consumer?.resume(returning: nil)
        consumer = nil
        producer?.resume()
        producer = nil
    }
}
