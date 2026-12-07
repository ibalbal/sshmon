#if os(macOS)
import Foundation
import SSHMonCore

/// A single file entry reported by `git status --porcelain=v2 -z`.
public struct GitFileChange: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let oldPath: String?
    public let status: DiffFileStatus
    public let isStaged: Bool
    public let isConflicted: Bool

    public init(
        path: String,
        oldPath: String? = nil,
        status: DiffFileStatus,
        isStaged: Bool,
        isConflicted: Bool = false
    ) {
        self.id = "\(isStaged ? "S" : "U"):\(status.rawValue):\(path)"
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.isStaged = isStaged
        self.isConflicted = isConflicted
    }
}

/// Snapshot of a local Git working tree's branch and pending file states.
public struct GitRepositoryStatus: Codable, Equatable, Sendable {
    public let branch: String
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let staged: [GitFileChange]
    public let unstaged: [GitFileChange]
    public let untracked: [GitFileChange]
    public let hasConflicts: Bool
    public let isDetachedHead: Bool

    public var isClean: Bool {
        staged.isEmpty && unstaged.isEmpty && untracked.isEmpty && !hasConflicts
    }

    public init(
        branch: String,
        upstream: String? = nil,
        ahead: Int = 0,
        behind: Int = 0,
        staged: [GitFileChange] = [],
        unstaged: [GitFileChange] = [],
        untracked: [GitFileChange] = [],
        hasConflicts: Bool = false,
        isDetachedHead: Bool = false
    ) {
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
        self.hasConflicts = hasConflicts
        self.isDetachedHead = isDetachedHead
    }
}

/// Normalized CI check status bucket returned by `gh pr checks --json`.
public enum PRCheckBucket: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pass
    case fail
    case pending
    case skipping
    case cancel

    public static func parse(bucket: String?, state: String?) -> PRCheckBucket {
        let normalizedBucket = (bucket ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedBucket {
        case "pass", "success": return .pass
        case "fail", "failure", "error", "timed_out", "action_required": return .fail
        case "pending", "queued", "in_progress", "expected", "waiting": return .pending
        case "skipping", "skipped", "neutral": return .skipping
        case "cancel", "cancelled", "canceled", "stale": return .cancel
        default: break
        }
        let normalizedState = (state ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedState {
        case "success", "pass", "completed": return .pass
        case "failure", "fail", "error", "timed_out", "startup_failure", "action_required": return .fail
        case "skipped", "neutral": return .skipping
        case "cancelled", "canceled", "stale": return .cancel
        default: return .pending
        }
    }
}

/// A single GitHub Actions / status check row for a pull request.
public struct PRCheckItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let state: String
    public let bucket: PRCheckBucket
    public let workflow: String
    public let link: String
    public let summary: String

    public init(
        name: String,
        state: String,
        bucket: PRCheckBucket,
        workflow: String = "",
        link: String = "",
        summary: String = ""
    ) {
        self.id = "\(workflow)::\(name)::\(link)"
        self.name = name
        self.state = state
        self.bucket = bucket
        self.workflow = workflow
        self.link = link
        self.summary = summary
    }
}

/// Summary metadata for the current branch's GitHub pull request.
public struct PRSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: Int { number }
    public let number: Int
    public let title: String
    public let url: String
    public let state: String
    public let isDraft: Bool
    public let headRefName: String
    public let baseRefName: String
    public let mergeStateStatus: String
    public let reviewDecision: String

    public init(
        number: Int,
        title: String,
        url: String,
        state: String,
        isDraft: Bool = false,
        headRefName: String = "",
        baseRefName: String = "",
        mergeStateStatus: String = "",
        reviewDecision: String = ""
    ) {
        self.number = number
        self.title = title
        self.url = url
        self.state = state
        self.isDraft = isDraft
        self.headRefName = headRefName
        self.baseRefName = baseRefName
        self.mergeStateStatus = mergeStateStatus
        self.reviewDecision = reviewDecision
    }
}

/// Visibility-aware adaptive backoff state machine for polling PR checks.
/// Progresses `15s -> 30s -> 60s -> 120s` when checks are stable and non-pending,
/// resets to `15s` on pending checks or any state change, and pauses completely
/// (`currentInterval == nil`) when `isVisible == false`.
public struct ChecksPollingBackoff: Equatable, Sendable {
    public static let defaultSteps: [TimeInterval] = [15, 30, 60, 120]

    public let steps: [TimeInterval]
    public private(set) var isVisible: Bool
    public private(set) var stepIndex: Int
    public private(set) var lastFingerprint: String?

    public init(
        steps: [TimeInterval] = ChecksPollingBackoff.defaultSteps,
        isVisible: Bool = true
    ) {
        let valid = steps.filter { $0.isFinite && $0 > 0 }
        self.steps = valid.isEmpty ? Self.defaultSteps : valid
        self.isVisible = isVisible
        self.stepIndex = 0
        self.lastFingerprint = nil
    }

    /// Current polling delay, or `nil` while paused because the panel is hidden.
    public var currentInterval: TimeInterval? {
        guard isVisible else { return nil }
        return steps[min(stepIndex, steps.count - 1)]
    }

    public mutating func setVisible(_ visible: Bool) {
        if visible && !isVisible {
            stepIndex = 0
        }
        isVisible = visible
    }

    /// Updates backoff after a poll completes and returns the next polling delay
    /// (`nil` if currently hidden).
    @discardableResult
    public mutating func recordPoll(checks: [PRCheckItem]) -> TimeInterval? {
        let fingerprint = Self.fingerprint(for: checks)
        let hasPending = checks.contains { $0.bucket == .pending }
        if hasPending || lastFingerprint == nil || lastFingerprint != fingerprint {
            stepIndex = 0
        } else {
            stepIndex = min(stepIndex + 1, steps.count - 1)
        }
        lastFingerprint = fingerprint
        return currentInterval
    }

    public mutating func reset() {
        stepIndex = 0
        lastFingerprint = nil
    }

    private static func fingerprint(for checks: [PRCheckItem]) -> String {
        checks
            .map { "\($0.workflow)|\($0.name)|\($0.bucket.rawValue)|\($0.state)|\($0.summary)" }
            .sorted()
            .joined(separator: "\n")
    }
}
#endif
