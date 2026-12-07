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

/// Pure client-side defense-in-depth sanitizer for structured transcript display text.
/// Strips terminal escapes and control scalars, redacts obvious secret/token patterns,
/// and clamps UTF-8 output strictly on Unicode scalar boundaries (`<= 4096` bytes by default).
public enum StructuredTranscriptSanitizer {
    public static let maxUTF8Bytes = 4_096
    public static let redactedPlaceholder = "[REDACTED]"
    private static let maxScanInputBytes = 64 * 1_024

    private static let ansiOSC = try? NSRegularExpression(
        pattern: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#
    )
    private static let ansiCSI = try? NSRegularExpression(
        pattern: #"\x1b\[[0-9;?]*[ -/]*[@-~]"#
    )
    private static let pemBlock = try? NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let pemHeader = try? NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[^\s]*"#
    )
    private static let urlCreds = try? NSRegularExpression(
        pattern: #"\b([a-z][a-z0-9+.-]*://)([^\s/@]+)@"#,
        options: [.caseInsensitive]
    )
    private static let bearerAuth = try? NSRegularExpression(
        pattern: #"\b(bearer|basic)[ \t]+[A-Za-z0-9._~+/=-]{4,}"#,
        options: [.caseInsensitive]
    )
    private static let jwtToken = try? NSRegularExpression(
        pattern: #"\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b"#
    )
    private static let keyPrefix = try? NSRegularExpression(
        pattern: #"\b(?:sk-(?:proj-|live-|test-|ant-[A-Za-z0-9_-]+-)?[A-Za-z0-9_-]{10,}|(?:pk|rk)_(?:live|test)_[A-Za-z0-9_-]{10,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{16,}|glpat-[A-Za-z0-9_-]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,})\b"#
    )
    private static let kvSecret = try? NSRegularExpression(
        pattern: #"\b((?:[A-Za-z0-9_-]*[_-])?(?:password|passwd|pwd|secret[_-]?access[_-]?key|secret|token|api[_-]?key|access[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|private[_-]?key|auth[_-]?token|session[_-]?key|signing[_-]?key|signing[_-]?secret))([ \t]*[:=][ \t]*)("[^"\r\n]*"|'[^'\r\n]*'|[^\s;,&|)]+)"#,
        options: [.caseInsensitive]
    )

    /// Inspects raw Unicode scalars *before* stripping to detect disallowed control or bidi scalars.
    public static func containsForbiddenControlScalars(_ raw: String, allowNewlines: Bool = false) -> Bool {
        for scalar in raw.unicodeScalars {
            if isForbiddenControlScalar(scalar, allowNewlines: allowNewlines) {
                return true
            }
        }
        return false
    }

    /// Strips ANSI sequences and unsafe control scalars, redacts token patterns, and clamps to `maxBytes`.
    public static func sanitize(
        _ raw: String,
        preserveNewlines: Bool = false,
        maxBytes: Int = maxUTF8Bytes
    ) -> String {
        guard maxBytes > 0, !raw.isEmpty else { return "" }
        let bounded = clampUTF8(raw, maxBytes: max(maxScanInputBytes, maxBytes))
        let noANSI = stripANSI(bounded)
        let redacted = redactTokens(noANSI)
        let cleaned = stripControlScalars(redacted, preserveNewlines: preserveNewlines)
        return clampUTF8(cleaned, maxBytes: min(maxBytes, maxUTF8Bytes))
    }

    /// Clamps `raw` so its UTF-8 encoding is at most `maxBytes` bytes without splitting a Unicode scalar.
    public static func clampUTF8(_ raw: String, maxBytes: Int = maxUTF8Bytes) -> String {
        guard maxBytes > 0 else { return "" }
        if raw.utf8.count <= maxBytes { return raw }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(raw.unicodeScalars.count, maxBytes))
        var byteCount = 0
        for scalar in raw.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            out.append(scalar)
            byteCount += scalarBytes
        }
        return String(out)
    }

    /// Defense-in-depth credential and bearer-token redactor mirroring `mesh/proto` patterns.
    public static func redactTokens(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw
        s = replace(pemBlock, in: s, template: redactedPlaceholder)
        s = replace(pemHeader, in: s, template: redactedPlaceholder)
        s = replace(urlCreds, in: s, template: "$1\(redactedPlaceholder)@")
        s = replace(bearerAuth, in: s, template: "$1 \(redactedPlaceholder)")
        s = replace(jwtToken, in: s, template: redactedPlaceholder)
        s = replace(keyPrefix, in: s, template: redactedPlaceholder)
        s = replace(kvSecret, in: s, template: "$1$2\(redactedPlaceholder)")
        return s
    }

    private static func stripANSI(_ raw: String) -> String {
        var s = replace(ansiOSC, in: raw, template: "")
        s = replace(ansiCSI, in: s, template: "")
        return s
    }

    private static func stripControlScalars(_ raw: String, preserveNewlines: Bool) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(raw.unicodeScalars.count)
        var previousWasCR = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0D { // CR -> LF (when preserving) or single space
                if preserveNewlines {
                    out.append("\n")
                } else {
                    out.append(" ")
                }
                previousWasCR = true
                continue
            }
            if v == 0x0A { // LF
                if previousWasCR {
                    previousWasCR = false
                    continue
                }
                if preserveNewlines {
                    out.append("\n")
                } else {
                    out.append(" ")
                }
                continue
            }
            previousWasCR = false
            if v == 0x09 { // TAB -> space
                out.append(" ")
                continue
            }
            if v == 0x2028 || v == 0x2029 {
                if preserveNewlines { out.append("\n") }
                continue
            }
            if isForbiddenControlScalar(scalar, allowNewlines: preserveNewlines) {
                continue
            }
            out.append(scalar)
        }
        return String(out)
    }

    private static func isForbiddenControlScalar(_ scalar: Unicode.Scalar, allowNewlines: Bool) -> Bool {
        let v = scalar.value
        if v == 0x0A && allowNewlines { return false }
        if v < 0x20 || v == 0x7F { return true }
        if (0x80...0x9F).contains(v) { return true }
        if v == 0x2028 || v == 0x2029 { return true }
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
        return false
    }

    private static func replace(
        _ regex: NSRegularExpression?,
        in text: String,
        template: String
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
