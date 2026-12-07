import Foundation

/// Validation errors thrown when constructing a canonical Ed25519 signing payload for a decision gate.
public enum DecisionGateSigningError: Error, Equatable, Hashable, Sendable {
    case emptyField(String)
    case whitespacePaddedField(String)
    case forbiddenControlCharacter(String)
    case negativeTimestamp(Int64)
}

/// Resolution state of a human-in-the-loop `DecisionGateRecord`.
public enum DecisionGateStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending = "pending"
    case approved = "approved"
    case rejected = "rejected"
    case expired = "expired"

    public var isTerminal: Bool { self != .pending }
}

/// Human-in-the-loop decision gate pausing a DAG node until approved, rejected, or expired.
public struct DecisionGateRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let canonicalSigningPrefix = "airtty-gate-v1:"
    public static let defaultTimeoutSec: Int64 = 1_800

    public var id: String
    public var runId: String
    public var nodeId: String?
    public var question: String
    public var contextRedacted: String
    public var options: [String]
    public var nonce: String
    public var status: DecisionGateStatus
    public var selectedOption: String?
    public var reason: String?
    public var timeoutSec: Int64
    public var createdAtUnixMs: Int64
    public var expiresAtUnixMs: Int64
    public var decidedAtUnixMs: Int64?
    public var actorDeviceId: String?
    public var decisionSignature: String?

    public init(
        id: String, runId: String, nodeId: String? = nil, question: String,
        contextRedacted: String = "", options: [String] = [], nonce: String,
        status: DecisionGateStatus = .pending, selectedOption: String? = nil,
        reason: String? = nil, timeoutSec: Int64 = DecisionGateRecord.defaultTimeoutSec,
        createdAtUnixMs: Int64, expiresAtUnixMs: Int64, decidedAtUnixMs: Int64? = nil,
        actorDeviceId: String? = nil, decisionSignature: String? = nil
    ) {
        self.id = id; self.runId = runId; self.nodeId = nodeId; self.question = question
        self.contextRedacted = contextRedacted; self.options = options; self.nonce = nonce
        self.status = status; self.selectedOption = selectedOption; self.reason = reason
        self.timeoutSec = max(0, timeoutSec); self.createdAtUnixMs = createdAtUnixMs
        self.expiresAtUnixMs = expiresAtUnixMs; self.decidedAtUnixMs = decidedAtUnixMs
        self.actorDeviceId = actorDeviceId; self.decisionSignature = decisionSignature
    }

    /// Canonical UTF-8 payload signed with Ed25519 (unpadded base64url, matches Go server byte-for-byte):
    /// `"airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>"`
    /// Rejects empty/whitespace-padded `id` or `nonce`, negative timestamps, and any control/line-break
    /// scalars in `id`, `selectedOption`, or `nonce` to prevent newline framing collisions.
    public static func canonicalSigningPayload(
        id: String,
        allow: Bool,
        selectedOption: String = "",
        nonce: String,
        timestampUnixMs: Int64
    ) throws -> String {
        try validateRequiredSigningToken(id, field: "id")
        try validateControlScalars(selectedOption, field: "selectedOption")
        try validateRequiredSigningToken(nonce, field: "nonce")
        guard timestampUnixMs >= 0 else {
            throw DecisionGateSigningError.negativeTimestamp(timestampUnixMs)
        }
        return "\(canonicalSigningPrefix)\n\(id)\n\(allow ? "true" : "false")\n\(selectedOption)\n\(nonce)\n\(timestampUnixMs)"
    }

    public func canonicalSigningPayload(
        allow: Bool,
        selectedOption: String = "",
        timestampUnixMs: Int64
    ) throws -> String {
        try Self.canonicalSigningPayload(
            id: id, allow: allow, selectedOption: selectedOption,
            nonce: nonce, timestampUnixMs: timestampUnixMs
        )
    }

    public func canonicalSigningData(
        allow: Bool,
        selectedOption: String = "",
        timestampUnixMs: Int64
    ) throws -> Data {
        Data(try canonicalSigningPayload(allow: allow, selectedOption: selectedOption, timestampUnixMs: timestampUnixMs).utf8)
    }

    private static func validateRequiredSigningToken(_ value: String, field: String) throws {
        try validateControlScalars(value, field: field)
        guard !value.isEmpty else {
            throw DecisionGateSigningError.emptyField(field)
        }
        guard value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw DecisionGateSigningError.whitespacePaddedField(field)
        }
    }

    private static func validateControlScalars(_ value: String, field: String) throws {
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 {
                throw DecisionGateSigningError.forbiddenControlCharacter(field)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, runId, nodeId, question, contextRedacted, options, nonce, status
        case selectedOption, reason, timeoutSec, createdAtUnixMs, expiresAtUnixMs
        case decidedAtUnixMs, actorDeviceId, decisionSignature
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        runId = try c.decode(String.self, forKey: .runId)
        let rawNode = try c.decodeIfPresent(String.self, forKey: .nodeId)
        nodeId = (rawNode?.isEmpty == false) ? rawNode : nil
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        contextRedacted = try c.decodeIfPresent(String.self, forKey: .contextRedacted) ?? ""
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        nonce = try c.decodeIfPresent(String.self, forKey: .nonce) ?? ""
        status = try c.decodeIfPresent(DecisionGateStatus.self, forKey: .status) ?? .pending
        selectedOption = try c.decodeIfPresent(String.self, forKey: .selectedOption)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        timeoutSec = max(0, try c.decodeIfPresent(Int64.self, forKey: .timeoutSec) ?? Self.defaultTimeoutSec)
        createdAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? 0
        expiresAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .expiresAtUnixMs) ?? 0
        decidedAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .decidedAtUnixMs)
        actorDeviceId = try c.decodeIfPresent(String.self, forKey: .actorDeviceId)
        decisionSignature = try c.decodeIfPresent(String.self, forKey: .decisionSignature)
    }
}
