import Foundation

/// Which side of a diff hunk a review comment is anchored to.
public enum DiffCommentSide: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case old
    case new
}

/// Lifecycle state of a line-level diff review comment.
public enum DiffCommentStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case open
    case sentToAgent = "sent_to_agent"
    case resolved
}

/// A threaded reply attached to a `DiffReviewComment` (from the user or an agent).
public struct DiffReviewReply: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var author: String
    public var body: String
    public var createdAtUnixMs: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        author: String,
        body: String,
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.author = author
        self.body = body
        self.createdAtUnixMs = createdAtUnixMs
    }
}

/// A line-anchored review comment matching both `WorkspaceStore` v2 and `airtty-netd` JSON contracts.
public struct DiffReviewComment: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var workspaceId: String
    public var filePath: String
    public var side: DiffCommentSide
    public var startLine: Int
    public var endLine: Int
    public var anchorText: String
    public var body: String
    public var status: DiffCommentStatus
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64
    public var replies: [DiffReviewReply]

    public var lineAnchorLabel: String {
        let lo = min(startLine, endLine)
        let hi = max(startLine, endLine)
        let linePart = lo == hi ? "\(lo)" : "\(lo)-\(hi)"
        return "\(filePath):\(linePart)"
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        workspaceId: String,
        filePath: String,
        side: DiffCommentSide = .new,
        startLine: Int,
        endLine: Int? = nil,
        anchorText: String = "",
        body: String,
        status: DiffCommentStatus = .open,
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAtUnixMs: Int64? = nil,
        replies: [DiffReviewReply] = []
    ) {
        let clampedStart = max(0, startLine)
        let clampedEnd = max(clampedStart, endLine ?? clampedStart)
        self.id = id
        self.workspaceId = workspaceId
        self.filePath = filePath
        self.side = side
        self.startLine = clampedStart
        self.endLine = clampedEnd
        self.anchorText = anchorText
        self.body = body
        self.status = status
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs ?? createdAtUnixMs
        self.replies = replies
    }

    private enum CodingKeys: String, CodingKey {
        case id, workspaceId, filePath, side, startLine, endLine
        case anchorText, body, status, createdAtUnixMs, updatedAtUnixMs, replies
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        workspaceId = try c.decode(String.self, forKey: .workspaceId)
        filePath = try c.decode(String.self, forKey: .filePath)
        side = try c.decode(DiffCommentSide.self, forKey: .side)
        let decodedStart = max(0, try c.decode(Int.self, forKey: .startLine))
        let decodedEnd = try c.decodeIfPresent(Int.self, forKey: .endLine) ?? decodedStart
        startLine = decodedStart
        endLine = max(decodedStart, decodedEnd)
        anchorText = try c.decodeIfPresent(String.self, forKey: .anchorText) ?? ""
        body = try c.decode(String.self, forKey: .body)
        status = try c.decode(DiffCommentStatus.self, forKey: .status)
        createdAtUnixMs = try c.decode(Int64.self, forKey: .createdAtUnixMs)
        updatedAtUnixMs = try c.decode(Int64.self, forKey: .updatedAtUnixMs)
        replies = try c.decodeIfPresent([DiffReviewReply].self, forKey: .replies) ?? []
    }
}

/// Packs selected diff review comments into terminal-safe Markdown notes for agents.
/// Strips NUL bytes, C0/C1 control characters, bidi overrides, ANSI CSI/OSC/DCS escapes,
/// and bracketed-paste breakout sequences (`\u{1B}[201~` / `\u{9B}201~`).
public enum DiffAgentNoteFormatter {
    public static func formatNotes(
        _ comments: [DiffReviewComment],
        includeReplies: Bool = true,
        includeResolved: Bool = false,
        maxNotes: Int = 50
    ) -> String {
        let filtered = comments
            .filter { includeResolved ? true : $0.status == .open }
            .sorted { lhs, rhs in
                if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
                if lhs.startLine != rhs.startLine { return lhs.startLine < rhs.startLine }
                if lhs.endLine != rhs.endLine { return lhs.endLine < rhs.endLine }
                if lhs.createdAtUnixMs != rhs.createdAtUnixMs { return lhs.createdAtUnixMs < rhs.createdAtUnixMs }
                return lhs.id < rhs.id
            }
        guard !filtered.isEmpty, maxNotes > 0 else { return "" }

        let selected = filtered.prefix(maxNotes)
        var lines: [String] = []
        lines.reserveCapacity(selected.count * 3 + 2)
        lines.append("Please address these diff review notes:")

        for comment in selected {
            let safePath = sanitizeForTerminal(comment.filePath, allowNewlines: false)
                .replacingOccurrences(of: "`", with: "'")
            let lo = min(comment.startLine, comment.endLine)
            let hi = max(comment.startLine, comment.endLine)
            let rangePart = lo == hi ? "\(lo)" : "\(lo)-\(hi)"
            let sideTag = comment.side == .old ? " (old)" : ""
            let safeBody = sanitizeForTerminal(comment.body, allowNewlines: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let indentedBody = safeBody.replacingOccurrences(of: "\n", with: "\n  ")
            lines.append("- `\(safePath):\(rangePart)`\(sideTag): \(indentedBody)")

            let safeAnchor = sanitizeForTerminal(comment.anchorText, allowNewlines: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !safeAnchor.isEmpty {
                let preview = String(safeAnchor.prefix(160))
                lines.append("  > \(preview)")
            }

            if includeReplies && !comment.replies.isEmpty {
                for reply in comment.replies {
                    let safeAuthor = sanitizeForTerminal(reply.author, allowNewlines: false)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let safeReply = sanitizeForTerminal(reply.body, allowNewlines: true)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: "\n    ")
                    guard !safeReply.isEmpty else { continue }
                    let label = safeAuthor.isEmpty ? "reply" : safeAuthor
                    lines.append("  - [\(label)] \(safeReply)")
                }
            }
        }

        if filtered.count > maxNotes {
            lines.append("(\(filtered.count - maxNotes) additional note(s) omitted)")
        }
        return lines.joined(separator: "\n")
    }

    /// Removes ANSI CSI/OSC/DCS/ESC escape sequences, bracketed-paste breakouts,
    /// NUL bytes, unsafe control characters, and Unicode bidi override scalars.
    public static func sanitizeForTerminal(_ raw: String, allowNewlines: Bool = true) -> String {
        guard !raw.isEmpty else { return "" }
        let scalars = Array(raw.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        let n = scalars.count

        while i < n {
            let s = scalars[i]
            let v = s.value

            // 7-bit ESC sequence
            if v == 0x1B {
                i = skipEscapeSequence(scalars, from: i)
                continue
            }
            // 8-bit C1 CSI (0x9B)
            if v == 0x9B {
                i = skipCSIBody(scalars, from: i + 1)
                continue
            }
            // 8-bit C1 OSC (0x9D) / DCS (0x90) / SOS (0x98) / PM (0x9E) / APC (0x9F)
            if v == 0x9D || v == 0x90 || v == 0x98 || v == 0x9E || v == 0x9F {
                i = skipStringTerminatedBody(scalars, from: i + 1, allowBEL: v == 0x9D)
                continue
            }
            if v == 0x0D { // CR / CRLF
                if i + 1 < n && scalars[i + 1].value == 0x0A { i += 1 }
                if allowNewlines {
                    out.append(UnicodeScalar(0x0A)!)
                } else {
                    out.append(UnicodeScalar(0x20)!)
                }
                i += 1
                continue
            }
            if v == 0x0A || v == 0x2028 || v == 0x2029 {
                out.append(UnicodeScalar(allowNewlines ? 0x0A : 0x20)!)
                i += 1
                continue
            }
            if v == 0x09 {
                out.append(UnicodeScalar(0x20)!)
                i += 1
                continue
            }
            // Drop C0 controls (0x00...0x1F), DEL (0x7F), C1 controls (0x80...0x9F), bidi overrides.
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) {
                i += 1
                continue
            }
            out.append(s)
            i += 1
        }
        return String(out)
    }

    private static func skipEscapeSequence(_ scalars: [UnicodeScalar], from escIndex: Int) -> Int {
        let next = escIndex + 1
        guard next < scalars.count else { return next }
        let code = scalars[next].value
        switch code {
        case 0x5B: // '[' CSI (includes bracketed paste ESC[200~ / ESC[201~)
            return skipCSIBody(scalars, from: next + 1)
        case 0x5D: // ']' OSC
            return skipStringTerminatedBody(scalars, from: next + 1, allowBEL: true)
        case 0x50, 0x58, 0x5E, 0x5F: // DCS / SOS / PM / APC
            return skipStringTerminatedBody(scalars, from: next + 1, allowBEL: false)
        case 0x20...0x2F: // nF escape sequence
            var i = next + 1
            while i < scalars.count && (0x20...0x2F).contains(scalars[i].value) { i += 1 }
            return i < scalars.count ? i + 1 : i
        case 0x30...0x7E: // 2-byte ESC sequence
            return next + 1
        default:
            return next
        }
    }

    private static func skipCSIBody(_ scalars: [UnicodeScalar], from start: Int) -> Int {
        var i = start
        while i < scalars.count {
            let v = scalars[i].value
            if (0x40...0x7E).contains(v) { return i + 1 } // Final byte (`~`, `m`, `K`, etc.)
            if v == 0x1B || v < 0x20 || v > 0x7E { return i } // Malformed/unterminated
            i += 1
        }
        return i
    }

    private static func skipStringTerminatedBody(
        _ scalars: [UnicodeScalar],
        from start: Int,
        allowBEL: Bool
    ) -> Int {
        var i = start
        while i < scalars.count {
            let v = scalars[i].value
            if allowBEL && v == 0x07 { return i + 1 }
            if v == 0x9C { return i + 1 }
            if v == 0x1B && i + 1 < scalars.count && scalars[i + 1].value == 0x5C {
                return i + 2 // ST (`ESC \`)
            }
            i += 1
        }
        return i
    }
}
