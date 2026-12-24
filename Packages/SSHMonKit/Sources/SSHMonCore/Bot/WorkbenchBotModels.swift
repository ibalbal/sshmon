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

/// Execution state for one concise human-readable step, message card, or terminal link inside a `WorkbenchBot`.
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

/// First-class unified intelligent worker (`Bot`) running in hybrid mode:
/// - Explicit `primaryNodeID` + `workingDirectory` where the main structured CLI conversation runs.
/// - Optional `connectedNodeIDs` (deduplicated, never duplicating `primaryNodeID`) for worker nodes.
/// - Persistent bounded `messages` stream (`<= 200` items) with credential redaction and `4000`-char excerpts.
/// - Scoped `terminalLinks` binding real Metal PTY child terminals back into the Bot's conversation.
/// - Seamless legacy v3 JSON decoding (`targetNodeIDs` -> `primaryNodeID` + `connectedNodeIDs`).
public struct WorkbenchBot: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Shared `UserDefaults` key aligned with the `AI 与续跑` Global Settings page.
    public static let sharedAutonomyDefaultsKey = "airtty.autonomy.defaults.v1"
    /// Stable UUID aligned with `WorkbenchNodeItem.localMacNodeID` ("This Mac").
    public static let defaultLocalNodeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    public static let supportedEngines: [String] = ["auto", "claude", "codex", "gemini", "agy", "opencode"]
    public static let maxPersistedMessages = 200
    public static let maxExcerptCharacters = 4_000

    public var id: UUID
    public var name: String
    public var goal: String
    public var currentStep: String
    public var spriteID: PixelSpriteID
    public var status: WorkbenchBotStatus
    public var primaryNodeID: UUID {
        didSet {
            let cleaned = Self.deduplicated(connectedNodeIDs, excluding: primaryNodeID)
            if cleaned != connectedNodeIDs {
                connectedNodeIDs = cleaned
            }
        }
    }
    public var workingDirectory: String
    public var connectedNodeIDs: [UUID] {
        didSet {
            let cleaned = Self.deduplicated(connectedNodeIDs, excluding: primaryNodeID)
            if cleaned != connectedNodeIDs {
                connectedNodeIDs = cleaned
            }
        }
    }
    /// The tabs the Bot owns: tab-level, so pane replacement never unbinds them.
    public var sessionIDs: [TerminalTabID]
    public var activeSessionID: TerminalTabID?
    public var activeEngine: String
    public var primaryCLISessionRef: String?
    public var terminalLinks: [WorkbenchBotTerminalLink]
    public var messages: [WorkbenchBotMessage]
    public var policy: SessionAutonomyPolicy
    public var resumeTask: ScheduledResumeTask?
    public var lastCompletion: TaskCompletionSummary?
    public var steps: [WorkbenchBotStep]
    public var hasUnreadCompletion: Bool
    public var isPinned: Bool
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64

    /// Ordered deduplicated list of all execution nodes (`[primaryNodeID] + connectedNodeIDs`).
    public var allNodeIDs: [UUID] {
        [primaryNodeID] + connectedNodeIDs
    }

    /// Backwards-compatible computed view over `[primaryNodeID] + connectedNodeIDs`.
    public var targetNodeIDs: [UUID] {
        get { allNodeIDs }
        set {
            let dedup = Self.deduplicated(newValue)
            if let first = dedup.first {
                primaryNodeID = first
                connectedNodeIDs = Array(dedup.dropFirst())
            } else {
                connectedNodeIDs = []
            }
        }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        goal: String = "",
        currentStep: String = "",
        spriteID: PixelSpriteID = .mint,
        status: WorkbenchBotStatus = .idle,
        primaryNodeID: UUID? = nil,
        workingDirectory: String = "~",
        connectedNodeIDs: [UUID] = [],
        targetNodeIDs: [UUID] = [],
        sessionIDs: [TerminalTabID] = [],
        activeSessionID: TerminalTabID? = nil,
        activeEngine: String = "auto",
        primaryCLISessionRef: String? = nil,
        terminalLinks: [WorkbenchBotTerminalLink] = [],
        messages: [WorkbenchBotMessage] = [],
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

        let dedupLegacy = Self.deduplicated(targetNodeIDs)
        let resolvedPrimary = primaryNodeID ?? dedupLegacy.first ?? Self.defaultLocalNodeID
        let rawConnected = primaryNodeID != nil
            ? connectedNodeIDs + dedupLegacy
            : connectedNodeIDs + Array(dedupLegacy.dropFirst())
        self.primaryNodeID = resolvedPrimary
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        self.workingDirectory = trimmedDir.isEmpty ? "~" : trimmedDir
        self.connectedNodeIDs = Self.deduplicated(rawConnected, excluding: resolvedPrimary)

        let dedupSessions = Self.deduplicated(sessionIDs)
        self.sessionIDs = dedupSessions
        if let activeSessionID, dedupSessions.contains(activeSessionID) {
            self.activeSessionID = activeSessionID
        } else {
            self.activeSessionID = dedupSessions.first
        }
        self.activeEngine = Self.normalizedEngine(activeEngine)
        let trimmedRef = primaryCLISessionRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.primaryCLISessionRef = (trimmedRef?.isEmpty == false) ? trimmedRef : nil
        self.terminalLinks = Self.deduplicatedTerminalLinks(terminalLinks)
        self.messages = Self.sanitizedMessages(messages)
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

    private enum CodingKeys: String, CodingKey {
        case id, name, goal, currentStep, spriteID, status
        case primaryNodeID, workingDirectory, connectedNodeIDs, targetNodeIDs
        case sessionIDs, activeSessionID, activeEngine
        case primaryCLISessionRef, terminalLinks, messages
        case policy, resumeTask, lastCompletion, steps
        case hasUnreadCompletion, isPinned, createdAtUnixMs, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(UUID.self, forKey: .id)
        let created = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? Self.nowUnixMs()
        let updated = try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? created
        let explicitPrimary = try c.decodeIfPresent(UUID.self, forKey: .primaryNodeID)
        let explicitConnected = try c.decodeIfPresent([UUID].self, forKey: .connectedNodeIDs) ?? []
        let legacyTargets = try c.decodeIfPresent([UUID].self, forKey: .targetNodeIDs) ?? []

        self.init(
            id: id,
            name: try c.decode(String.self, forKey: .name),
            goal: try c.decodeIfPresent(String.self, forKey: .goal) ?? "",
            currentStep: try c.decodeIfPresent(String.self, forKey: .currentStep) ?? "",
            spriteID: try c.decodeIfPresent(PixelSpriteID.self, forKey: .spriteID) ?? .mint,
            status: try c.decodeIfPresent(WorkbenchBotStatus.self, forKey: .status) ?? .idle,
            primaryNodeID: explicitPrimary,
            workingDirectory: try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "~",
            connectedNodeIDs: explicitConnected,
            targetNodeIDs: legacyTargets,
            sessionIDs: try c.decodeIfPresent([TerminalTabID].self, forKey: .sessionIDs) ?? [],
            activeSessionID: try c.decodeIfPresent(TerminalTabID.self, forKey: .activeSessionID),
            activeEngine: try c.decodeIfPresent(String.self, forKey: .activeEngine) ?? "auto",
            primaryCLISessionRef: try c.decodeIfPresent(String.self, forKey: .primaryCLISessionRef),
            terminalLinks: try c.decodeIfPresent([WorkbenchBotTerminalLink].self, forKey: .terminalLinks) ?? [],
            messages: try c.decodeIfPresent([WorkbenchBotMessage].self, forKey: .messages) ?? [],
            policy: try c.decodeIfPresent(SessionAutonomyPolicy.self, forKey: .policy),
            resumeTask: try c.decodeIfPresent(ScheduledResumeTask.self, forKey: .resumeTask),
            lastCompletion: try c.decodeIfPresent(TaskCompletionSummary.self, forKey: .lastCompletion),
            steps: try c.decodeIfPresent([WorkbenchBotStep].self, forKey: .steps) ?? [],
            hasUnreadCompletion: try c.decodeIfPresent(Bool.self, forKey: .hasUnreadCompletion) ?? false,
            isPinned: try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false,
            createdAtUnixMs: created,
            updatedAtUnixMs: updated
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(goal, forKey: .goal)
        try c.encode(currentStep, forKey: .currentStep)
        try c.encode(spriteID, forKey: .spriteID)
        try c.encode(status, forKey: .status)
        try c.encode(primaryNodeID, forKey: .primaryNodeID)
        try c.encode(workingDirectory, forKey: .workingDirectory)
        try c.encode(connectedNodeIDs, forKey: .connectedNodeIDs)
        try c.encode(sessionIDs, forKey: .sessionIDs)
        try c.encodeIfPresent(activeSessionID, forKey: .activeSessionID)
        try c.encode(activeEngine, forKey: .activeEngine)
        try c.encodeIfPresent(primaryCLISessionRef, forKey: .primaryCLISessionRef)
        try c.encode(terminalLinks, forKey: .terminalLinks)
        try c.encode(Self.sanitizedMessages(messages), forKey: .messages)
        try c.encode(policy, forKey: .policy)
        try c.encodeIfPresent(resumeTask, forKey: .resumeTask)
        try c.encodeIfPresent(lastCompletion, forKey: .lastCompletion)
        try c.encode(steps, forKey: .steps)
        try c.encode(hasUnreadCompletion, forKey: .hasUnreadCompletion)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encode(createdAtUnixMs, forKey: .createdAtUnixMs)
        try c.encode(updatedAtUnixMs, forKey: .updatedAtUnixMs)
    }

    // MARK: - Formatting & Sorting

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
        case .working: return .working
        case .pausedQuota: return .pausedQuota
        case .waitingApproval, .failed: return .waiting
        case .completed: return hasUnreadCompletion ? .completed : .idle
        case .idle: return .idle
        case .archived: return .offline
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
            if let clock = formattedResumeClock(timeZone: timeZone) { return "\(clock) 自动续跑" }
            if let countdown = formattedResumeCountdown(now: now) { return "\(countdown) 后自动续跑" }
            return "等待额度重置"
        }
        if status == .completed, hasUnreadCompletion,
           let summary = lastCompletion?.summary.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            return summary
        }
        let step = currentStep.trimmingCharacters(in: .whitespacesAndNewlines)
        if !step.isEmpty { return step }
        if let cmd = activeForegroundCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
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
        let nodes = allNodeIDs
        if nodes.count > 1 {
            return "\(nodes.count) 台机"
        }
        if let resolved = nodeNameResolver(primaryNodeID)?.trimmingCharacters(in: .whitespacesAndNewlines),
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
        let dummyWindow = AgentQuotaWindow(
            windowMinutes: AgentQuotaWindow.fiveHourMinutes,
            remainingFraction: 0,
            resetAtUnixMs: task.resumeAtUnixMs
        )
        guard let formatted = dummyWindow?.formattedResetCountdown(nowUnixMs: Self.nowUnixMs(now)) else { return nil }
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
        case "agy": return "agy"
        case "opencode": return "OpenCode"
        default: return "自动"
        }
    }

    /// Canonical `CanonicalAgentKind` matching `activeEngine`, if concrete.
    public var canonicalAgentKind: CanonicalAgentKind? {
        switch activeEngine.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "gemini": return .gemini
        case "agy": return .agy
        case "opencode": return .opencode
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

    private static func deduplicated<ID: Hashable>(_ ids: [ID], excluding excluded: ID? = nil) -> [ID] {
        var seen = Set<ID>()
        if let excluded { seen.insert(excluded) }
        var result: [ID] = []
        result.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private static func deduplicatedTerminalLinks(_ links: [WorkbenchBotTerminalLink]) -> [WorkbenchBotTerminalLink] {
        var order: [TerminalTabID] = []
        var bySession: [TerminalTabID: WorkbenchBotTerminalLink] = [:]
        for link in links {
            if bySession[link.sessionID] == nil {
                order.append(link.sessionID)
            }
            bySession[link.sessionID] = link
        }
        var result = order.compactMap { bySession[$0] }
        if let lastPrimaryIdx = result.lastIndex(where: { $0.isPrimary }) {
            for idx in result.indices where idx != lastPrimaryIdx {
                result[idx].isPrimary = false
            }
        }
        return result
    }

    private static func sanitizedMessages(_ raw: [WorkbenchBotMessage]) -> [WorkbenchBotMessage] {
        let slice = raw.count > maxPersistedMessages ? raw.suffix(maxPersistedMessages) : raw[...]
        return slice.map { $0.redacted(maxExcerptCharacters: maxExcerptCharacters) }
    }
}
