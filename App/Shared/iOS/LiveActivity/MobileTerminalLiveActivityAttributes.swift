#if canImport(ActivityKit)
import ActivityKit
import Foundation

/// Shared ActivityKit Live Activity attributes for active SSH & AI CLI terminal sessions
/// displayed on iPhone Dynamic Island and Lock Screen.
public struct MobileTerminalLiveActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var activeSessionCount: Int
        public var primaryHostTitle: String
        public var linkBadge: String
        public var statusText: String
        public var isWaitingApproval: Bool

        public init(
            activeSessionCount: Int,
            primaryHostTitle: String,
            linkBadge: String,
            statusText: String,
            isWaitingApproval: Bool
        ) {
            self.activeSessionCount = activeSessionCount
            self.primaryHostTitle = primaryHostTitle
            self.linkBadge = linkBadge
            self.statusText = statusText
            self.isWaitingApproval = isWaitingApproval
        }
    }

    public var workspaceTitle: String

    public init(workspaceTitle: String = "SSH Mon 终端") {
        self.workspaceTitle = workspaceTitle
    }
}
#endif
