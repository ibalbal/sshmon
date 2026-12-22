import Foundation
import os

/// Raw user submissions, encoded writes and terminal replies all share one budget.
/// Lock order is queue → admission gate. Gate transitions release their lock before
/// calling purge. Encoding, continuations and notice callbacks always run unlocked.
final class TerminalSessionWriteQueue: Sendable {
    struct Entry: Sendable {
        let data: Data
        let delivery: TerminalDelivery?
        let admission: WriteAdmission
    }

    enum CommitResult: Sendable {
        case notAccepted
        case accepted(userInput: TerminalInputKind?)
    }

    private struct Reservation: Sendable {
        let input: TerminalSessionPendingInput
        let cost: Int
        let delivery: TerminalDelivery?
        // Feedback-only work cannot become a write, even if control returns.
        enum Purpose {
            case write(WriteAdmission)
            case unbound, denied, discarded
        }
        var purpose: Purpose
    }

    private typealias Settlement = (TerminalDelivery, TerminalDeliveryResult)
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
        // Pre-start input owns budget and discard feedback only. It never enters the FIFO.
        var unboundBytes = 0
        var unboundCount = 0
        var inFlight = false
        var activeDelivery: TerminalDelivery?
        var closed = false
        var consumer: CheckedContinuation<Void, Never>?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []

        var idle: Bool { !inFlight && count == 0 && unboundCount == 0 && pending.isEmpty }

        func fits(_ cost: Int) -> Bool {
            // Preserve the single direct paste exception only on a fully idle writer.
            count + unboundCount + parserSlots < ring.count &&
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

        mutating func purge(_ snapshot: WriteAdmissionSnapshot, cancelling id: UUID?) -> ([Settlement], Wakeup?) {
            var settlements: [Settlement] = []
            func rejection(_ admission: WriteAdmission, _ delivery: TerminalDelivery?) -> TerminalDeliveryRejection? {
                if let id, id == delivery?.id { return .notSent }
                return snapshot.validate(admission)
            }
            var discarded = 0
            if !snapshot.permitsUnboundReservation {
                discarded = unboundBytes
                bytes -= unboundBytes
                unboundBytes = 0
                unboundCount = 0
            }
            for (key, reservation) in pending {
                let reason: TerminalDeliveryRejection
                switch reservation.purpose {
                case .denied, .discarded: continue
                case .unbound:
                    guard !snapshot.permitsUnboundReservation else { continue }
                    reason = .notAttached
                case .write(let admission):
                    guard let failure = rejection(admission, reservation.delivery) else { continue }
                    reason = failure
                }
                if reservation.input.encodesOnParserQueue {
                    // Retain only bounded parser work to measure the discarded wire bytes.
                    pending[key]?.purpose = .discarded
                } else {
                    if let delivery = reservation.delivery {
                        settlements.append((delivery, .rejected(reason)))
                    } else {
                        discarded += reservation.cost
                    }
                    pending.removeValue(forKey: key)
                    bytes -= reservation.cost
                }
            }
            for _ in 0..<count {
                guard let entry = pop() else { break }
                if let reason = rejection(entry.admission, entry.delivery) {
                    if let delivery = entry.delivery {
                        settlements.append((delivery, .rejected(reason)))
                    } else {
                        discarded += entry.data.count
                    }
                } else {
                    push(entry)
                }
            }
            if let activeDelivery, rejection(activeDelivery.admission, activeDelivery) != nil {
                // The channel may already have written a prefix. Never imply safe retry.
                self.activeDelivery = nil
                settlements.append((activeDelivery, .indeterminate(.init(
                    code: .cancelled, message: "Delivery interrupted during write"
                ))))
            }
            return (settlements, discarded > 0 ? record(.discarded(bytes: discarded)) : nil)
        }

        mutating func takeWakeups() -> [CheckedContinuation<Void, Never>] {
            var wakeups: [CheckedContinuation<Void, Never>] = []
            if idle && !drainWaiters.isEmpty {
                wakeups = drainWaiters
                drainWaiters.removeAll()
            }
            if (closed || count > 0), let consumer {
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

    // The final parser barrier may overtake a dispatched key. Settle it
    // before publishing the final frame, using the same encoder as normal.
    var finalKeyIDs: [UInt64] {
        lock.withLock { $0.closed ? $0.pending.keys.sorted() : [] }
    }

    private static let denied = TerminalInputNotice.denied(reason: "Session write control unavailable")

    func reserve(_ input: TerminalSessionPendingInput, source: TerminalInputSource) -> UInt64? {
        let cost = input.byteCount
        let delivery: TerminalDelivery?
        if case .delivery(let target) = source { delivery = target } else { delivery = nil }
        let (id, wakeParser, failure) = lock.withLock { state -> (UInt64?, Wakeup?, TerminalDeliveryRejection?) in
            guard !state.closed else { return (nil, nil, .closed) }
            guard cost > 0 else { return (nil, nil, .empty) }
            let snapshot = gate.currentAdmissionSnapshot()
            let purpose: Reservation.Purpose
            switch source {
            case .delivery(let target):
                guard !Task.isCancelled else { return (nil, nil, .notSent) }
                if let reason = snapshot.validate(target.admission) { return (nil, nil, reason) }
                purpose = .write(target.admission)
            case .unbound:
                guard snapshot.permitsUnboundReservation else { return (nil, nil, nil) }
                purpose = .unbound
            case .user(let stamp):
                if let admission = snapshot.capture(.user, from: stamp) {
                    purpose = .write(admission)
                } else {
                    guard snapshot.isOpen else { return (nil, nil, nil) }
                    guard input.encodesOnParserQueue, state.fits(cost) else {
                        return (nil, state.record(Self.denied), nil)
                    }
                    purpose = .denied
                }
            }
            guard state.fits(cost) else {
                if delivery != nil { return (nil, nil, .queueFull) }
                return (nil, state.record(.queueFull(bytes: cost)), nil)
            }
            state.nextID &+= 1
            state.pending[state.nextID] = Reservation(input: input, cost: cost, delivery: delivery, purpose: purpose)
            state.parserSlots += 1
            state.bytes += cost
            return (state.nextID, nil, nil)
        }
        if let failure { delivery?.completion.resume(returning: .rejected(failure)) }
        wakeParser?()
        return id
    }

    func commit(
        _ id: UInt64,
        encode: (TerminalSessionPendingInput) -> (data: Data, inputKind: TerminalInputKind)?
    ) -> CommitResult {
        let payload = lock.withLock { $0.pending[id]?.input }
        let encoded = payload.flatMap(encode)
        let (result, wakeParser, wakeups, failure) = lock.withLock { state in
            var failure: Settlement?
            if !state.closed { state.parserSlots -= 1 }
            guard let reservation = state.pending.removeValue(forKey: id) else {
                return (CommitResult.notAccepted, nil as Wakeup?, state.takeWakeups(), failure)
            }
            state.bytes -= reservation.cost
            var result: CommitResult = .notAccepted
            var notice: TerminalInputNotice?
            switch reservation.purpose {
            case .denied:
                if encoded != nil { notice = Self.denied }
            case .discarded:
                if let encoded { notice = .discarded(bytes: encoded.data.count) }
            case .unbound:
                if let encoded {
                    let size = encoded.data.count
                    if !gate.currentAdmissionSnapshot().permitsUnboundReservation {
                        notice = .discarded(bytes: size)
                    } else if !state.fits(size) {
                        notice = .queueFull(bytes: size)
                    } else {
                        state.unboundCount += 1
                        state.unboundBytes += size
                        state.bytes += size
                    }
                }
            case .write(let admission):
                let delivery = reservation.delivery
                if let reason = gate.currentAdmissionSnapshot().validate(admission) {
                    if let delivery { failure = (delivery, .rejected(reason)) }
                    else if let encoded { notice = .discarded(bytes: encoded.data.count) }
                } else if let encoded {
                    if let delivery, delivery.requireBracketed && encoded.inputKind == .enter {
                        failure = (delivery, .rejected(.bracketedPasteRequired))
                    } else if !state.fits(encoded.data.count) {
                        if let delivery { failure = (delivery, .rejected(.queueFull)) }
                        else { notice = .queueFull(bytes: encoded.data.count) }
                    } else {
                        state.push(Entry(data: encoded.data, delivery: delivery, admission: admission))
                        result = .accepted(userInput: delivery == nil ? encoded.inputKind : nil)
                    }
                } else if let delivery {
                    failure = (delivery, .rejected(.empty))
                }
            }
            return (result, state.record(notice), state.takeWakeups(), failure)
        }
        if let (delivery, result) = failure { delivery.completion.resume(returning: result) }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
        return result
    }

    @discardableResult
    func enqueueReply(_ data: Data, admission: WriteAdmission) -> Bool {
        guard !data.isEmpty else { return false }
        let (accepted, wakeParser, wakeups) = lock.withLock { state in
            var notice: TerminalInputNotice?
            if state.closed || gate.currentAdmissionSnapshot().validate(admission) != nil {
                notice = .discarded(bytes: data.count)
            } else if !state.fits(data.count) {
                notice = .queueFull(bytes: data.count)
            } else {
                state.push(Entry(data: data, delivery: nil, admission: admission))
            }
            return (notice == nil, state.record(notice), state.takeWakeups())
        }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
        return accepted
    }

    func cancel(_ id: UUID) { purge(cancelling: id) }

    func purge(close: Bool = false, cancelling id: UUID? = nil) {
        let (settlements, wakeParser, wakeups) = lock.withLock { state in
            if close { state.closed = true; state.parserSlots = 0 }
            let (settlements, wake) = state.purge(gate.currentAdmissionSnapshot(queueClosed: state.closed), cancelling: id)
            return (settlements, wake, state.takeWakeups())
        }
        for (delivery, result) in settlements { delivery.completion.resume(returning: result) }
        wakeParser?()
        for waiter in wakeups { waiter.resume() }
    }

    /// A wakeup carries no payload. Until the consumer rechecks the gate and
    /// claims the head, even a wakeup in transit leaves the entry purgeable.
    private func readyHead(_ state: State) -> Entry? {
        guard let first = state.ring[state.head],
              gate.currentAdmissionSnapshot().validate(first.admission) == nil else { return nil }
        return first
    }

    func next() async -> Entry? {
        while true {
            let (closed, entry) = lock.withLock { state -> (Bool, Entry?) in
                guard let first = readyHead(state) else {
                    return (state.closed, nil)
                }
                state.inFlight = true
                state.activeDelivery = first.delivery
                return (false, state.pop())
            }
            if closed || entry != nil { return entry }
            await withCheckedContinuation { continuation in
                let ready = lock.withLock { state in
                    if state.closed { return true }
                    if readyHead(state) != nil { return true }
                    state.consumer = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        }
    }

    func isActive(_ id: UUID) -> Bool {
        lock.withLock { $0.activeDelivery?.id == id }
    }

    func didWrite(_ result: TerminalDeliveryResult?) {
        let (delivery, wakeups) = lock.withLock { state in
            state.inFlight = false
            defer { state.activeDelivery = nil }
            return (state.activeDelivery, state.takeWakeups())
        }
        if let delivery, let result { delivery.completion.resume(returning: result) }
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
