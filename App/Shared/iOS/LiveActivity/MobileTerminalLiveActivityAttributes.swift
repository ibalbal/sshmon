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
        public var turnState: String?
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
            turnState: String? = nil,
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
            self.turnState = turnState
            self.waitingCount = waitingCount
            self.staleAt = staleAt
        }

        private enum CodingKeys: String, CodingKey {
            case activeSessionCount, activeCount
            case primaryHostTitle, linkBadge, statusText, isWaitingApproval
            case sessionID, titleRedacted, agentKind, turnState, waitingCount, staleAt
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let decodedTitleRedacted = try c.decodeIfPresent(String.self, forKey: .titleRedacted)
            let decodedTurnState = try c.decodeIfPresent(String.self, forKey: .turnState)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedTurn = (decodedTurnState?.isEmpty == false) ? decodedTurnState?.lowercased() : nil

            let decodedSessionCount = try c.decodeIfPresent(Int.self, forKey: .activeSessionCount)
                ?? c.decodeIfPresent(Int.self, forKey: .activeCount)
            activeSessionCount = max(0, decodedSessionCount ?? 1)

            let rawPrimary = try c.decodeIfPresent(String.self, forKey: .primaryHostTitle)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawPrimary, !rawPrimary.isEmpty {
                primaryHostTitle = rawPrimary
            } else if let redacted = decodedTitleRedacted?.trimmingCharacters(in: .whitespacesAndNewlines), !redacted.isEmpty {
                primaryHostTitle = redacted
            } else {
                primaryHostTitle = BrandConstants.displayName
            }

            linkBadge = try c.decodeIfPresent(String.self, forKey: .linkBadge) ?? ""
            sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID)
            titleRedacted = decodedTitleRedacted
            agentKind = try c.decodeIfPresent(String.self, forKey: .agentKind)
            turnState = normalizedTurn

            let decodedWaitingCount = try c.decodeIfPresent(Int.self, forKey: .waitingCount)
            let decodedWaitingFlag = try c.decodeIfPresent(Bool.self, forKey: .isWaitingApproval)
            let resolvedWaitingCount = max(0, decodedWaitingCount ?? (decodedWaitingFlag == true ? 1 : 0))
            waitingCount = resolvedWaitingCount
            isWaitingApproval = decodedWaitingFlag
                ?? (resolvedWaitingCount > 0 || normalizedTurn == "waiting_approval")

            let rawStatus = try c.decodeIfPresent(String.self, forKey: .statusText)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawStatus, !rawStatus.isEmpty {
                statusText = rawStatus
            } else {
                statusText = Self.fallbackStatusText(
                    turnState: normalizedTurn,
                    waitingCount: resolvedWaitingCount,
                    isWaitingApproval: isWaitingApproval
                )
            }

            staleAt = Self.decodeUnixTimestamp(from: c, forKey: .staleAt)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(activeSessionCount, forKey: .activeSessionCount)
            try c.encode(activeSessionCount, forKey: .activeCount)
            try c.encode(primaryHostTitle, forKey: .primaryHostTitle)
            try c.encode(linkBadge, forKey: .linkBadge)
            try c.encode(statusText, forKey: .statusText)
            try c.encode(isWaitingApproval, forKey: .isWaitingApproval)
            try c.encodeIfPresent(sessionID, forKey: .sessionID)
            try c.encodeIfPresent(titleRedacted, forKey: .titleRedacted)
            try c.encodeIfPresent(agentKind, forKey: .agentKind)
            try c.encodeIfPresent(turnState, forKey: .turnState)
            try c.encode(waitingCount, forKey: .waitingCount)
            if let staleAt {
                let unixSec = staleAt.timeIntervalSince1970
                if unixSec.isFinite && unixSec > 0 {
                    try c.encode(Int64(unixSec.rounded()), forKey: .staleAt)
                }
            }
        }

        private static func decodeUnixTimestamp(
            from container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) -> Date? {
            let rawValue: Double?
            if let intVal = try? container.decodeIfPresent(Int64.self, forKey: key) {
                rawValue = Double(intVal)
            } else if let dblVal = try? container.decodeIfPresent(Double.self, forKey: key) {
                rawValue = dblVal
            } else if let strVal = try? container.decodeIfPresent(String.self, forKey: key),
                      let parsed = Double(strVal.trimmingCharacters(in: .whitespacesAndNewlines)) {
                rawValue = parsed
            } else {
                rawValue = nil
            }
            guard let rawValue, rawValue.isFinite, rawValue > 0 else { return nil }
            let seconds = rawValue > 1_000_000_000_000 ? (rawValue / 1000.0) : rawValue
            return Date(timeIntervalSince1970: seconds)
        }

        private static func fallbackStatusText(
            turnState: String?,
            waitingCount: Int,
            isWaitingApproval: Bool
        ) -> String {
            if isWaitingApproval || waitingCount > 0 || turnState == "waiting_approval" {
                let count = max(1, waitingCount)
                return "待拍板审批（\(count) 项）"
            }
            switch turnState {
            case "thinking": return "Agent 思考中…"
            case "tool_running": return "正在执行工具…"
            case "waiting_input": return "等待输入…"
            case "turn_done": return "回合已完成"
            case "error": return "执行异常，请检查"
            case "idle": return "在线就绪"
            default: return ""
            }
        }
    }

    public var workspaceTitle: String

    public init(workspaceTitle: String = "\(BrandConstants.displayName) 终端") {
        self.workspaceTitle = workspaceTitle
    }
}
#endif
