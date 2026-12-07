import Foundation

/// Vendor-neutral transport mode reported by `GET /v1/agent/transports` (AirTTY Agent Protocol v1).
/// Unknown wire values decode safely to `.unknown` so newer daemon catalogs stay forward-compatible.
public enum AgentTransportKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case ptyHook = "pty_hook"
    case acp = "acp"
    case codexAppServer = "codex_app_server"
    case claudeStreamJSON = "claude_stream_json"
    case unknown = "unknown"

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = Self(rawValue: raw) ?? .unknown
    }
}

/// Availability and capability descriptor for a single canonical agent transport adapter.
public struct AgentTransportCapability: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var adapterId: String
    public var transport: String
    public var command: [String]
    public var available: Bool
    public var readOnlyTimelineSupported: Bool
    public var blockingApprovalSupported: Bool
    public var notes: String

    public var id: String { "\(adapterId):\(transport)" }

    public var transportKind: AgentTransportKind {
        AgentTransportKind(rawValue: transport) ?? .unknown
    }

    public init(
        adapterId: String,
        transport: String,
        command: [String] = [],
        available: Bool = false,
        readOnlyTimelineSupported: Bool = false,
        blockingApprovalSupported: Bool = false,
        notes: String = ""
    ) {
        self.adapterId = adapterId
        self.transport = transport
        self.command = command
        self.available = available
        self.readOnlyTimelineSupported = readOnlyTimelineSupported
        self.blockingApprovalSupported = blockingApprovalSupported
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case adapterId, transport, command, available
        case readOnlyTimelineSupported, blockingApprovalSupported, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        adapterId = try c.decode(String.self, forKey: .adapterId)
        transport = try c.decodeIfPresent(String.self, forKey: .transport) ?? ""
        command = try c.decodeIfPresent([String].self, forKey: .command) ?? []
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        readOnlyTimelineSupported = try c.decodeIfPresent(Bool.self, forKey: .readOnlyTimelineSupported) ?? false
        blockingApprovalSupported = try c.decodeIfPresent(Bool.self, forKey: .blockingApprovalSupported) ?? false
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}

/// Wire response for `GET /v1/agent/transports`.
public struct AgentTransportsResponse: Codable, Equatable, Hashable, Sendable {
    public var protocolVersion: String
    public var defaultMode: String
    public var transports: [AgentTransportCapability]

    public init(
        protocolVersion: String = CanonicalAgentProtocolVersion.current,
        defaultMode: String = AgentTransportKind.ptyHook.rawValue,
        transports: [AgentTransportCapability] = []
    ) {
        self.protocolVersion = protocolVersion
        self.defaultMode = defaultMode
        self.transports = transports
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, defaultMode, transports
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decodeIfPresent(String.self, forKey: .protocolVersion) ?? CanonicalAgentProtocolVersion.current
        defaultMode = try c.decodeIfPresent(String.self, forKey: .defaultMode) ?? AgentTransportKind.ptyHook.rawValue
        transports = try c.decodeIfPresent([AgentTransportCapability].self, forKey: .transports) ?? []
    }
}

/// Canonical vendor-neutral timeline entry kinds in AirTTY Agent Protocol v1.
/// Unknown values fail decoding closed so raw vendor message types never leak upward.
public enum StructuredTranscriptKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case turnStart = "turn_start"
    case thoughtSummary = "thought_summary"
    case assistantText = "assistant_text"
    case toolCall = "tool_call"
    case toolResult = "tool_result"
    case approval = "approval"
    case turnStop = "turn_stop"
    case error = "error"
}

/// Single bounded, redacted structured transcript entry emitted by `netd` (`TranscriptRing`).
public struct StructuredTranscriptEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var seq: Int64
    public var sessionId: String
    public var nodeId: String
    public var adapterId: String
    public var kind: StructuredTranscriptKind
    public var title: String
    public var bodyRedacted: String
    public var toolName: String?
    public var status: String
    public var occurredAtUnixMs: Int64

    public var id: String { "\(sessionId)#\(seq)" }

    public init(
        seq: Int64,
        sessionId: String,
        nodeId: String = "",
        adapterId: String = "",
        kind: StructuredTranscriptKind,
        title: String = "",
        bodyRedacted: String = "",
        toolName: String? = nil,
        status: String = "",
        occurredAtUnixMs: Int64 = 0
    ) {
        self.seq = max(0, seq)
        self.sessionId = sessionId
        self.nodeId = nodeId
        self.adapterId = adapterId
        self.kind = kind
        self.title = title
        self.bodyRedacted = bodyRedacted
        let cleanTool = toolName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.toolName = (cleanTool?.isEmpty == false) ? cleanTool : nil
        self.status = status
        self.occurredAtUnixMs = occurredAtUnixMs
    }

    /// Returns a defense-in-depth copy whose display fields are redacted, stripped of unsafe
    /// control scalars, and clamped to `StructuredTranscriptSanitizer.maxUTF8Bytes`.
    public func sanitized() -> StructuredTranscriptEntry {
        StructuredTranscriptEntry(
            seq: seq,
            sessionId: sessionId,
            nodeId: nodeId,
            adapterId: adapterId,
            kind: kind,
            title: StructuredTranscriptSanitizer.sanitize(title, preserveNewlines: false),
            bodyRedacted: StructuredTranscriptSanitizer.sanitize(bodyRedacted, preserveNewlines: true),
            toolName: toolName.map { StructuredTranscriptSanitizer.sanitize($0, preserveNewlines: false, maxBytes: 256) },
            status: StructuredTranscriptSanitizer.sanitize(status, preserveNewlines: false, maxBytes: 64),
            occurredAtUnixMs: occurredAtUnixMs
        )
    }

    private enum CodingKeys: String, CodingKey {
        case seq, sessionId, nodeId, adapterId, kind, title
        case bodyRedacted, toolName, status, occurredAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = max(0, try c.decode(Int64.self, forKey: .seq))
        sessionId = try c.decode(String.self, forKey: .sessionId)
        nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? ""
        adapterId = try c.decodeIfPresent(String.self, forKey: .adapterId) ?? ""
        kind = try c.decode(StructuredTranscriptKind.self, forKey: .kind)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        bodyRedacted = try c.decodeIfPresent(String.self, forKey: .bodyRedacted) ?? ""
        let rawTool = try c.decodeIfPresent(String.self, forKey: .toolName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        toolName = (rawTool?.isEmpty == false) ? rawTool : nil
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        occurredAtUnixMs = try c.decodeIfPresent(Int64.self, forKey: .occurredAtUnixMs) ?? 0
    }
}

/// Wire response for `GET /v1/agent/sessions/{sessionId}/transcript`.
public struct StructuredTranscriptResponse: Codable, Equatable, Hashable, Sendable {
    public var sessionId: String
    public var transport: String
    public var nextSeq: Int64
    public var truncated: Bool
    public var entries: [StructuredTranscriptEntry]

    public init(
        sessionId: String,
        transport: String = AgentTransportKind.ptyHook.rawValue,
        nextSeq: Int64 = 0,
        truncated: Bool = false,
        entries: [StructuredTranscriptEntry] = []
    ) {
        self.sessionId = sessionId
        self.transport = transport
        self.nextSeq = max(0, nextSeq)
        self.truncated = truncated
        self.entries = entries
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, transport, nextSeq, truncated, entries
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        transport = try c.decodeIfPresent(String.self, forKey: .transport) ?? ""
        nextSeq = max(0, try c.decodeIfPresent(Int64.self, forKey: .nextSeq) ?? 0)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        entries = try c.decodeIfPresent([StructuredTranscriptEntry].self, forKey: .entries) ?? []
    }
}

