#if DEBUG
import Foundation

/// A single consumer pulls the script one event at a time. With no demand even
/// a started transport leaves the script untouched, with no stream-side buffer.
public actor FakeTerminalPTYTransport: TerminalPTYTransport {
    public enum Call: Sendable, Equatable {
        case start(AirTTYTerminalOpenIntent)
        case write(Data, expectedGeneration: UInt64?)
        case writeImmediately(Data, forSessionID: String, expectedGeneration: UInt64?)
        case claimControl(String, UInt64, TerminalSize)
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
    private let onStart: (@Sendable (AirTTYTerminalOpenIntent) async -> Void)?
    private let onDemand: (@Sendable () -> Void)?
    private let onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)?
    private let onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)?
    private var detachEvents: [AirTTYTerminalEvent]?
    private var hasConfiguredDetachEvents: Bool
    private var closeVerdicts: [[AirTTYTerminalEvent]]
    private var consumer: CheckedContinuation<AirTTYTerminalEvent?, Never>?
    private var started = false
    private var finished = false
    private var sessionID: String?
    private var handleID: String?
    private var generation: UInt64?
    private var replayLeg: UInt64 = 0
    private var arbitrationEpoch: UInt64 = 0
    private var currentRole: AirTTYPTYControlState.Role?
    public private(set) var acceptedWrites: [Data] = []
    public private(set) var discardedWrites: [Int] = []

    public init(
        script: [AirTTYTerminalEvent] = [],
        onDemand: (@Sendable () -> Void)? = nil,
        onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        detachEvents: [AirTTYTerminalEvent]? = nil,
        closeVerdicts: [[AirTTYTerminalEvent]] = [],
        onStart: (@Sendable (AirTTYTerminalOpenIntent) async -> Void)? = nil
    ) {
        self.script = script[...]
        self.onStart = onStart
        self.onDemand = onDemand
        self.onDetach = onDetach
        self.onClose = onClose
        self.detachEvents = detachEvents
        self.hasConfiguredDetachEvents = detachEvents != nil
        self.closeVerdicts = closeVerdicts
    }

    @discardableResult
    public func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        guard !started else { return .alreadyStarted }
        let result = permit.commit(intent) {
            started = true
            calls.append(.start(intent))
        }
        if result == .started {
            if let onStart { await onStart(intent) }
            if !finished { deliverIfReady() }
        }
        return result
    }

    /// A script can be extended between reads. End it with an explicit .ended.
    public func inject(_ event: AirTTYTerminalEvent) {
        guard !finished else { return }
        script.append(event)
        deliverIfReady()
    }

    public func setDetachEvents(_ events: [AirTTYTerminalEvent]) {
        detachEvents = events
        hasConfiguredDetachEvents = true
    }

    public func enqueueCloseVerdict(_ events: [AirTTYTerminalEvent]) {
        closeVerdicts.append(events)
    }

    public func write(_ data: Data, token: TerminalWriteToken) {
        calls.append(.write(data, expectedGeneration: token.generation))
        _ = accept(data, sessionID: nil, token: token)
    }

    public func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) -> Bool {
        calls.append(.writeImmediately(data, forSessionID: sessionID, expectedGeneration: token.generation))
        return accept(data, sessionID: sessionID, token: token)
    }

    private func accept(_ data: Data, sessionID: String?, token: TerminalWriteToken) -> Bool {
        guard !finished, !data.isEmpty else { return false }
        guard handleID != nil, handleID == token.handleID, generation == token.generation, sessionID == nil || self.sessionID == sessionID,
              token.isCurrent() else {
            discardedWrites.append(data.count)
            inject(.input(.discarded(bytes: data.count)))
            return false
        }
        acceptedWrites.append(data)
        return true
    }

    public func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64 = 0,
        expectedArbitrationEpoch: UInt64 = 0,
        size: TerminalSize,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) -> Bool {
        guard self.sessionID == sessionID,
              generation == expectedGeneration,
              replayLeg == expectedReplayLeg,
              arbitrationEpoch > 0,
              arbitrationEpoch == expectedArbitrationEpoch,
              isCurrent() else { return false }
        calls.append(.claimControl(sessionID, expectedGeneration, size))
        return true
    }

    @discardableResult
    public func resize(_ size: TerminalSize, token: TerminalWriteToken) -> Bool {
        guard !finished, token.isCurrent() else { return false }
        if let handleID, let tokenHandleID = token.handleID, handleID != tokenHandleID { return false }
        if replayLeg != token.replayLeg { return false }
        if let requiredEpoch = token.requiredControllerArbitrationEpoch {
            guard currentRole == .controller, arbitrationEpoch == requiredEpoch else { return false }
        }
        calls.append(.resize(size))
        return true
    }
    public func reconnectNow() { calls.append(.reconnectNow) }

    public func detach() async {
        calls.append(.detach)
        if !finished {
            if let events = detachEvents {
                detachEvents = nil
                script.append(contentsOf: events)
                deliverIfReady()
            } else if !hasConfiguredDetachEvents, onDetach == nil {
                if !scriptHasEnded {
                    script.append(.ended(exitCode: nil, error: nil))
                }
                deliverIfReady()
            }
        }
        if let onDetach {
            await onDetach(self)
        }
    }

    public func close() async {
        calls.append(.close)
        if !finished {
            if !closeVerdicts.isEmpty {
                let verdict = closeVerdicts.removeFirst()
                script.append(contentsOf: verdict)
                deliverIfReady()
            } else if onClose == nil {
                if !scriptHasEnded {
                    script.append(.ended(exitCode: 0, error: nil))
                }
                deliverIfReady()
            }
        }
        if let onClose {
            await onClose(self)
        }
    }

    public func finishStream() {
        finish()
    }

    private var scriptHasEnded: Bool {
        script.contains {
            if case .ended = $0 { return true }
            return false
        }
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
        case .attached(let info):
            handleID = info.writeHandleID; sessionID = info.sessionID; generation = info.shellGeneration
            replayLeg = 0; arbitrationEpoch = 0; currentRole = nil
        case .replayLegChanged(let leg, _):
            replayLeg = leg
        case .controlChanged(let state):
            if let epoch = state.arbitrationEpoch {
                arbitrationEpoch = epoch
            } else if currentRole != state.role {
                arbitrationEpoch &+= 1
            }
            currentRole = state.role
        case .shellReplaced(let next): generation = next
        case .daemonRestarting: sessionID = nil
        case .ended: finish()
        // In-stream events such as reconnecting, reconnected, controlChanged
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
