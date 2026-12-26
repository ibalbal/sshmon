import AppKit
@testable import SSHMonApp

@MainActor
final class ControlledMonitorDockEnvironment: MonitorDockEnvironment {
    private static let nanosecondsPerSecond: Double = 1_000_000_000.0

    private struct Entry {
        let id: UInt64
        let originNanoseconds: Int64
        let intervalNanoseconds: Int64?
        let fireCount: Int64
        let fireAtNanoseconds: Int64
        let action: @MainActor () -> Void
    }

    private var currentNanoseconds: Int64
    var pointer: CGPoint
    var reduceMotion: Bool

    private var nextID: UInt64 = 1
    private var activeEntryIDs: Set<UInt64> = []
    private var entries: [Entry] = []
    private var eventHandlers: [UInt64: @MainActor (MonitorDockSystemEvent) -> Void] = [:]

    init(
        currentTime: TimeInterval = 1_000,
        pointer: CGPoint = CGPoint(x: -9_000, y: -9_000),
        reduceMotion: Bool = false
    ) {
        self.currentNanoseconds = Int64((currentTime * Self.nanosecondsPerSecond).rounded())
        self.pointer = pointer
        self.reduceMotion = reduceMotion
    }

    var currentTime: TimeInterval {
        Double(currentNanoseconds) / Self.nanosecondsPerSecond
    }

    func pointerLocation() -> CGPoint { pointer }
    func reduceMotionEnabled() -> Bool { reduceMotion }

    var pendingScheduledCount: Int { entries.count }
    var activeEventObserverCount: Int { eventHandlers.count }

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle {
        let clampedDelay = max(0, delay)
        var fireAt = currentNanoseconds + Self.nanoseconds(from: clampedDelay)
        // Ensure IEEE-754 double comparisons (`now >= start + delay`) hold at the scheduled tick.
        let deadlineSeconds = currentTime + clampedDelay
        while Double(fireAt) / Self.nanosecondsPerSecond < deadlineSeconds {
            fireAt += 1
        }
        return insertEntry(
            originNanoseconds: currentNanoseconds,
            fireAtNanoseconds: fireAt,
            intervalNanoseconds: nil,
            action: action
        )
    }

    func scheduleRepeating(
        interval: TimeInterval,
        tolerance: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle {
        let step = max(1_000_000, Self.nanoseconds(from: max(0.001, interval)))
        return insertEntry(
            originNanoseconds: currentNanoseconds,
            fireAtNanoseconds: currentNanoseconds + step,
            intervalNanoseconds: step,
            action: action
        )
    }

    func observeSystemEvents(
        _ handler: @escaping @MainActor (MonitorDockSystemEvent) -> Void
    ) -> MonitorDockCancellationHandle {
        let id = nextID
        nextID &+= 1
        eventHandlers[id] = handler
        return MonitorDockCancellationHandle { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { _ = self?.eventHandlers.removeValue(forKey: id) }
            } else {
                Task { @MainActor [weak self] in _ = self?.eventHandlers.removeValue(forKey: id) }
            }
        }
    }

    func emit(_ event: MonitorDockSystemEvent) {
        let snapshot = Array(eventHandlers.values)
        for handler in snapshot {
            handler(event)
        }
    }

    func advance(by delta: TimeInterval, maxSteps: Int = 2_000) {
        precondition(delta >= 0, "ControlledMonitorDockEnvironment cannot move backwards")
        let target = currentNanoseconds + Self.nanoseconds(from: delta)
        var steps = 0
        while let nextIndex = earliestEntryIndex(atOrBefore: target) {
            steps += 1
            precondition(steps <= maxSteps, "ControlledMonitorDockEnvironment exceeded \(maxSteps) scheduled steps")
            let entry = entries.remove(at: nextIndex)
            guard activeEntryIDs.contains(entry.id) else { continue }
            if entry.intervalNanoseconds == nil {
                activeEntryIDs.remove(entry.id)
            }
            currentNanoseconds = max(currentNanoseconds, entry.fireAtNanoseconds)
            entry.action()
            if let interval = entry.intervalNanoseconds, activeEntryIDs.contains(entry.id) {
                let nextFireCount = entry.fireCount + 1
                entries.append(
                    Entry(
                        id: entry.id,
                        originNanoseconds: entry.originNanoseconds,
                        intervalNanoseconds: interval,
                        fireCount: nextFireCount,
                        fireAtNanoseconds: entry.originNanoseconds + interval * nextFireCount,
                        action: entry.action
                    )
                )
            }
        }
        currentNanoseconds = target
    }

    private static func nanoseconds(from seconds: TimeInterval) -> Int64 {
        Int64((seconds * nanosecondsPerSecond).rounded())
    }

    private func insertEntry(
        originNanoseconds: Int64,
        fireAtNanoseconds: Int64,
        intervalNanoseconds: Int64?,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle {
        let id = nextID
        nextID &+= 1
        activeEntryIDs.insert(id)
        entries.append(
            Entry(
                id: id,
                originNanoseconds: originNanoseconds,
                intervalNanoseconds: intervalNanoseconds,
                fireCount: 1,
                fireAtNanoseconds: fireAtNanoseconds,
                action: action
            )
        )
        return MonitorDockCancellationHandle { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.cancelEntry(id) }
            } else {
                Task { @MainActor [weak self] in self?.cancelEntry(id) }
            }
        }
    }

    private func cancelEntry(_ id: UInt64) {
        activeEntryIDs.remove(id)
        entries.removeAll { $0.id == id }
    }

    private func earliestEntryIndex(atOrBefore target: Int64) -> Int? {
        var bestIndex: Int?
        var bestFireAt = Int64.max
        var bestID = UInt64.max
        for index in entries.indices {
            let candidate = entries[index]
            guard candidate.fireAtNanoseconds <= target else { continue }
            if candidate.fireAtNanoseconds < bestFireAt
                || (candidate.fireAtNanoseconds == bestFireAt && candidate.id < bestID) {
                bestIndex = index
                bestFireAt = candidate.fireAtNanoseconds
                bestID = candidate.id
            }
        }
        return bestIndex
    }
}
