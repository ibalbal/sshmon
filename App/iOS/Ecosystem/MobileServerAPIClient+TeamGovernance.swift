import Foundation
import SSHMonCore
import SSHMonShared

/// Typed error taxonomy for M5 team governance, audit chain, multi-region relay,
/// connector status, and collaborative share policy REST endpoints.
public enum TeamGovernanceAPIError: Error, LocalizedError, Equatable, Sendable {
    case invalidPathID
    case invalidQueryFilter
    case tierCApprovalForbidden
    case teamLicenseRequired(String?)
    case endpointNotSupported
    case resourceNotFound(String)
    case shareRevokedOrExpired(String?)
    case unauthorized
    case forbidden(String?)
    case badRequest(String?)
    case serverError(Int, String?)

    public var errorDescription: String? {
        switch self {
        case .invalidPathID:
            return String(localized: "无效的资源标识，已拒绝发送请求。")
        case .invalidQueryFilter:
            return String(localized: "筛选条件包含非法字符或超出长度上限（64 字节）。")
        case .tierCApprovalForbidden:
            return String(localized: "Tier C 高危审批不可开放给共享会话（安全锁定 N8）。")
        case .teamLicenseRequired(let detail):
            return detail ?? String(localized: "该团队功能需要有效的 Team 或 Enterprise 许可证（HTTP 402）。")
        case .endpointNotSupported:
            return String(localized: "当前服务端尚未支持 M5 团队治理接口（HTTP 404），请升级服务端。")
        case .resourceNotFound(let detail):
            return detail.isEmpty ? String(localized: "请求的团队或共享资源不存在或已失效（HTTP 404）。") : detail
        case .shareRevokedOrExpired(let detail):
            return detail ?? String(localized: "该共享会话已撤销或过期（HTTP 410），已自动锁定为不可操作。")
        case .unauthorized:
            return String(localized: "登录凭证已过期，请重新登录。")
        case .forbidden(let detail):
            return detail ?? String(localized: "当前团队角色权限不足，无法执行该操作。")
        case .badRequest(let detail):
            return detail ?? String(localized: "请求参数无效，请检查后重试。")
        case .serverError(let code, let detail):
            return detail ?? String(localized: "服务端请求失败（HTTP \(code)）。")
        }
    }

    /// Maps an HTTP response status code to a typed `TeamGovernanceAPIError`, returning `nil` for `2xx`.
    public static func fromHTTPResponse(
        statusCode: Int,
        serverErrorMessage: String? = nil
    ) -> TeamGovernanceAPIError? {
        if (200..<300).contains(statusCode) { return nil }
        let cleaned = serverErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (cleaned?.isEmpty == false) ? cleaned : nil
        switch statusCode {
        case 400: return .badRequest(message)
        case 401: return .unauthorized
        case 402: return .teamLicenseRequired(message)
        case 403: return .forbidden(message)
        case 404:
            if let message { return .resourceNotFound(message) }
            return .endpointNotSupported
        case 410: return .shareRevokedOrExpired(message)
        default: return .serverError(statusCode, message)
        }
    }

    public static func friendlyMessage(for error: any Error) -> String {
        if let govErr = error as? TeamGovernanceAPIError, let desc = govErr.errorDescription {
            return desc
        }
        return MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
    }
}

/// Wire body for `PUT /api/v1/shares/{id}/collab` matching Go `decodeStrictJSONBody` exactly.
private struct UpdateShareCollabWireRequest: Encodable, Sendable {
    let mode: String
    let allowApprovalTierA: Bool
    let allowApprovalTierB: Bool
    let allowApprovalTierC: Bool
    let teamId: String?
}

public extension MobileServerAPIClient {
    private static let rfc3986HexDigits = Array("0123456789ABCDEF".utf8)
    static let defaultTeamAuditLimit = 50
    static let maxTeamAuditLimit = 200
    static let maxTeamResourceIDBytes = 64
    static let maxTranscriptSessionIDBytes = 128

    /// Validates a single resource identifier and strictly percent-encodes every byte outside
    /// RFC 3986 unreserved characters (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`).
    /// Rejects empty, whitespace-padded, oversized, traversal (`..`), slash, backslash, and control scalars.
    static func encodeEcosystemPathSegment(
        _ raw: String,
        maxBytes: Int = maxTeamResourceIDBytes
    ) throws -> String {
        guard !raw.isEmpty,
              raw.utf8.count <= maxBytes,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              !raw.contains(".."),
              !raw.contains("/"),
              !raw.contains("\\"),
              !containsForbiddenEcosystemControl(raw) else {
            throw TeamGovernanceAPIError.invalidPathID
        }
        return percentEncodeRFC3986Unreserved(raw)
    }

    /// Percent-encodes a query filter value using RFC 3986 unreserved characters after length & control checks.
    static func encodeEcosystemQueryValue(_ raw: String, maxBytes: Int = 64) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxBytes, !containsForbiddenEcosystemControl(trimmed) else {
            throw TeamGovernanceAPIError.invalidQueryFilter
        }
        return percentEncodeRFC3986Unreserved(trimmed)
    }

    /// Builds `GET /api/v1/teams/{id}/audit` path with strict RFC 3986 segment & query encoding.
    static func makeTeamAuditPath(
        teamId: String,
        action: String? = nil,
        actor: String? = nil,
        beforeSeq: Int64? = nil,
        limit: Int = defaultTeamAuditLimit
    ) throws -> String {
        let encodedTeamID = try encodeEcosystemPathSegment(teamId)
        var params: [String] = []
        if let action = action?.trimmingCharacters(in: .whitespacesAndNewlines), !action.isEmpty {
            params.append("action=\(try encodeEcosystemQueryValue(action))")
        }
        if let actor = actor?.trimmingCharacters(in: .whitespacesAndNewlines), !actor.isEmpty {
            params.append("actor=\(try encodeEcosystemQueryValue(actor))")
        }
        if let beforeSeq, beforeSeq > 0 {
            params.append("beforeSeq=\(beforeSeq)")
        }
        let clampedLimit = min(max(1, limit), maxTeamAuditLimit)
        params.append("limit=\(clampedLimit)")
        return "/api/v1/teams/\(encodedTeamID)/audit?\(params.joined(separator: "&"))"
    }

    // MARK: - M5 Team Governance, Audit Chain, Relays, Connectors & Collab Share APIs

    func fetchTeams(
        serverURL: String,
        accessToken: String
    ) async throws -> [TeamSummary] {
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/teams"
        )
        return try JSONDecoder().decode(TeamsResponse.self, from: data).teams
    }

    func fetchTeamMembers(
        serverURL: String,
        accessToken: String,
        teamId: String
    ) async throws -> [TeamMemberRecord] {
        let encodedID = try Self.encodeEcosystemPathSegment(teamId)
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/teams/\(encodedID)/members"
        )
        return try JSONDecoder().decode(TeamMembersResponse.self, from: data).members
    }

    func fetchTeamAudit(
        serverURL: String,
        accessToken: String,
        teamId: String,
        action: String? = nil,
        actor: String? = nil,
        beforeSeq: Int64? = nil,
        limit: Int = defaultTeamAuditLimit
    ) async throws -> TeamAuditResponse {
        let path = try Self.makeTeamAuditPath(
            teamId: teamId,
            action: action,
            actor: actor,
            beforeSeq: beforeSeq,
            limit: limit
        )
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: path
        )
        return try JSONDecoder().decode(TeamAuditResponse.self, from: data)
    }

    func verifyTeamAudit(
        serverURL: String,
        accessToken: String,
        teamId: String
    ) async throws -> AuditChainVerification {
        let encodedID = try Self.encodeEcosystemPathSegment(teamId)
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/teams/\(encodedID)/audit/verify"
        )
        return try JSONDecoder().decode(AuditChainVerification.self, from: data)
    }

    func fetchRecommendedRelays(
        serverURL: String,
        accessToken: String
    ) async throws -> [RelayRegionInfo] {
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/relays/recommended"
        )
        let decoded = try JSONDecoder().decode(RelayRegionsResponse.self, from: data).relays
        return RelayRegionInfo.sortRecommended(decoded)
    }

    func fetchTeamConnectors(
        serverURL: String,
        accessToken: String,
        teamId: String
    ) async throws -> [ConnectorStatus] {
        let encodedID = try Self.encodeEcosystemPathSegment(teamId)
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/teams/\(encodedID)/connectors"
        )
        return try JSONDecoder().decode(TeamConnectorsResponse.self, from: data).connectors
    }

    func fetchShareCollab(
        serverURL: String,
        accessToken: String,
        shareId: String
    ) async throws -> ShareCollabPolicy {
        let encodedID = try Self.encodeEcosystemPathSegment(shareId)
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: "/api/v1/shares/\(encodedID)/collab"
        )
        return try JSONDecoder().decode(ShareCollabPolicy.self, from: data)
    }

    /// Updates a collaborative share session policy via `PUT /api/v1/shares/{id}/collab`.
    /// Pre-flight rejects `policy.allowApprovalTierC == true` before touching the network (invariant N8).
    func updateShareCollab(
        serverURL: String,
        accessToken: String,
        shareId: String,
        policy: ShareCollabPolicy,
        teamId: String? = nil
    ) async throws -> ShareCollabPolicy {
        guard !policy.allowApprovalTierC else {
            throw TeamGovernanceAPIError.tierCApprovalForbidden
        }
        let encodedID = try Self.encodeEcosystemPathSegment(shareId)
        var candidate = policy
        if candidate.shareId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidate.shareId = shareId
        }
        let validated: ShareCollabPolicy
        do {
            validated = try candidate.validated()
        } catch ShareCollabPolicyError.tierCApprovalForbidden {
            throw TeamGovernanceAPIError.tierCApprovalForbidden
        } catch {
            throw TeamGovernanceAPIError.invalidPathID
        }
        var cleanTeamID: String?
        if let rawTeam = teamId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTeam.isEmpty {
            _ = try Self.encodeEcosystemPathSegment(rawTeam)
            cleanTeamID = rawTeam
        }
        let wire = UpdateShareCollabWireRequest(
            mode: validated.mode.rawValue,
            allowApprovalTierA: validated.effectiveAllowsTierA,
            allowApprovalTierB: validated.effectiveAllowsTierB,
            allowApprovalTierC: false,
            teamId: cleanTeamID
        )
        let body = try JSONEncoder().encode(wire)
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "PUT",
            path: "/api/v1/shares/\(encodedID)/collab",
            body: body
        )
        return try JSONDecoder().decode(ShareCollabPolicy.self, from: data)
    }

    /// Fetches a read-only sanitized structured transcript when backed by a relay/server endpoint.
    func fetchSessionTranscript(
        serverURL: String,
        accessToken: String,
        sessionId: String,
        sinceSeq: Int64 = 0,
        limit: Int = 100
    ) async throws -> StructuredTranscriptResponse {
        let encodedID = try Self.encodeEcosystemPathSegment(sessionId, maxBytes: Self.maxTranscriptSessionIDBytes)
        let boundedSince = max(0, sinceSeq)
        let boundedLimit = min(max(1, limit), 500)
        let path = "/api/v1/agent/sessions/\(encodedID)/transcript?sinceSeq=\(boundedSince)&limit=\(boundedLimit)"
        let data = try await sendTeamRequest(
            serverURL: serverURL,
            accessToken: accessToken,
            method: "GET",
            path: path
        )
        var decoded = try JSONDecoder().decode(StructuredTranscriptResponse.self, from: data)
        decoded.entries = decoded.entries.map { $0.sanitized() }
        return decoded
    }

    // MARK: - Private Helpers

    private func sendTeamRequest(
        serverURL: String,
        accessToken: String,
        method: String,
        path: String,
        body: Data? = nil
    ) async throws -> Data {
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: method,
            path: path,
            body: body
        )
        let serverErr = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let mapped = TeamGovernanceAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErr) {
            throw mapped
        }
        return data
    }

    private static func containsForbiddenEcosystemControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029
        }
    }

    private static func percentEncodeRFC3986Unreserved(_ value: String) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            let unreserved = (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            if unreserved {
                out.append(byte)
            } else {
                out.append(0x25)
                out.append(rfc3986HexDigits[Int(byte >> 4)])
                out.append(rfc3986HexDigits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
