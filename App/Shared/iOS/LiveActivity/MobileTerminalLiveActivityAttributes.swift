#if canImport(ActivityKit)
import ActivityKit
import Foundation
import SSHMonShared

/// Shared ActivityKit Live Activity attributes for active SSH & AI CLI terminal sessions
/// displayed on iPhone Dynamic Island and Lock Screen (supports `pushType: .token` remote updates).
public struct MobileTerminalLiveActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public var activeSessionCount: Int
        public var primaryHostTitle: String
        public var linkBadge: String
        public var statusText: String
        public var isWaitingApproval: Bool
        public var sessionID: String?
        public var titleRedacted: String?
        public var agentKind: String?
        public var waitingCount: Int
        public var staleAt: Date?

        public init(
            activeSessionCount: Int,
            primaryHostTitle: String,
            linkBadge: String,
            statusText: String,
            isWaitingApproval: Bool,
            sessionID: String? = nil,
            titleRedacted: String? = nil,
            agentKind: String? = nil,
            waitingCount: Int = 0,
            staleAt: Date? = nil
        ) {
            self.activeSessionCount = activeSessionCount
            self.primaryHostTitle = primaryHostTitle
            self.linkBadge = linkBadge
            self.statusText = statusText
            self.isWaitingApproval = isWaitingApproval
            self.sessionID = sessionID
            self.titleRedacted = titleRedacted
            self.agentKind = agentKind
            self.waitingCount = waitingCount
            self.staleAt = staleAt
        }

        private enum CodingKeys: String, CodingKey {
            case activeSessionCount, primaryHostTitle, linkBadge, statusText, isWaitingApproval
            case sessionID, titleRedacted, agentKind, waitingCount, staleAt
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            activeSessionCount = try c.decodeIfPresent(Int.self, forKey: .activeSessionCount) ?? 1
            primaryHostTitle = try c.decodeIfPresent(String.self, forKey: .primaryHostTitle) ?? BrandConstants.displayName
            linkBadge = try c.decodeIfPresent(String.self, forKey: .linkBadge) ?? ""
            statusText = try c.decodeIfPresent(String.self, forKey: .statusText) ?? ""
            isWaitingApproval = try c.decodeIfPresent(Bool.self, forKey: .isWaitingApproval) ?? false
            sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID)
            titleRedacted = try c.decodeIfPresent(String.self, forKey: .titleRedacted)
            agentKind = try c.decodeIfPresent(String.self, forKey: .agentKind)
            waitingCount = try c.decodeIfPresent(Int.self, forKey: .waitingCount) ?? (isWaitingApproval ? 1 : 0)
            staleAt = try c.decodeIfPresent(Date.self, forKey: .staleAt)
        }
    }

    public var workspaceTitle: String

    public init(workspaceTitle: String = "\(BrandConstants.displayName) 终端") {
        self.workspaceTitle = workspaceTitle
    }
}
#endif
