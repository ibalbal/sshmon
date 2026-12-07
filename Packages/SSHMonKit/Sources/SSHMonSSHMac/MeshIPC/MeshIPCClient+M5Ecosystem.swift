#if os(macOS)
import Foundation
import SSHMonCore

/// Validation error thrown before dispatching an M5 local daemon IPC request.
public enum EcosystemControlPathError: Error, LocalizedError, Equatable, Hashable, Sendable {
    case invalidSessionID(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSessionID:
            return "Session ID is empty, malformed, or contains unsafe path traversal characters."
        }
    }
}

/// Encodes and validates local control-socket paths for M5 ecosystem endpoints (`mesh/netd/m5_control.go`).
/// Path segments use strict RFC 3986 unreserved percent-encoding and reject empty, slash,
/// backslash, control-character, and traversal (`..`) inputs fail-closed.
public enum EcosystemControlPath {
    public static let defaultTranscriptLimit = 100
    public static let maxTranscriptLimit = 500
    public static let maxSessionIDBytes = 128

    public static let agentTransports = "/v1/agent/transports"
    public static let sandboxBackends = "/v1/sandbox/backends"
    public static let sandboxPlan = "/v1/sandbox/plan"
    public static let sandboxInstances = "/v1/sandbox/instances"

    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    /// Validates a `sessionId` and percent-encodes every byte outside RFC 3986 unreserved
    /// (`A-Z`, `a-z`, `0-9`, `-`, `.`, `_`, `~`).
    public static func encodeSessionIDPathSegment(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              raw.utf8.count <= maxSessionIDBytes,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw != ".",
              raw != "..",
              !raw.contains(".."),
              !raw.contains("/"),
              !raw.contains("\\") else {
            throw EcosystemControlPathError.invalidSessionID(raw)
        }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 {
                throw EcosystemControlPathError.invalidSessionID(raw)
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

    public static func sessionTranscript(
        sessionId: String,
        sinceSeq: Int64 = 0,
        limit: Int = defaultTranscriptLimit
    ) throws -> String {
        let encodedID = try encodeSessionIDPathSegment(sessionId)
        let boundedSince = max(0, sinceSeq)
        let boundedLimit = min(max(1, limit), maxTranscriptLimit)
        return OrchestrationControlPath.makePath(
            "/v1/agent/sessions/\(encodedID)/transcript",
            queryItems: [
                URLQueryItem(name: "sinceSeq", value: String(boundedSince)),
                URLQueryItem(name: "limit", value: String(boundedLimit)),
            ]
        )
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

// MARK: - MeshIPCClient M5 Ecosystem Endpoints

public extension MeshIPCClient {
    func listAgentTransports(
        timeout: TimeInterval = 10
    ) async throws -> AgentTransportsResponse {
        try await request(
            method: "GET",
            path: EcosystemControlPath.agentTransports,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func fetchSessionTranscript(
        sessionId: String,
        sinceSeq: Int64 = 0,
        limit: Int = EcosystemControlPath.defaultTranscriptLimit,
        timeout: TimeInterval = 10
    ) async throws -> StructuredTranscriptResponse {
        let path = try EcosystemControlPath.sessionTranscript(
            sessionId: sessionId,
            sinceSeq: sinceSeq,
            limit: limit
        )
        return try await request(
            method: "GET",
            path: path,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func listSandboxBackends(
        timeout: TimeInterval = 10
    ) async throws -> SandboxBackendsResponse {
        try await request(
            method: "GET",
            path: EcosystemControlPath.sandboxBackends,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }

    func planSandbox(
        _ payload: SandboxPlanRequest,
        resolveSymlinks: Bool = true,
        timeout: TimeInterval = 15
    ) async throws -> SandboxPlanReport {
        let validated = try payload.validated(resolveSymlinks: resolveSymlinks)
        return try await request(
            method: "POST",
            path: EcosystemControlPath.sandboxPlan,
            body: validated,
            timeout: timeout
        )
    }

    func listSandboxInstances(
        timeout: TimeInterval = 10
    ) async throws -> SandboxInstancesResponse {
        try await request(
            method: "GET",
            path: EcosystemControlPath.sandboxInstances,
            body: Optional<EmptyBody>.none,
            timeout: timeout
        )
    }
}
#endif
