import Foundation

/// Retry only transport and transient collection failures. Authentication, host
/// identity, and configuration failures require an explicit user action rather
/// than risking repeated account lockouts.
public struct ReconnectPolicy: Sendable {
    public static let v2DefaultsKey = "debug.reconnect.v2"

    public private(set) var attempts = 0
    public private(set) var desired = false
    public private(set) var suspended = false
    public let v2Enabled: Bool
    private let jitterProvider: @Sendable (ClosedRange<Double>) -> Double

    public init(
        v2Enabled: Bool = (UserDefaults.standard.object(forKey: ReconnectPolicy.v2DefaultsKey) as? Bool ?? true),
        jitterProvider: @escaping @Sendable (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
    ) {
        self.v2Enabled = v2Enabled
        self.jitterProvider = jitterProvider
    }

    public mutating func startManually() { desired = true; suspended = false; attempts = 0 }
    public mutating func stopManually() { desired = false; suspended = false; attempts = 0 }
    public mutating func suspend() { suspended = true }
    public mutating func resume() { suspended = false }

    /// Resumes after system wake or network path recovery: resets exponential backoff
    /// and returns a 1–2s settle delay so interfaces/routes finish coming up before SSH dials.
    public mutating func resumeAfterNetworkOrWake() -> TimeInterval? {
        suspended = false
        guard desired else { return nil }
        attempts = 0
        guard v2Enabled else { return 0 }
        let factor = min(1.2, max(0.8, jitterProvider(0.8...1.2)))
        return min(2.0, max(1.0, 1.5 * factor))
    }

    public mutating func resetBackoff() { attempts = 0 }
    public mutating func stableConnection() { attempts = 0 }

    public static func isRetryable(_ error: SSHError, v2Enabled: Bool = true) -> Bool {
        switch error {
        case .connectionFailed, .timedOut, .firstSampleTimedOut, .sampleStreamTimedOut:
            return true
        case .outputLimitExceeded, .ipcFailure, .alreadyRunning:
            return v2Enabled
        case .authenticationFailed, .authenticationRequired, .hostKeyChanged, .hostTrustFailed,
             .invalidConfiguration, .cancelled, .invalidMetrics, .helperUnavailable,
             .ipcPermissionDenied, .localStorageFull, .localPreparationFailed:
            return false
        }
    }

    public mutating func nextDelay(for error: SSHError) -> TimeInterval? {
        guard desired, !suspended else { return nil }
        guard Self.isRetryable(error, v2Enabled: v2Enabled) else {
            desired = false
            return nil
        }
        if !v2Enabled {
            guard attempts < 5 else { desired = false; return nil }
            let delay = pow(2.0, Double(attempts))
            attempts += 1
            return delay
        }
        let exponent = min(attempts, 6)
        let base = min(60.0, pow(2.0, Double(exponent)))
        let factor = min(1.2, max(0.8, jitterProvider(0.8...1.2)))
        attempts += 1
        return base * factor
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
