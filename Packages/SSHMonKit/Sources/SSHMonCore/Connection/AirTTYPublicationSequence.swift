import SSHMonShared
import Foundation

/// Reserve numbers before use. A restart skips the unused tail of a reservation.
/// One allocator orders the observations of a jump made through different servers.
final class AirTTYPublicationSequence: @unchecked Sendable {
    static let shared = AirTTYPublicationSequence(defaults: AirTTYDataRoot.process.defaults)
    private let lock = NSLock()
    private let defaults: AirTTYPreferences
    private let key = "AirTTY.ssh.publicationHighWater.v1"
    private var current: UInt64 = 0
    private var limit: UInt64 = 0

    init(defaults: AirTTYPreferences) { self.defaults = defaults }

    func next() -> UInt64 {
        lock.withLock {
            if current == limit {
                current = (defaults.object(forKey: key) as? NSNumber)?.uint64Value ?? 0
                limit = current + 4096
                defaults.set(NSNumber(value: limit), forKey: key)
                defaults.synchronize()
            }
            current += 1
            return current
        }
    }
}
