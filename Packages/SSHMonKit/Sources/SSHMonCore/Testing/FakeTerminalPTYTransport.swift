#if DEBUG
import Foundation

/// A single consumer pulls the script one event at a time. With no demand even
/// a started transport leaves the script untouched, with no stream-side buffer.
public actor FakeTerminalPTYTransport: TerminalPTYTransport {
    public enum Call: Sendable, Equatable {
        case start(AirTTYTerminalOpenIntent)
        case write(Data)
        case writeImmediately(Data, forSessionID: String)
        case resize(TerminalSize)
        case reconnectNow
        case detach
        case close
    }

    public private(set) var calls: [Call] = []
    public var remainingEventCount: Int { script.count }
    public nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        AsyncStream(unfolding: { await self.next() }, onCancel: {
            Task { await self.finish() }
        })
    }

    private var script: ArraySlice<AirTTYTerminalEvent>
    private let onDemand: (@Sendable () -> Void)?
    private var consumer: CheckedContinuation<AirTTYTerminalEvent?, Never>?
    private var started = false
    private var finished = false
    private var sessionID: String?

    public init(script: [AirTTYTerminalEvent] = [], onDemand: (@Sendable () -> Void)? = nil) {
        self.script = script[...]
        self.onDemand = onDemand
    }

    public func start(_ intent: AirTTYTerminalOpenIntent) {
        calls.append(.start(intent))
        started = true
        deliverIfReady()
    }

    /// A script can be extended between reads. End it with an explicit .ended.
    public func inject(_ event: AirTTYTerminalEvent) {
        guard !finished else { return }
        script.append(event)
        deliverIfReady()
    }

    public func write(_ data: Data) { calls.append(.write(data)) }

    public func writeImmediately(_ data: Data, forSessionID sessionID: String) -> Bool {
        calls.append(.writeImmediately(data, forSessionID: sessionID))
        return !data.isEmpty && self.sessionID == sessionID
    }

    public func resize(_ size: TerminalSize) { calls.append(.resize(size)) }
    public func reconnectNow() { calls.append(.reconnectNow) }

    public func detach() {
        calls.append(.detach)
        finish()
    }

    public func close() {
        calls.append(.close)
        finish()
    }

    private func next() async -> AirTTYTerminalEvent? {
        guard !finished, !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            precondition(consumer == nil, "A terminal transport has one consumer")
            consumer = continuation
            onDemand?()
            deliverIfReady()
        }
    }

    private func deliverIfReady() {
        guard started, let consumer, let event = script.popFirst() else { return }
        self.consumer = nil
        switch event {
        case .attached(let info): sessionID = info.sessionID
        case .daemonRestarting: sessionID = nil
        case .ended: finish()
        // In-stream events such as shellReplaced, reconnecting, reconnected, controlChanged
        // keep the same attachment. Forward them verbatim.
        default: break
        }
        consumer.resume(returning: event)
    }

    private func finish() {
        finished = true
        sessionID = nil
        script = []
        consumer?.resume(returning: nil)
        consumer = nil
    }
}
#endif
