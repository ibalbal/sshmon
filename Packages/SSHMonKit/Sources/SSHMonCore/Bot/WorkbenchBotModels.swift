import Foundation

/// Lifecycle status of a first-class `WorkbenchBot`.
public enum WorkbenchBotStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case idle
    case working
    case pausedQuota = "paused_quota"
    case waitingApproval = "waiting_approval"
    case completed
    case failed
    case archived

    public var isArchived: Bool { self == .archived }

    public var isActive: Bool {
        switch self {
        case .working, .pausedQuota, .waitingApproval:
            return true
        case .idle, .completed, .failed, .archived:
            return false
        }
    }

    /// Sort priority inside the sidebar `Bots` section (lower appears higher).
    public func sortRank(hasUnreadCompletion: Bool) -> Int {
        switch self {
        case .waitingApproval: return 0
        case .pausedQuota: return 1
        case .working: return 2
        case .completed: return hasUnreadCompletion ? 3 : 6
        case .failed: return 4
        case .idle: return 5
        case .archived: return 7
        }
    }

    public func localizedLabel(languageCode: String = "zh-Hans") -> String {
        let isChinese = languageCode.lowercased().hasPrefix("zh")
        switch self {
        case .idle: return isChinese ? "待命" : "Idle"
        case .working: return isChinese ? "执行中" : "Working"
        case .pausedQuota: return isChinese ? "等待额度重置" : "Waiting for quota"
        case .waitingApproval: return isChinese ? "等待审批" : "Needs approval"
        case .completed: return isChinese ? "已完成" : "Completed"
        case .failed: return isChinese ? "执行异常" : "Failed"
        case .archived: return isChinese ? "已归档" : "Archived"
        }
    }
}

/// Execution state for one concise human-readable step inside a `WorkbenchBot`.
public enum WorkbenchBotStepStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending
    case running
    case completed
    case paused
    case failed
}

/// Concise human-readable progress step executed by a `WorkbenchBot` across one or more machines.
public struct WorkbenchBotStep: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var nodeID: UUID?
    public var status: WorkbenchBotStepStatus
    public var detail: String?
    public var updatedAtUnixMs: Int64

    public init(
        id: UUID = UUID(),
        title: String,
        nodeID: UUID? = nil,
        status: WorkbenchBotStepStatus = .pending,
        detail: String? = nil,
        updatedAtUnixMs: Int64 = WorkbenchBot.nowUnixMs()
    ) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nodeID = nodeID
        self.status = status
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = (trimmedDetail?.isEmpty == false) ? trimmedDetail : nil
        self.updatedAtUnixMs = updatedAtUnixMs
    }
}

/// First-class unified intelligent worker (`Bot`) absorbing Autopilot, DAG Orchestration runs,
/// and AIOps triage into a single entity.
///
/// Ownership invariants:
/// - Chunky colorful `12×12` `PixelSpriteID` sprites belong **exclusively** to `WorkbenchBot`s.
/// - A Bot can target **1 or N** execution nodes (`targetNodeIDs`) and own **1 or N** underlying
///   real Metal PTY terminal sessions (`sessionIDs`), scoped inside the Bot by default.
/// - Per-Bot policy (`SessionAutonomyPolicy`) leaves fields `nil` by default so each Bot inherits
///   `GlobalAutonomyDefaults` (`balanced` ask + `same_engine_resume`), while allowing instant overrides.
/// - Supports both one-shot archivable tasks and persistent reusable Bots via follow-up instructions.
public struct WorkbenchBot: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Shared `UserDefaults` key aligned with the `AI 与续跑` Global Settings page.
    public static let sharedAutonomyDefaultsKey = "airtty.autonomy.defaults.v1"
    public static let supportedEngines: [String] = ["auto", "claude", "codex", "gemini"]

    public var id: UUID
    public var name: String
    public var goal: String
    public var currentStep: String
    public var spriteID: PixelSpriteID
    public var status: WorkbenchBotStatus
    public var targetNodeIDs: [UUID]
    public var sessionIDs: [UUID]
    public var activeSessionID: UUID?
    public var activeEngine: String
    public var policy: SessionAutonomyPolicy
    public var resumeTask: ScheduledResumeTask?
    public var lastCompletion: TaskCompletionSummary?
    public var steps: [WorkbenchBotStep]
    public var hasUnreadCompletion: Bool
    public var isPinned: Bool
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64

    public init(
        id: UUID = UUID(),
        name: String,
        goal: String = "",
        currentStep: String = "",
        spriteID: PixelSpriteID = .mint,
        status: WorkbenchBotStatus = .idle,
        targetNodeIDs: [UUID] = [],
        sessionIDs: [UUID] = [],
        activeSessionID: UUID? = nil,
        activeEngine: String = "auto",
        policy: SessionAutonomyPolicy? = nil,
        resumeTask: ScheduledResumeTask? = nil,
        lastCompletion: TaskCompletionSummary? = nil,
        steps: [WorkbenchBotStep] = [],
        hasUnreadCompletion: Bool = false,
        isPinned: Bool = false,
        createdAtUnixMs: Int64 = WorkbenchBot.nowUnixMs(),
        updatedAtUnixMs: Int64? = nil
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentStep = currentStep.trimmingCharacters(in: .whitespacesAndNewlines)
        self.spriteID = spriteID.canonicalBuiltInID()
        self.status = status
        self.targetNodeIDs = Self.deduplicated(targetNodeIDs)
        let dedupSessions = Self.deduplicated(sessionIDs)
        self.sessionIDs = dedupSessions
        if let activeSessionID, dedupSessions.contains(activeSessionID) {
            self.activeSessionID = activeSessionID
        } else {
            self.activeSessionID = dedupSessions.first
        }
        self.activeEngine = Self.normalizedEngine(activeEngine)
        self.policy = policy ?? SessionAutonomyPolicy(
            sessionId: id.uuidString.lowercased(),
            approvalMode: nil,
            quotaStrategy: nil,
            preferredEngine: nil,
            targetFailoverEngine: nil,
            updatedAtUnixMs: updatedAtUnixMs ?? createdAtUnixMs
        )
        self.resumeTask = resumeTask
        self.lastCompletion = lastCompletion
        self.steps = steps
        self.hasUnreadCompletion = hasUnreadCompletion
        self.isPinned = isPinned
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs ?? createdAtUnixMs
    }

    public static func nowUnixMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    public static func normalizedEngine(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return supportedEngines.contains(lower) ? lower : "auto"
    }

    /// Maps Bot status cleanly to its `PixelSpritePose` (`0% CPU` static except `.working`).
    public var spritePose: PixelSpritePose {
        switch status {
        case .working:
            return .working
        case .pausedQuota:
            return .pausedQuota
        case .waitingApproval:
            return .waiting
        case .completed:
            return hasUnreadCompletion ? .completed : .idle
        case .idle:
            return .idle
        case .failed:
            return .waiting
        case .archived:
            return .offline
        }
    }

    /// Effective non-optional autonomy & quota-resume policy resolved over global defaults.
    public func effectivePolicy(defaults: GlobalAutonomyDefaults = .lockedDefault) -> EffectiveSessionPolicy {
        defaults.resolve(override: policy, sessionId: id.uuidString.lowercased())
    }

    /// Dynamic top-line title for the 3-part compact sidebar Bot row.
    public func displayHeadline(
        activeForegroundCommand: String? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        if status == .pausedQuota {
            if let clock = formattedResumeClock(timeZone: timeZone) {
                return "\(clock) 自动续跑"
            }
            if let countdown = formattedResumeCountdown(now: now) {
                return "\(countdown) 后自动续跑"
            }
            return "等待额度重置"
        }
        if status == .completed, hasUnreadCompletion {
            if let summary = lastCompletion?.summary.trimmingCharacters(in: .whitespacesAndNewlines),
               !summary.isEmpty {
                return summary
            }
        }
        let step = currentStep.trimmingCharacters(in: .whitespacesAndNewlines)
        if !step.isEmpty { return step }
        if let cmd = activeForegroundCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cmd.isEmpty {
            return cmd
        }
        return name.isEmpty ? "Bot" : name
    }

    /// Concise secondary task description line for the bottom-left of the sidebar Bot row.
    public var displayDescription: String {
        let g = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if !g.isEmpty { return g }
        return name.isEmpty ? "等待指令" : name
    }

    /// Concise tertiary machine label for the bottom-right of the sidebar Bot row (NO pill chrome).
    public func machineSummary(nodeNameResolver: (UUID) -> String?) -> String {
        if targetNodeIDs.count > 1 {
            return "\(targetNodeIDs.count) 台机"
        }
        if let first = targetNodeIDs.first,
           let resolved = nodeNameResolver(first)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resolved.isEmpty {
            return resolved
        }
        return "This Mac"
    }

    /// Formatted local `HH:mm` clock string when `resumeTask.resumeAtUnixMs > 0`.
    public func formattedResumeClock(timeZone: TimeZone = .current) -> String? {
        guard let date = resumeTask?.resumeAtDate else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// Compact countdown (`2h14m`, `18m`, `即将`) for a queued quota resume task.
    public func formattedResumeCountdown(now: Date = Date()) -> String? {
        guard let task = resumeTask, task.resumeAtUnixMs > 0 else { return nil }
        let nowMs = Self.nowUnixMs(now)
        let dummyWindow = AgentQuotaWindow(
            windowMinutes: AgentQuotaWindow.fiveHourMinutes,
            remainingFraction: 0,
            resetAtUnixMs: task.resumeAtUnixMs
        )
        guard let formatted = dummyWindow?.formattedResetCountdown(nowUnixMs: nowMs) else { return nil }
        return formatted == "now" ? "即将" : formatted
    }

    /// Derives a short concise Bot title from a user's first one-sentence instruction.
    public static func deriveName(fromGoal goal: String, maxCharacters: Int = 18) -> String {
        let singleLine = goal
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !singleLine.isEmpty else { return "新 Bot" }
        if singleLine.count <= maxCharacters { return singleLine }
        return String(singleLine.prefix(maxCharacters - 1)) + "…"
    }

    /// Canonical engine display name for pickers and banners.
    public static func engineDisplayName(_ engine: String) -> String {
        switch engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "gemini": return "Gemini"
        default: return "自动"
        }
    }

    /// Canonical `CanonicalAgentKind` matching `activeEngine`, if concrete.
    public var canonicalAgentKind: CanonicalAgentKind? {
        switch activeEngine.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "gemini": return .gemini
        default: return nil
        }
    }

    /// Sorts active Bots deterministically: pinned first, then status urgency, then most recently updated.
    public static func sortForSidebar(_ bots: [WorkbenchBot]) -> [WorkbenchBot] {
        bots.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            let lRank = lhs.status.sortRank(hasUnreadCompletion: lhs.hasUnreadCompletion)
            let rRank = rhs.status.sortRank(hasUnreadCompletion: rhs.hasUnreadCompletion)
            if lRank != rRank { return lRank < rRank }
            if lhs.updatedAtUnixMs != rhs.updatedAtUnixMs { return lhs.updatedAtUnixMs > rhs.updatedAtUnixMs }
            return lhs.createdAtUnixMs > rhs.createdAtUnixMs
        }
    }

    private static func deduplicated(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        var result: [UUID] = []
        result.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }
}
