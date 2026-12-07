import Foundation
import SSHMonShared

/// Explicit outcome for `POST /api/v1/approvals/{id}/decide` so `409 Conflict` and `410 Gone`
/// are handled as already-resolved stale entries without leaving stuck cards in the inbox.
public enum CockpitDecisionHTTPResult: Equatable, Sendable {
    case accepted
    case conflictAlreadyResolved
    case goneExpired
    case rejected(statusCode: Int, message: String)
}

public struct MobileLiveActivityPushTokenRequest: Codable, Equatable, Sendable {
    public var deviceToken: String
    public var bundleId: String
    public var platform: String
    public var environment: String
    public var deviceName: String
    public var tokenKind: String
    public var activityId: String
}

public struct CockpitAutopilotDispatchRequest: Codable, Equatable, Sendable {
    public var goal: String
    public var targetNodeId: String?
    public var autoApprovalPreset: String
}

public extension MobileServerAPIClient {
    /// Fetches active pending approvals and recent redacted Agent events from `GET /api/v1/inbox/pending`.
    func fetchCockpitInboxPending(
        serverURL: String,
        accessToken: String
    ) async throws -> CockpitInboxPendingResponse {
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "GET",
            path: "/api/v1/inbox/pending"
        )
        let serverErrMsg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let httpErr = MobileAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErrMsg) {
            throw httpErr
        }
        return try JSONDecoder().decode(CockpitInboxPendingResponse.self, from: data)
    }

    static func sanitizeApprovalPathID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        let hasControl = trimmed.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        let forbidden: [Character] = ["/", "\\", "%", "?", "#", ";"]
        guard !hasControl,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains(".."),
              !trimmed.contains(where: { forbidden.contains($0) }) else {
            return nil
        }
        var pathSegAllowed = CharacterSet.urlPathAllowed
        pathSegAllowed.remove(charactersIn: "/\\?#;%")
        return trimmed.addingPercentEncoding(withAllowedCharacters: pathSegAllowed)
    }

    /// Posts an Ed25519-signed approval decision to `POST /api/v1/approvals/{id}/decide`.
    func decideApproval(
        serverURL: String,
        accessToken: String,
        approvalID: String,
        payload: SignedApprovalDecisionPayload
    ) async throws -> CockpitDecisionHTTPResult {
        guard let encodedID = Self.sanitizeApprovalPathID(approvalID) else {
            return .rejected(statusCode: 400, message: "无效的审批 ID。")
        }
        let body = try JSONEncoder().encode(payload)
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "POST",
            path: "/api/v1/approvals/\(encodedID)/decide",
            body: body
        )
        let serverErr = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch http.statusCode {
        case 200..<300:
            return .accepted
        case 409:
            return .conflictAlreadyResolved
        case 410:
            return .goneExpired
        case 401:
            if let serverErr, !serverErr.isEmpty {
                return .rejected(statusCode: 401, message: serverErr)
            }
            throw MobileAPIError.unauthorized
        default:
            let msg = (serverErr?.isEmpty == false ? serverErr : nil)
                ?? "审批提交失败（HTTP \(http.statusCode)）。"
            return .rejected(statusCode: http.statusCode, message: msg)
        }
    }

    /// Dispatches a one-sentence Autopilot goal via `POST /api/v1/autopilot/runs`.
    func dispatchAutopilotRun(
        serverURL: String,
        accessToken: String,
        goal: String,
        targetNodeID: String? = nil,
        preset: CockpitAutoApprovalPreset = .balanced
    ) async throws -> CockpitAutopilotSummary? {
        let req = CockpitAutopilotDispatchRequest(
            goal: goal,
            targetNodeId: targetNodeID,
            autoApprovalPreset: preset.rawValue
        )
        let body = try JSONEncoder().encode(req)
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "POST",
            path: "/api/v1/autopilot/runs",
            body: body
        )
        let serverErrMsg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let httpErr = MobileAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErrMsg) {
            throw httpErr
        }
        return try? JSONDecoder().decode(CockpitAutopilotSummary.self, from: data)
    }

    /// Uploads an ActivityKit Live Activity remote update push token (never logs raw tokens).
    func registerLiveActivityPushToken(
        serverURL: String,
        accessToken: String,
        activityID: String,
        tokenHex: String,
        bundleID: String,
        environment: String,
        deviceName: String
    ) async throws {
        let payload = MobileLiveActivityPushTokenRequest(
            deviceToken: tokenHex,
            bundleId: bundleID,
            platform: "ios",
            environment: environment,
            deviceName: deviceName,
            tokenKind: "live_activity_update",
            activityId: activityID
        )
        let body = try JSONEncoder().encode(payload)
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "POST",
            path: "/api/v1/devices/push-token",
            body: body
        )
        let serverErrMsg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let httpErr = MobileAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErrMsg) {
            throw httpErr
        }
    }
}
