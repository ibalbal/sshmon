import Foundation
import os

/// Raw user submissions, encoded writes and terminal replies all share one budget.
/// Lock order is queue → admission gate. Gate transitions release their lock before
/// calling purge. Encoding, continuations and notice callbacks always run unlocked.
final class TerminalSessionWriteQueue: Sendable {
    struct Entry: Sendable {
        let data: Data
        let replySessionID: String?
        let stamp: WriteAdmissionStamp
    }

    private struct Reservation: Sendable {
        let input: TerminalSessionPendingInput
        let cost: Int
        let stamp: WriteAdmissionStamp
    }

    private typealias Wakeup = @Sendable () -> Void

    private struct State: Sendable {
        var notices = TerminalFeedbackBatch()
        var wakeParser: Wakeup?

        // Record before unlocking. Even if the wakeup is delayed, finish() can
        // never overtake a rejection or purge and omit it from the final frame.
        mutating func record(_ notice: TerminalInputNotice?) -> Wakeup? {
            guard let notice else { return nil }
            let first = notices.events.isEmpty
            notices.append(.inputNotice(notice))
            return first ? wakeParser : nil
        }

        var nextID: UInt64 = 0
        var pending: [UInt64: Reservation] = [:]
        // A cancelled reservation frees its payload immediately. Its dispatched
        // closure still counts until the parser consumes the ID.
        var parserSlots = 0
        var ring: [Entry?] = Array(repeating: nil, count: TerminalSessionTransportWriter.maxQueuedEntries)
        var head = 0
        var count = 0
        var bytes = 0
        var inFlight = false
        var handleReady = false
        var closed = false
        var consumer: CheckedContinuation<Void, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        var idle: Bool { !inFlight && count == 0 && pending.isEmpty }

        func fits(_ cost: Int) -> Bool {
            // Preserve the single direct paste exception only on a fully idle writer.
            count + parserSlots < ring.count &&
                (idle || cost <= TerminalSessionTransportWriter.maxQueuedBytes - bytes)
        }

        mutating func push(_ entry: Entry) {
            ring[(head + count) % ring.count] = entry
            count += 1
            bytes += entry.data.count
        }

        mutating func pop() -> Entry? {
            guard let entry = ring[head] else { return nil }
            ring[head] = nil
            head = (head + 1) % ring.count
            count -= 1
            bytes -= entry.data.count
            return entry
        }

        mutating func purge(_ snapshot: WriteAdmissionSnapshot) -> Int {
            let before = bytes
            for (id, reservation) in pending where closed || !snapshot.allows(reservation.stamp) {
                pending.removeValue(forKey: id)
                bytes -= reservation.cost
            }
            for _ in 0..<count {
                if let entry = pop(), !closed, snapshot.allows(entry.stamp) { push(entry) }
            }
            return before - bytes
        }

        mutating func takeWakeups() -> [CheckedContinuation<Void, Never>] {
            var wakeups: [CheckedContinuation<Void, Never>] = []
            if idle && !drainWaiters.isEmpty {
                wakeups = drainWaiters
                drainWaiters.removeAll()
            }
            if (closed || (handleReady && count > 0)), let consumer {
                wakeups.append(consumer)
                self.consumer = nil
            }
            return wakeups
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let gate: TerminalSessionInputGate

    init(gate: TerminalSessionInputGate) { self.gate = gate }

    func onNoticesPending(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0.wakeParser = handler }
    }

    func takeNotices() -> TerminalFeedbackBatch {
        lock.withLock { state in
            defer { state.notices = TerminalFeedbackBatch() }
            return state.notices
        }
    }

    func reserve(_ input: TerminalSessionPendingInput) -> UInt64? {
        let cost = input.byteCount
        let (id, wakeParser) = lock.withLock { state -> (UInt64?, Wakeup?) in
            guard !state.closed, cost > 0 else { return (nil, nil) }
            guard let stamp = gate.captureUserSubmissionStamp() else {
                return (nil, state.record(gate.isInputClosed ? nil : .discarded(bytes: cost)))
            }
            guard state.fits(cost) else { return (nil, state.record(.queueFull(bytes: cost))) }
            state.nextID &+= 1
            state.pending[state.nextID] = Reservation(input: input, cost: cost, stamp: stamp)
            state.parserSlots += 1
            state.bytes += cost
            return (state.nextID, nil)
        }
        wakeParser?()
        return id
    }

    func commit(
        _ id: UInt64,
        encode: (TerminalSessionPendingInput) -> (data: Data, inputKind: TerminalInputKind)?
    ) -> TerminalInputKind? {
        let payload = lock.withLock { $0.pending[id]?.input }
        let encoded = payload.flatMap(encode)
        let (accepted, wakeParser, wakeups) = lock.withLock { state in
            var accepted: TerminalInputKind?
            var notice: TerminalInputNotice?
            state.parserSlots -= 1
            let snapshot = gate.currentAdmissionSnapshot()
            if let pending = state.pending[id], !snapshot.allows(pending.stamp) {
                notice = .discarded(bytes: state.purge(snapshot))
            } else if let reservation = state.pending.removeValue(forKey: id) {
                state.bytes -= reservation.cost
                if let encoded {
                    // Bracketed paste can grow during encoding. Replace the raw
                    // reservation atomically and reject the entire write if needed.
                    if state.fits(encoded.data.count) {
                        state.push(Entry(data: encoded.data, replySessionID: nil, stamp: reservation.stamp))
                        accepted = encoded.inputKind
                    } else {
                        notice = .queueFull(bytes: encoded.data.count)
                    }
                }
            }
            return (accepted, state.record(notice), state.takeWakeups())
        }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
        return accepted
    }

    @discardableResult
    func enqueueReply(_ data: Data, sessionID: String, stamp: WriteAdmissionStamp) -> Bool {
        guard !data.isEmpty else { return false }
        let (accepted, wakeParser, wakeups) = lock.withLock { state in
            var notice: TerminalInputNotice?
            if state.closed || !gate.isValid(stamp) {
                notice = .discarded(bytes: data.count)
            } else if !state.fits(data.count) {
                notice = .queueFull(bytes: data.count)
            } else {
                state.push(Entry(data: data, replySessionID: sessionID, stamp: stamp))
            }
            return (notice == nil, state.record(notice), state.takeWakeups())
        }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
        return accepted
    }

    func purge(close: Bool = false) {
        let (wakeParser, wakeups) = lock.withLock { state in
            if close { state.closed = true }
            let bytes = state.purge(gate.currentAdmissionSnapshot())
            return (state.record(bytes > 0 ? .discarded(bytes: bytes) : nil), state.takeWakeups())
        }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
    }

    /// A wakeup carries no payload. Until the consumer rechecks the gate and
    /// claims the head, even a wakeup in transit leaves the entry purgeable.
    // Pre-start input uses the normal bounded ring, but cannot leave it before the first handle is delivered.
    func handleDidAttach() {
        let wakeups = lock.withLock { state in
            state.handleReady = true
            return state.takeWakeups()
        }
        for waiter in wakeups { waiter.resume() }
    }

    func next() async -> Entry? {
        while true {
            let (closed, entry) = lock.withLock { state -> (Bool, Entry?) in
                guard state.handleReady, let first = state.ring[state.head], gate.isValid(first.stamp) else {
                    return (state.closed, nil)
                }
                state.inFlight = true
                return (false, state.pop())
            }
            if closed || entry != nil { return entry }
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { state in
                    if state.closed { return true }
                    if state.handleReady, let first = state.ring[state.head], gate.isValid(first.stamp) { return true }
                    state.consumer = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        }
    }

    func didWrite() {
        let wakeups = lock.withLock { state in
            state.inFlight = false
            return state.takeWakeups()
        }
        for waiter in wakeups { waiter.resume() }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { state in
                if state.idle { return true }
                state.drainWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    var closed: Bool { lock.withLock { $0.closed } }
}
