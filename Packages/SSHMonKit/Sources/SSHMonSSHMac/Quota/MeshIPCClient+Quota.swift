#if os(macOS)
import CoreFoundation
import Foundation
import SSHMonCore

/// Validation errors thrown before sending a quota IPC request to `netd`.
public enum QuotaControlPathError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case invalidNodeID(String)
    case invalidJSONPayload
    case payloadTooLarge(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidNodeID:
            return "Node ID is empty, too long, or contains unsafe characters."
        case .invalidJSONPayload:
            return "Hook payload must be a valid JSON object containing only finite numbers."
        case .payloadTooLarge(let limit):
            return "Quota report payload exceeds the \(limit)-byte daemon limit."
        }
    }
}

/// Response returned by `GET /v1/agent/quotas`.
public struct AgentQuotasResponse: Codable, Equatable, Hashable, Sendable {
    public let quotas: [AgentQuotaSnapshot]
    public let updatedAtUnixMs: Int64

    public init(quotas: [AgentQuotaSnapshot], updatedAtUnixMs: Int64) {
        self.quotas = quotas
        self.updatedAtUnixMs = updatedAtUnixMs
    }
}

/// Response returned by `POST /v1/agent/quotas/report`.
public struct AgentQuotaReportResponse: Codable, Equatable, Hashable, Sendable {
    public let ok: Bool
    public let updated: Bool
    public let snapshot: AgentQuotaSnapshot?

    public init(ok: Bool, updated: Bool, snapshot: AgentQuotaSnapshot? = nil) {
        self.ok = ok
        self.updated = updated
        self.snapshot = snapshot
    }
}

/// Path builders & validators for daemon agent quota endpoints (`mesh/netd/quota_control.go`).
public enum QuotaControlPath: Sendable {
    public static let quotas = "/v1/agent/quotas"
    public static let report = "/v1/agent/quotas/report"
    public static let maxNodeIDBytes = 128
    public static let maxReportPayloadBytes = 60 * 1024

    public static func validateOptionalNodeID(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= maxNodeIDBytes,
              !trimmed.contains(".."),
              !trimmed.contains("/"),
              !trimmed.contains("\\") else {
            throw QuotaControlPathError.invalidNodeID(raw)
        }
        let bytes = Array(trimmed.utf8)
        guard let first = bytes.first, isASCIIAlphaNum(first) else {
            throw QuotaControlPathError.invalidNodeID(raw)
        }
        for b in bytes {
            if !(isASCIIAlphaNum(b) || b == 0x2E || b == 0x5F || b == 0x3A || b == 0x2D) {
                throw QuotaControlPathError.invalidNodeID(raw)
            }
        }
        return trimmed
    }

    public static func listQuotas(nodeID: String? = nil, refresh: Bool = false) throws -> String {
        var items: [URLQueryItem] = []
        if let validNodeID = try validateOptionalNodeID(nodeID) {
            items.append(URLQueryItem(name: "nodeId", value: validNodeID))
        }
        if refresh {
            items.append(URLQueryItem(name: "refresh", value: "1"))
        }
        return OrchestrationControlPath.makePath(quotas, queryItems: items)
    }

    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
}

private struct TerminalTextQuotaReportEnvelope: Encodable, Sendable {
    let format = "terminal_text"
    let agentKind: CanonicalAgentKind
    let nodeId: String?
    let text: String
}

private struct ClaudeHookQuotaReportEnvelope: Encodable, Sendable {
    let format = "claude_hook"
    let nodeId: String?
    let source: AgentQuotaSource
    let payload: RawJSONValue
}

private enum RawJSONValue: Encodable, Sendable {
    case object([String: RawJSONValue])
    case array([RawJSONValue])
    case string(String)
    case integer(Int64)
    case number(Double)
    case bool(Bool)
    case null

    init?(foundationObject: Any) {
        if foundationObject is NSNull {
            self = .null
        } else if let str = foundationObject as? String {
            self = .string(str)
        } else if let num = foundationObject as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                self = .bool(num.boolValue)
            } else if !CFNumberIsFloatType(num) {
                self = .integer(num.int64Value)
            } else {
                let d = num.doubleValue
                guard d.isFinite else { return nil }
                self = .number(d)
            }
        } else if let arr = foundationObject as? [Any] {
            var out: [RawJSONValue] = []
            out.reserveCapacity(arr.count)
            for item in arr {
                guard let converted = RawJSONValue(foundationObject: item) else { return nil }
                out.append(converted)
            }
            self = .array(out)
        } else if let dict = foundationObject as? [String: Any] {
            var out: [String: RawJSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = RawJSONValue(foundationObject: v) else { return nil }
                out[k] = converted
            }
            self = .object(out)
        } else {
            return nil
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .object(let dict):
            var container = encoder.singleValueContainer()
            try container.encode(dict)
        case .array(let arr):
            var container = encoder.singleValueContainer()
            try container.encode(arr)
        case .string(let str):
            var container = encoder.singleValueContainer()
            try container.encode(str)
        case .integer(let intVal):
            var container = encoder.singleValueContainer()
            try container.encode(intVal)
        case .number(let num):
            var container = encoder.singleValueContainer()
            try container.encode(num)
        case .bool(let flag):
            var container = encoder.singleValueContainer()
            try container.encode(flag)
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
    }
}

// MARK: - MeshIPCClient Dual-Window Quota Endpoints

public extension MeshIPCClient {
    /// Fetches cached dual-window agent quota snapshots from `netd` (`GET /v1/agent/quotas`).
    func fetchAgentQuotas(
        nodeID: String? = nil,
        refresh: Bool = false,
        timeout: TimeInterval = 10
    ) async throws -> AgentQuotasResponse {
        let path = try QuotaControlPath.listQuotas(nodeID: nodeID, refresh: refresh)
        return try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    /// Reports a canonical `AgentQuotaSnapshot` for non-destructive window merging (`POST /v1/agent/quotas/report`).
    func reportAgentQuota(
        _ snapshot: AgentQuotaSnapshot,
        timeout: TimeInterval = 10
    ) async throws -> AgentQuotaReportResponse {
        _ = try QuotaControlPath.validateOptionalNodeID(snapshot.nodeID)
        return try await request(
            method: "POST",
            path: QuotaControlPath.report,
            body: snapshot,
            timeout: timeout
        )
    }

    /// Reports a raw passive terminal snippet to `netd` for server-side parsing and window merge.
    func reportAgentQuota(
        terminalText: String,
        agentKind: CanonicalAgentKind,
        nodeID: String? = nil,
        timeout: TimeInterval = 10
    ) async throws -> AgentQuotaReportResponse {
        let cleanNode = try QuotaControlPath.validateOptionalNodeID(nodeID)
        let bounded = truncateTailUTF8(terminalText, maxBytes: QuotaControlPath.maxReportPayloadBytes)
        let body = TerminalTextQuotaReportEnvelope(
            agentKind: agentKind,
            nodeId: cleanNode,
            text: bounded
        )
        return try await request(
            method: "POST",
            path: QuotaControlPath.report,
            body: body,
            timeout: timeout
        )
    }

    /// Reports an official Claude Code hook or statusLine JSON payload (`POST /v1/agent/quotas/report`).
    func reportAgentQuota(
        claudeHookPayloadJSON: Data,
        nodeID: String? = nil,
        source: AgentQuotaSource = .officialHook,
        timeout: TimeInterval = 10
    ) async throws -> AgentQuotaReportResponse {
        let cleanNode = try QuotaControlPath.validateOptionalNodeID(nodeID)
        guard claudeHookPayloadJSON.count <= QuotaControlPath.maxReportPayloadBytes else {
            throw QuotaControlPathError.payloadTooLarge(QuotaControlPath.maxReportPayloadBytes)
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: claudeHookPayloadJSON)) as? [String: Any],
              let wrapped = RawJSONValue(foundationObject: obj) else {
            throw QuotaControlPathError.invalidJSONPayload
        }
        let body = ClaudeHookQuotaReportEnvelope(
            nodeId: cleanNode,
            source: source,
            payload: wrapped
        )
        return try await request(
            method: "POST",
            path: QuotaControlPath.report,
            body: body,
            timeout: timeout
        )
    }

    private func truncateTailUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        while start < utf8.endIndex && (utf8[start] & 0xC0) == 0x80 {
            start = utf8.index(after: start)
        }
        return String(decoding: utf8[start...], as: UTF8.self)
    }
}
#endif
