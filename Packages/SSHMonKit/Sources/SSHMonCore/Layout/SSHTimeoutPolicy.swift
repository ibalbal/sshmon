import Foundation

/// Per-host timeouts. The SSH handshake and first valid sample use the user's
/// value; a running stream retains at least a 20 s grace for transient load.
package struct SSHTimeoutPolicy: Sendable {
    package let seconds: Int
    package init(seconds: Int) { self.seconds = min(300, max(5, seconds)) }
    package var authenticationDeadline: TimeInterval { max(120, Double(seconds) * 2) }
    package func streamFailure(hasSample: Bool, idleFor: TimeInterval) -> SSHError? {
        let limit = hasSample ? max(20, seconds) : seconds
        guard idleFor > Double(limit) else { return nil }
        return hasSample ? .sampleStreamTimedOut(limit) : .firstSampleTimedOut(limit)
    }
}
