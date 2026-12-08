import Foundation

/// Auto-approval preset mirrored from `mesh/agent/resume_scheduler.go`.
/// Locked user default is `.balanced` (Tier B requires explicit approval).
/// Even under `.autonomous`, hardcoded Tier C blocks and explicit escalate/ask rules remain enforced.
public enum ApprovalMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case balanced = "balanced"
    case autonomous = "autonomous"
    case strict = "strict"

    public static let lockedDefault: ApprovalMode = .balanced
}

/// Strategy used when an agent session hits a quota or rate boundary.
/// Locked user default is `.sameEngineResume` (wait for reset and resume same engine).
public enum QuotaExhaustedStrategy: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case sameEngineResume = "same_engine_resume"
    case failoverChain = "failover_chain"
    case manual = "manual"

    public static let lockedDefault: QuotaExhaustedStrategy = .sameEngineResume
}

/// Reason an agent session paused on a quota or rate boundary.
public enum QuotaExhaustedReason: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case fiveHourLimit = "five_hour_limit"
    case weeklyLimit = "weekly_limit"
    case rateLimit = "rate_limit"
}

/// Lifecycle state of a persisted `ScheduledResumeTask`.
public enum TaskResumeStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case queued = "queued"
    case pausedManual = "paused_manual"
    case dispatched = "dispatched"
    case completed = "completed"
    case cancelled = "cancelled"
    case failed = "failed"

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed: return true
        case .queued, .pausedManual, .dispatched: return false
        }
    }

    public var isPending: Bool {
        self == .queued || self == .pausedManual
    }

    public var isActive: Bool { !isTerminal }
}

/// Global autonomy and quota-resume defaults persisted by `netd` in `autonomy_state.json`.
public struct GlobalAutonomyDefaults: Codable, Equatable, Hashable, Sendable {
    public static let concreteEngines: [String] = ["claude", "codex", "gemini", "agy", "opencode"]
    public static let minAutoRetries = 1
    public static let maxAutoRetriesLimit = 20
    public static let minFallbackBackoffSec = 30
    public static let maxFallbackBackoffSec = 86_400
    public static let lockedDefault = GlobalAutonomyDefaults()

    public var approvalMode: ApprovalMode
    public var quotaStrategy: QuotaExhaustedStrategy
    public var defaultEngine: String
    public var fallbackOrder: [String]
    public var maxAutoRetries: Int
    public var fallbackBackoffSec: Int

    public init(
        approvalMode: ApprovalMode = .balanced, quotaStrategy: QuotaExhaustedStrategy = .sameEngineResume,
        defaultEngine: String = "auto", fallbackOrder: [String] = GlobalAutonomyDefaults.concreteEngines,
        maxAutoRetries: Int = 5, fallbackBackoffSec: Int = 900
    ) {
        self.approvalMode = approvalMode; self.quotaStrategy = quotaStrategy
        self.defaultEngine = defaultEngine; self.fallbackOrder = fallbackOrder
        self.maxAutoRetries = maxAutoRetries; self.fallbackBackoffSec = fallbackBackoffSec
    }

    /// Clamps numeric bounds, normalizes selectable engines, deduplicates `fallbackOrder`,
    /// and cleanly appends any missing canonical engines (e.g. upgrading a legacy 3-engine order).
    public func normalized() -> GlobalAutonomyDefaults {
        let trimmedDefault = defaultEngine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedDefault = (trimmedDefault == "auto" || Self.concreteEngines.contains(trimmedDefault))
            ? trimmedDefault
            : "auto"

        var seen: Set<String> = []
        var order: [String] = []
        for raw in fallbackOrder {
            let eng = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if Self.concreteEngines.contains(eng), seen.insert(eng).inserted {
                order.append(eng)
            }
        }
        for eng in Self.concreteEngines where seen.insert(eng).inserted {
            order.append(eng)
        }

        return GlobalAutonomyDefaults(
            approvalMode: approvalMode,
            quotaStrategy: quotaStrategy,
            defaultEngine: resolvedDefault,
            fallbackOrder: order,
            maxAutoRetries: min(max(maxAutoRetries, Self.minAutoRetries), Self.maxAutoRetriesLimit),
            fallbackBackoffSec: min(max(fallbackBackoffSec, Self.minFallbackBackoffSec), Self.maxFallbackBackoffSec)
        )
    }

    /// Pure-Swift local fallback resolver so UI stays responsive even when `netd` is offline.
    public func resolve(override: SessionAutonomyPolicy?, sessionId: String? = nil) -> EffectiveSessionPolicy {
        let base = normalized()
        let sid = (sessionId ?? override?.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let effectiveApproval = override?.approvalMode ?? base.approvalMode
        let inheritsApproval = override?.approvalMode == nil

        let effectiveQuota = override?.quotaStrategy ?? base.quotaStrategy
        let inheritsQuota = override?.quotaStrategy == nil

        var effectivePreferred = base.defaultEngine
        var inheritsPreferred = true
        if let rawPref = override?.preferredEngine?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           rawPref == "auto" || Self.concreteEngines.contains(rawPref) {
            effectivePreferred = rawPref
            inheritsPreferred = false
        }

        var effectiveTarget: String?
        if let rawTarget = override?.targetFailoverEngine?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           Self.concreteEngines.contains(rawTarget) {
            effectiveTarget = rawTarget
        }

        let hasOverride = !inheritsApproval || !inheritsQuota || !inheritsPreferred || effectiveTarget != nil
        return EffectiveSessionPolicy(
            sessionId: sid,
            approvalMode: effectiveApproval,
            quotaStrategy: effectiveQuota,
            preferredEngine: effectivePreferred,
            targetFailoverEngine: effectiveTarget,
            fallbackOrder: base.fallbackOrder,
            maxAutoRetries: base.maxAutoRetries,
            fallbackBackoffSec: base.fallbackBackoffSec,
            inheritsApproval: inheritsApproval,
            inheritsQuotaStrategy: inheritsQuota,
            inheritsPreferredEngine: inheritsPreferred,
            hasSessionOverride: hasOverride
        )
    }
}

/// Optional per-session overrides layered on top of `GlobalAutonomyDefaults`.
public struct SessionAutonomyPolicy: Codable, Equatable, Hashable, Sendable {
    public var sessionId: String
    public var approvalMode: ApprovalMode?
    public var quotaStrategy: QuotaExhaustedStrategy?
    public var preferredEngine: String?
    public var targetFailoverEngine: String?
    public var updatedAtUnixMs: Int64

    public init(
        sessionId: String, approvalMode: ApprovalMode? = nil, quotaStrategy: QuotaExhaustedStrategy? = nil,
        preferredEngine: String? = nil, targetFailoverEngine: String? = nil, updatedAtUnixMs: Int64 = 0
    ) {
        self.sessionId = sessionId; self.approvalMode = approvalMode; self.quotaStrategy = quotaStrategy
        self.preferredEngine = preferredEngine; self.targetFailoverEngine = targetFailoverEngine
        self.updatedAtUnixMs = updatedAtUnixMs
    }
}

/// Resolved non-optional policy view for a single session.
public struct EffectiveSessionPolicy: Codable, Equatable, Hashable, Sendable {
    public var sessionId: String
    public var approvalMode: ApprovalMode
    public var quotaStrategy: QuotaExhaustedStrategy
    public var preferredEngine: String
    public var targetFailoverEngine: String?
    public var fallbackOrder: [String]
    public var maxAutoRetries: Int
    public var fallbackBackoffSec: Int
    public var inheritsApproval: Bool
    public var inheritsQuotaStrategy: Bool
    public var inheritsPreferredEngine: Bool
    public var hasSessionOverride: Bool

    public init(
        sessionId: String, approvalMode: ApprovalMode, quotaStrategy: QuotaExhaustedStrategy,
        preferredEngine: String, targetFailoverEngine: String? = nil,
        fallbackOrder: [String] = GlobalAutonomyDefaults.concreteEngines,
        maxAutoRetries: Int = 5, fallbackBackoffSec: Int = 900,
        inheritsApproval: Bool = true, inheritsQuotaStrategy: Bool = true,
        inheritsPreferredEngine: Bool = true, hasSessionOverride: Bool = false
    ) {
        self.sessionId = sessionId; self.approvalMode = approvalMode; self.quotaStrategy = quotaStrategy
        self.preferredEngine = preferredEngine; self.targetFailoverEngine = targetFailoverEngine
        self.fallbackOrder = fallbackOrder; self.maxAutoRetries = maxAutoRetries
        self.fallbackBackoffSec = fallbackBackoffSec; self.inheritsApproval = inheritsApproval
        self.inheritsQuotaStrategy = inheritsQuotaStrategy
        self.inheritsPreferredEngine = inheritsPreferredEngine; self.hasSessionOverride = hasSessionOverride
    }
}

/// Completion outcome attached when a scheduled task finishes.
public struct TaskCompletionSummary: Codable, Equatable, Hashable, Sendable {
    public var changedFiles: [String]?
    public var testsPassed: Bool
    public var summary: String
    public var completedAtUnixMs: Int64

    public init(changedFiles: [String]? = nil, testsPassed: Bool, summary: String, completedAtUnixMs: Int64 = 0) {
        self.changedFiles = changedFiles
        self.testsPassed = testsPassed
        self.summary = summary
        self.completedAtUnixMs = completedAtUnixMs
    }
}

/// Persistent quota-exhausted auto-resume or engine-failover task (`agent.ScheduledResumeTask`).
public struct ScheduledResumeTask: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var sessionId: String
    public var nodeId: String?
    public var engine: String
    public var taskGoal: String
    public var currentStep: String?
    public var resumePrompt: String?
    public var resumeCommand: String?
    public var workspaceDir: String?
    public var reason: QuotaExhaustedReason
    public var status: TaskResumeStatus
    public var resumeAtUnixMs: Int64
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64
    public var attemptCount: Int
    public var maxAttempts: Int
    public var failoverFromEngine: String?
    public var lastError: String?
    public var completionSummary: TaskCompletionSummary?

    public var resumeAtDate: Date? {
        resumeAtUnixMs > 0 ? Date(timeIntervalSince1970: TimeInterval(resumeAtUnixMs) / 1000.0) : nil
    }

    public func remainingSeconds(at now: Date = Date()) -> TimeInterval {
        guard let target = resumeAtDate else { return 0 }
        return max(0, target.timeIntervalSince(now))
    }

    public init(
        id: String, sessionId: String, nodeId: String? = nil, engine: String, taskGoal: String,
        currentStep: String? = nil, resumePrompt: String? = nil, resumeCommand: String? = nil,
        workspaceDir: String? = nil, reason: QuotaExhaustedReason, status: TaskResumeStatus,
        resumeAtUnixMs: Int64, createdAtUnixMs: Int64, updatedAtUnixMs: Int64,
        attemptCount: Int = 0, maxAttempts: Int = 5, failoverFromEngine: String? = nil,
        lastError: String? = nil, completionSummary: TaskCompletionSummary? = nil
    ) {
        self.id = id; self.sessionId = sessionId; self.nodeId = nodeId; self.engine = engine
        self.taskGoal = taskGoal; self.currentStep = currentStep; self.resumePrompt = resumePrompt
        self.resumeCommand = resumeCommand; self.workspaceDir = workspaceDir; self.reason = reason
        self.status = status; self.resumeAtUnixMs = resumeAtUnixMs
        self.createdAtUnixMs = createdAtUnixMs; self.updatedAtUnixMs = updatedAtUnixMs
        self.attemptCount = attemptCount; self.maxAttempts = maxAttempts
        self.failoverFromEngine = failoverFromEngine; self.lastError = lastError
        self.completionSummary = completionSummary
    }
}

/// Dispatch event emitted when a task fires for auto-resume, failover, or manual override.
public struct ResumeDispatchEvent: Codable, Equatable, Hashable, Sendable {
    public var task: ScheduledResumeTask
    public var trigger: String
    public var handoffPrompt: String
    public var dispatchedAtUnixMs: Int64

    public init(task: ScheduledResumeTask, trigger: String, handoffPrompt: String, dispatchedAtUnixMs: Int64) {
        self.task = task; self.trigger = trigger
        self.handoffPrompt = handoffPrompt; self.dispatchedAtUnixMs = dispatchedAtUnixMs
    }
}

/// Request payload for `POST /v1/agent/resume/tasks`.
public struct QuotaExhaustedReportRequest: Codable, Equatable, Hashable, Sendable {
    public var sessionId: String
    public var nodeId: String?
    public var engine: String
    public var taskGoal: String
    public var currentStep: String?
    public var resumePrompt: String?
    public var resumeCommand: String?
    public var workspaceDir: String?
    public var reason: QuotaExhaustedReason?
    public var resetAtUnixMs: Int64?
    public var earliestResetAtUnixMs: Int64?
    public var healthyEngines: [String]?

    public init(
        sessionId: String, nodeId: String? = nil, engine: String, taskGoal: String,
        currentStep: String? = nil, resumePrompt: String? = nil, resumeCommand: String? = nil,
        workspaceDir: String? = nil, reason: QuotaExhaustedReason? = nil,
        resetAtUnixMs: Int64? = nil, earliestResetAtUnixMs: Int64? = nil,
        healthyEngines: [String]? = nil
    ) {
        self.sessionId = sessionId; self.nodeId = nodeId; self.engine = engine
        self.taskGoal = taskGoal; self.currentStep = currentStep; self.resumePrompt = resumePrompt
        self.resumeCommand = resumeCommand; self.workspaceDir = workspaceDir; self.reason = reason
        self.resetAtUnixMs = resetAtUnixMs; self.earliestResetAtUnixMs = earliestResetAtUnixMs
        self.healthyEngines = healthyEngines
    }
}

public struct SessionAutonomyPolicyResponse: Codable, Equatable, Hashable, Sendable {
    public var override: SessionAutonomyPolicy?
    public var effective: EffectiveSessionPolicy
    public init(override: SessionAutonomyPolicy? = nil, effective: EffectiveSessionPolicy) {
        self.override = override; self.effective = effective
    }
}

public struct SessionAutonomyDeleteResponse: Codable, Equatable, Hashable, Sendable {
    public var deleted: Bool
    public var effective: EffectiveSessionPolicy
    public init(deleted: Bool, effective: EffectiveSessionPolicy) {
        self.deleted = deleted; self.effective = effective
    }
}

public struct ResumeTasksListResponse: Codable, Equatable, Hashable, Sendable {
    public var tasks: [ScheduledResumeTask]
    public init(tasks: [ScheduledResumeTask] = []) { self.tasks = tasks }
}

public struct ResumeTaskActionResponse: Codable, Equatable, Hashable, Sendable {
    public var task: ScheduledResumeTask
    public var dispatched: Bool?
    public var dispatchEvent: ResumeDispatchEvent?
    public init(task: ScheduledResumeTask, dispatched: Bool? = nil, dispatchEvent: ResumeDispatchEvent? = nil) {
        self.task = task; self.dispatched = dispatched; self.dispatchEvent = dispatchEvent
    }
}

public struct ResumeSwitchEngineRequest: Codable, Equatable, Hashable, Sendable {
    public var targetEngine: String
    public init(targetEngine: String) { self.targetEngine = targetEngine }
}
