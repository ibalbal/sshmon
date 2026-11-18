import Foundation

/// Retry only transport failures. Authentication and identity failures require
/// an explicit user action, rather than risking repeated account lockouts.
public struct ReconnectPolicy: Sendable {
    public private(set) var attempts = 0
    public private(set) var desired = false
    public private(set) var suspended = false
    public init() {}
    public mutating func startManually() { desired = true; suspended = false; attempts = 0 }
    public mutating func stopManually() { desired = false; suspended = false; attempts = 0 }
    public mutating func suspend() { suspended = true }
    public mutating func resume() { suspended = false }
    public mutating func stableConnection() { attempts = 0 }
    public mutating func nextDelay(for error: SSHError) -> TimeInterval? {
        guard desired, !suspended else { return nil }
        switch error {
        case .connectionFailed, .timedOut, .firstSampleTimedOut, .sampleStreamTimedOut: break
        default: desired = false; return nil
        }
        guard attempts < 5 else { desired = false; return nil }
        let delay = pow(2.0, Double(attempts))
        attempts += 1
        return delay
    }
}

/// One active prompt plus FIFO waiters. Cancelling one host cannot cancel a
/// different host's prompt. The UI owns continuations; this type owns ordering.
public struct AuthenticationQueuePolicy: Sendable {
    public struct Entry: Equatable, Sendable {
        public let id: UUID
        public let hostID: UUID
        public init(id: UUID, hostID: UUID) { self.id = id; self.hostID = hostID }
    }
    public private(set) var entries: [Entry] = []
    public var active: Entry? { entries.first }
    public init() {}
    @discardableResult public mutating func enqueue(id: UUID, hostID: UUID) -> Bool {
        guard !entries.contains(where: { $0.id == id }) else { return false }
        entries.append(.init(id: id, hostID: hostID)); return true
    }
    @discardableResult public mutating func remove(id: UUID) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        return entries.remove(at: index)
    }
    public mutating func cancel(hostID: UUID) -> [UUID] {
        let ids = entries.filter { $0.hostID == hostID }.map(\.id)
        entries.removeAll { $0.hostID == hostID }; return ids
    }
}
