import Foundation
import os

/// The same bounded representation is used before parsing, in transit and after delivery.
/// Moving a merged item to the end preserves the order of last occurrences.
struct TerminalFeedbackBatch: Sendable {
    typealias Event = TerminalSessionFeedbackEvent
    private(set) var sequence: UInt64 = 0
    private(set) var events: [Event] = []

    mutating func append(_ kind: Event.Kind, count: UInt64 = 1) {
        sequence &+= count
        merge(Event(sequence: sequence, kind: kind, count: count))
    }

    mutating func append(contentsOf batch: Self) {
        for entry in batch.events {
            merge(Event(sequence: sequence &+ entry.sequence, kind: entry.kind, count: entry.count))
        }
        sequence &+= batch.sequence
    }

    mutating func consume(through sequence: UInt64) {
        events.removeAll { $0.sequence <= sequence }
    }

    private mutating func merge(_ event: Event) {
        guard let index = events.firstIndex(where: { $0.kind.category == event.kind.category }) else {
            events.append(event)
            return
        }
        let previous = events.remove(at: index)
        let kind: Event.Kind
        switch (previous.kind, event.kind) {
        case let (.inputNotice(.discarded(a)), .inputNotice(.discarded(b))):
            kind = .inputNotice(.discarded(bytes: Self.total(a, b)))
        case let (.inputNotice(.queueFull(a)), .inputNotice(.queueFull(b))):
            kind = .inputNotice(.queueFull(bytes: Self.total(a, b)))
        default:
            kind = event.kind
        }
        events.append(Event(sequence: event.sequence, kind: kind, count: previous.count &+ event.count))
    }

    private static func total(_ a: Int, _ b: Int) -> Int {
        let sum = max(0, a).addingReportingOverflow(max(0, b))
        return sum.overflow ? .max : sum.partialValue
    }
}

private extension TerminalSessionFeedbackEvent.Kind {
    enum Category { case discarded, full, denied, gap, replaced, reconnect, close }
    var category: Category {
        switch self {
        case .inputNotice(.discarded): .discarded
        case .inputNotice(.queueFull): .full
        case .inputNotice(.denied): .denied
        case .restoreGap: .gap
        case .shellReplaced: .replaced
        case .reconnectFailed: .reconnect
        case .closeOutcome: .close
        }
    }
}

extension TerminalSessionParserDriver {
    func drainInputNotices() {
        for id in writer.writes.finalKeyIDs {
            _ = writer.writes.commit(id, encode: encodeInput)
        }
        let pending = writer.writes.takeNotices()
        guard !pending.events.isEmpty else { return }
        feedback.append(contentsOf: pending)
        updateInputNotice(count: pending.sequence)
        if !isEnded { scheduleCoalescedPublish() }
    }

    func recordInputNotice(_ notice: TerminalInputNotice) {
        feedback.append(.inputNotice(notice))
        updateInputNotice(count: 1)
    }

    private func updateInputNotice(count: UInt64) {
        inputNoticeGen &+= count
        if case .inputNotice(let notice) = feedback.events.last?.kind { state.inputNotice = notice }
    }
}

/// Keep one main-queue delivery outstanding even when a stalled UI misses multiple frames.
/// Preserves every completion callback (restore publication, explicit save flush, terminal end)
/// in submission order so coalesced snapshots never drop an awaiting barrier.
final class TerminalFrameDelivery: Sendable {
    typealias Completion = @MainActor @Sendable (Bool) -> Void
    private struct Frame: Sendable {
        var snapshot: TerminalSessionSnapshot
        var feedback: TerminalFeedbackBatch
        var completions: [Completion]
    }

    private let pending = OSAllocatedUnfairLock<Frame?>(initialState: nil)

    func submit(
        _ snapshot: TerminalSessionSnapshot, feedback: TerminalFeedbackBatch, completion: Completion?,
        apply: @escaping @MainActor @Sendable (TerminalSessionSnapshot, TerminalFeedbackBatch) -> Bool
    ) {
        let schedule = pending.withLock { frame in
            if frame == nil {
                frame = Frame(
                    snapshot: snapshot,
                    feedback: feedback,
                    completions: completion.map { [$0] } ?? []
                )
                return true
            }
            frame?.snapshot = snapshot
            frame?.feedback.append(contentsOf: feedback)
            if let completion { frame?.completions.append(completion) }
            return false
        }
        guard schedule else { return }
        DispatchQueue.main.async { [pending] in
            let frame = pending.withLock { value in
                defer { value = nil }
                return value
            }
            guard let frame else { return }
            let applied = apply(frame.snapshot, frame.feedback)
            for completion in frame.completions {
                completion(applied)
            }
        }
    }
}
