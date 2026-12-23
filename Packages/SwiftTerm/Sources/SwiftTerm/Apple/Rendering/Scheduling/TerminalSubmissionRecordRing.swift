/// Bounded ring store indexing `TerminalSubmissionCorrelationRecord` strictly by `submissionID` (O3 / B3).
struct TerminalSubmissionRecordRing: Sendable {
    private struct Entry: Sendable {
        let ticket: TerminalRenderAccessTicket?
        var record: TerminalSubmissionCorrelationRecord
        var pendingPresentation: SendableSignpostState?
    }

    private let capacity: Int
    private var order: [UInt64] = []
    private var byID: [UInt64: Entry] = [:]

    init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    var allRecords: [TerminalSubmissionCorrelationRecord] {
        order.compactMap { self[$0] }
    }

    /// Presentation callbacks can disappear indefinitely. Keep their metadata on the same
    /// bounded record as the snapshot, and return any evicted interval for closing outside the lock.
    mutating func insert(
        _ record: TerminalSubmissionCorrelationRecord, ticket: TerminalRenderAccessTicket?,
        presentation: SendableSignpostState
    ) -> SendableSignpostState? {
        let id = record.token.submissionID
        order.append(id)
        byID[id] = Entry(ticket: ticket, record: record, pendingPresentation: presentation)
        guard order.count > capacity else { return nil }
        return byID.removeValue(forKey: order.removeFirst())?.pendingPresentation
    }

    subscript(id: UInt64) -> TerminalSubmissionCorrelationRecord? {
        get {
            guard let entry = byID[id], entry.ticket?.isCurrent != false else { return nil }
            return entry.record
        }
        set {
            if let newValue { byID[id]?.record = newValue }
            else { byID.removeValue(forKey: id); order.removeAll { $0 == id } }
        }
    }

    /// Consume the pending presentation once. Completed or expired records remain queryable
    /// for diagnostics but cannot publish their snapshot a second time.
    mutating func takePresentation(_ id: UInt64) -> (TerminalPresentedSnapshot?, SendableSignpostState?) {
        guard let interval = finishPresentation(id) else { return (nil, nil) }
        return (self[id]?.presentedSnapshot, interval)
    }

    mutating func finishPresentation(_ id: UInt64) -> SendableSignpostState? {
        guard let interval = byID[id]?.pendingPresentation else { return nil }
        byID[id]?.pendingPresentation = nil
        return interval
    }

    mutating func drainPresentations(through last: UInt64 = .max) -> [SendableSignpostState] {
        var intervals: [SendableSignpostState] = []
        for id in order where id <= last {
            if let interval = finishPresentation(id) { intervals.append(interval) }
        }
        return intervals
    }
}
