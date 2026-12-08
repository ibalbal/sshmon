#if os(macOS)
import Foundation
import SSHMonCore

/// Validation error thrown before dispatching an autonomy or resume control-socket request.
public enum AutonomyControlPathError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case invalidIdentifier(field: String, value: String)

    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let field, _):
            return "\(field) is empty, malformed, or contains unsafe path traversal characters."
        }
    }
}

/// Encodes and validates authenticated local `netd` control paths for `mesh/netd/resume_control.go`.
/// Path segments use strict RFC 3986 unreserved percent-encoding and reject traversal/control chars fail-closed.
public enum AutonomyControlPath {
    public static let maxIdentifierBytes = 128
    public static let defaults = "/v1/agent/autonomy/defaults"
    public static let tasksBase = "/v1/agent/resume/tasks"

    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    public static func encodePathSegment(_ raw: String, field: String) throws -> String {
        guard !raw.isEmpty,
              raw.utf8.count <= maxIdentifierBytes,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              !raw.contains(".."),
              !raw.contains("/"),
              !raw.contains("\\") else {
            throw AutonomyControlPathError.invalidIdentifier(field: field, value: raw)
        }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 {
                throw AutonomyControlPathError.invalidIdentifier(field: field, value: raw)
            }
        }
        var out: [UInt8] = []
        out.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            if isRFC3986Unreserved(byte) {
                out.append(byte)
            } else {
                out.append(0x25) // '%'
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func sessionPolicy(sessionId: String) throws -> String {
        let encoded = try encodePathSegment(sessionId, field: "sessionId")
        return "/v1/agent/autonomy/sessions/\(encoded)"
    }

    public static func tasks(
        sessionId: String? = nil,
        status: TaskResumeStatus? = nil,
        activeOnly: Bool = false
    ) -> String {
        var items: [URLQueryItem] = []
        if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            items.append(URLQueryItem(name: "sessionId", value: sid))
        }
        if let status {
            items.append(URLQueryItem(name: "status", value: status.rawValue))
        }
        if activeOnly {
            items.append(URLQueryItem(name: "activeOnly", value: "true"))
        }
        guard !items.isEmpty else { return tasksBase }
        var components = URLComponents()
        components.path = tasksBase
        components.queryItems = items
        return components.percentEncodedQuery
            .map { "\(tasksBase)?\($0.replacingOccurrences(of: "+", with: "%2B"))" } ?? tasksBase
    }

    public static func taskAction(id: String, action: String) throws -> String {
        let encoded = try encodePathSegment(id, field: "taskId")
        return "\(tasksBase)/\(encoded)/\(action)"
    }

    private static func isRFC3986Unreserved(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // -
            || byte == 0x2E // .
            || byte == 0x5F // _
            || byte == 0x7E // ~
    }
}

/// Authenticated daemon IPC contract for global/session autonomy policies and persistent resume tasks.
public protocol AutonomyIPCClientProtocol: Sendable {
    func fetchAutonomyDefaults(timeout: TimeInterval) async throws -> GlobalAutonomyDefaults
    func updateAutonomyDefaults(_ defaults: GlobalAutonomyDefaults, timeout: TimeInterval) async throws -> GlobalAutonomyDefaults
    func fetchSessionAutonomyPolicy(sessionId: String, timeout: TimeInterval) async throws -> SessionAutonomyPolicyResponse
    func updateSessionAutonomyPolicy(_ policy: SessionAutonomyPolicy, timeout: TimeInterval) async throws -> SessionAutonomyPolicyResponse
    func deleteSessionAutonomyPolicy(sessionId: String, timeout: TimeInterval) async throws -> SessionAutonomyDeleteResponse
    func listResumeTasks(
        sessionId: String?,
        status: TaskResumeStatus?,
        activeOnly: Bool,
        timeout: TimeInterval
    ) async throws -> [ScheduledResumeTask]
    func recordQuotaExhausted(_ report: QuotaExhaustedReportRequest, timeout: TimeInterval) async throws -> ResumeTaskActionResponse
    func triggerResumeTaskNow(id: String, timeout: TimeInterval) async throws -> ResumeTaskActionResponse
    func switchResumeTaskEngineNow(id: String, targetEngine: String, timeout: TimeInterval) async throws -> ResumeTaskActionResponse
    func cancelResumeTask(id: String, timeout: TimeInterval) async throws -> ScheduledResumeTask
    func completeResumeTask(id: String, summary: TaskCompletionSummary, timeout: TimeInterval) async throws -> ScheduledResumeTask
}

public extension AutonomyIPCClientProtocol {
    func fetchAutonomyDefaults() async throws -> GlobalAutonomyDefaults {
        try await fetchAutonomyDefaults(timeout: 5)
    }

    func updateAutonomyDefaults(_ defaults: GlobalAutonomyDefaults) async throws -> GlobalAutonomyDefaults {
        try await updateAutonomyDefaults(defaults, timeout: 5)
    }

    func fetchSessionAutonomyPolicy(sessionId: String) async throws -> SessionAutonomyPolicyResponse {
        try await fetchSessionAutonomyPolicy(sessionId: sessionId, timeout: 5)
    }

    func updateSessionAutonomyPolicy(_ policy: SessionAutonomyPolicy) async throws -> SessionAutonomyPolicyResponse {
        try await updateSessionAutonomyPolicy(policy, timeout: 5)
    }

    func deleteSessionAutonomyPolicy(sessionId: String) async throws -> SessionAutonomyDeleteResponse {
        try await deleteSessionAutonomyPolicy(sessionId: sessionId, timeout: 5)
    }

    func listResumeTasks(
        sessionId: String? = nil,
        status: TaskResumeStatus? = nil,
        activeOnly: Bool = false
    ) async throws -> [ScheduledResumeTask] {
        try await listResumeTasks(sessionId: sessionId, status: status, activeOnly: activeOnly, timeout: 5)
    }

    func recordQuotaExhausted(_ report: QuotaExhaustedReportRequest) async throws -> ResumeTaskActionResponse {
        try await recordQuotaExhausted(report, timeout: 5)
    }

    func triggerResumeTaskNow(id: String) async throws -> ResumeTaskActionResponse {
        try await triggerResumeTaskNow(id: id, timeout: 5)
    }

    func switchResumeTaskEngineNow(id: String, targetEngine: String) async throws -> ResumeTaskActionResponse {
        try await switchResumeTaskEngineNow(id: id, targetEngine: targetEngine, timeout: 5)
    }

    func cancelResumeTask(id: String) async throws -> ScheduledResumeTask {
        try await cancelResumeTask(id: id, timeout: 5)
    }

    func completeResumeTask(id: String, summary: TaskCompletionSummary) async throws -> ScheduledResumeTask {
        try await completeResumeTask(id: id, summary: summary, timeout: 5)
    }
}

extension MeshIPCClient: AutonomyIPCClientProtocol {
    public func fetchAutonomyDefaults(timeout: TimeInterval = 5) async throws -> GlobalAutonomyDefaults {
        try await request(
            method: "GET",
            path: AutonomyControlPath.defaults,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    public func updateAutonomyDefaults(
        _ defaults: GlobalAutonomyDefaults,
        timeout: TimeInterval = 5
    ) async throws -> GlobalAutonomyDefaults {
        try await request(
            method: "PUT",
            path: AutonomyControlPath.defaults,
            body: defaults.normalized(),
            timeout: timeout
        )
    }

    public func fetchSessionAutonomyPolicy(
        sessionId: String,
        timeout: TimeInterval = 5
    ) async throws -> SessionAutonomyPolicyResponse {
        let path = try AutonomyControlPath.sessionPolicy(sessionId: sessionId)
        return try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    public func updateSessionAutonomyPolicy(
        _ policy: SessionAutonomyPolicy,
        timeout: TimeInterval = 5
    ) async throws -> SessionAutonomyPolicyResponse {
        let path = try AutonomyControlPath.sessionPolicy(sessionId: policy.sessionId)
        return try await request(
            method: "PUT",
            path: path,
            body: policy,
            timeout: timeout
        )
    }

    public func deleteSessionAutonomyPolicy(
        sessionId: String,
        timeout: TimeInterval = 5
    ) async throws -> SessionAutonomyDeleteResponse {
        let path = try AutonomyControlPath.sessionPolicy(sessionId: sessionId)
        return try await request(
            method: "DELETE",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    public func listResumeTasks(
        sessionId: String? = nil,
        status: TaskResumeStatus? = nil,
        activeOnly: Bool = false,
        timeout: TimeInterval = 5
    ) async throws -> [ScheduledResumeTask] {
        let path = AutonomyControlPath.tasks(sessionId: sessionId, status: status, activeOnly: activeOnly)
        let res: ResumeTasksListResponse = try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
        return res.tasks
    }

    public func recordQuotaExhausted(
        _ report: QuotaExhaustedReportRequest,
        timeout: TimeInterval = 5
    ) async throws -> ResumeTaskActionResponse {
        try await request(
            method: "POST",
            path: AutonomyControlPath.tasksBase,
            body: report,
            timeout: timeout
        )
    }

    public func triggerResumeTaskNow(
        id: String,
        timeout: TimeInterval = 5
    ) async throws -> ResumeTaskActionResponse {
        let path = try AutonomyControlPath.taskAction(id: id, action: "trigger")
        return try await request(
            method: "POST",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    public func switchResumeTaskEngineNow(
        id: String,
        targetEngine: String,
        timeout: TimeInterval = 5
    ) async throws -> ResumeTaskActionResponse {
        let path = try AutonomyControlPath.taskAction(id: id, action: "switch-engine")
        return try await request(
            method: "POST",
            path: path,
            body: ResumeSwitchEngineRequest(targetEngine: targetEngine),
            timeout: timeout
        )
    }

    public func cancelResumeTask(
        id: String,
        timeout: TimeInterval = 5
    ) async throws -> ScheduledResumeTask {
        let path = try AutonomyControlPath.taskAction(id: id, action: "cancel")
        let res: ResumeTaskActionResponse = try await request(
            method: "POST",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
        return res.task
    }

    public func completeResumeTask(
        id: String,
        summary: TaskCompletionSummary,
        timeout: TimeInterval = 5
    ) async throws -> ScheduledResumeTask {
        let path = try AutonomyControlPath.taskAction(id: id, action: "complete")
        let res: ResumeTaskActionResponse = try await request(
            method: "POST",
            path: path,
            body: summary,
            timeout: timeout
        )
        return res.task
    }
}
#endif
