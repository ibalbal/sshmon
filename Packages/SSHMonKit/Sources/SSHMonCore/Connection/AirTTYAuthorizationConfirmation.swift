import Foundation

/// A single submitted password candidate, including late subscribers.
public final class AirTTYAuthorizationConfirmation: @unchecked Sendable, Equatable {
    public static func == (lhs: AirTTYAuthorizationConfirmation, rhs: AirTTYAuthorizationConfirmation) -> Bool { lhs === rhs }

    private let lock = NSLock()
    private var finished = false
    private var outcome: AirTTYAuthResult.Endpoint?
    private var subscribers: [UUID: AsyncStream<AirTTYAuthResult.Endpoint>.Continuation] = [:]

    public init() {}

    public func finish(_ value: AirTTYAuthResult.Endpoint?) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            outcome = value
            for continuation in subscribers.values {
                if let value { continuation.yield(value) }
                continuation.finish()
            }
            subscribers.removeAll()
        }
    }

    public func result() async -> AirTTYAuthResult.Endpoint? {
        let id = UUID()
        let (stream, writer) = AsyncStream<AirTTYAuthResult.Endpoint>.makeStream()
        lock.withLock {
            if finished {
                if let outcome { writer.yield(outcome) }
                writer.finish()
            } else {
                subscribers[id] = writer
            }
        }
        defer { _ = lock.withLock { subscribers.removeValue(forKey: id) } }
        for await value in stream { return value }
        return nil
    }
}
