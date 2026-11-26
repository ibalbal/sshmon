import Foundation

final class SystemSleepAssertionHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    func setActive(_ active: Bool) -> Bool {
        lock.withLock {
            if active {
                if token == nil {
                    token = ProcessInfo.processInfo.beginActivity(
                        options: [.idleSystemSleepDisabled, .userInitiated],
                        reason: "SSH Mon SFTP Active File Transfer"
                    )
                }
            } else if let existing = token {
                ProcessInfo.processInfo.endActivity(existing)
                token = nil
            }
            return token != nil
        }
    }

    deinit {
        if let existing = token {
            ProcessInfo.processInfo.endActivity(existing)
        }
    }
}
