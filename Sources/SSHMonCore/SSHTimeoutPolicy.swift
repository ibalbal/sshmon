import Foundation

/// Per-host timeouts. The SSH handshake and first valid sample use the user's
/// value; a running stream retains at least a 20 s grace for transient load.
struct SSHTimeoutPolicy: Sendable {
    let seconds: Int
    init(seconds: Int) { self.seconds = min(300, max(5, seconds)) }
    var authenticationDeadline: TimeInterval { max(120, Double(seconds) * 2) }
    func streamFailure(hasSample: Bool, idleFor: TimeInterval) -> SSHError? {
        let limit = hasSample ? max(20, seconds) : seconds
        guard idleFor > Double(limit) else { return nil }
        return hasSample ? .sampleStreamTimedOut(limit) : .firstSampleTimedOut(limit)
    }
}
