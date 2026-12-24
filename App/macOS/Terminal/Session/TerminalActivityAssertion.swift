import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Prevents macOS App Nap from suspending SSH Mon while interactive terminal sessions are connecting or connected.
@MainActor
final class TerminalActivityAssertion {
    static let shared = TerminalActivityAssertion()

    private var activeSessionIDs: Set<TerminalPaneID> = []
    private var activityToken: NSObjectProtocol?

    private init() {}

    var isActive: Bool { activityToken != nil }

    func setActive(_ sessionID: TerminalPaneID, active: Bool) {
        if active {
            activeSessionIDs.insert(sessionID)
        } else {
            activeSessionIDs.remove(sessionID)
        }
        if !activeSessionIDs.isEmpty && activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Keep active SSH terminal sessions alive"
            )
        } else if activeSessionIDs.isEmpty, let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
}
