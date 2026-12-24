import Foundation

/// Linear-time, ReDoS-free credential redactor and excerpt clamper for persisted Bot conversation items.
/// Preserves newlines and leading/trailing whitespace inside `redact(_:maxCharacters:)` so streaming
/// markdown deltas and indented code blocks concatenate cleanly.
public enum BotSecretRedactor: Sendable {
    public static let redactedPlaceholder = StructuredTranscriptSanitizer.redactedPlaceholder
    private static let chunkScanLimitBytes = StructuredTranscriptSanitizer.maxScanInputBytes

    private static let extraKeyPrefix = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])(?:xai-[A-Za-z0-9_-]{12,}|hf_[A-Za-z0-9]{16,}|npm_[A-Za-z0-9]{16,}|sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{8,})(?![A-Za-z0-9_-])"#
    )
    private static let authHeaderToken = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_-])(authorization[ \t]*:[ \t]*(?:token|apikey|api-key)[ \t]+)([^\s;,&|)'"]+)"#,
        options: [.caseInsensitive]
    )
    private static let chineseSecretKV = try? NSRegularExpression(
        pattern: #"(密码|密钥|令牌)([ \t]*[：:=][ \t]*)("[^"\r\n]*"|'[^'\r\n]*'|[^\s，。；;,|)]+)"#
    )

    /// Strips ANSI terminal escapes, masks API keys/tokens/Bearer credentials/PEM keys/passwords,
    /// and optionally clamps the result to `maxCharacters` characters.
    public static func redact(_ raw: String, maxCharacters: Int? = nil) -> String {
        guard !raw.isEmpty else { return "" }
        let noANSI = stripANSIPreservingWhitespace(raw)
        let redacted = redactInBoundedChunks(noANSI)
        guard let maxCharacters else { return redacted }
        return clampCharacters(redacted, limit: maxCharacters)
    }

    /// Trims and redacts an optional output excerpt, returning `nil` if empty and capping to `maxCharacters`.
    public static func redactExcerpt(
        _ raw: String?,
        maxCharacters: Int = WorkbenchBot.maxExcerptCharacters
    ) -> String? {
        guard let raw else { return nil }
        let cleaned = redact(raw)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return clampCharacters(trimmed, limit: maxCharacters)
    }

    /// Clamps `text` to at most `limit` `Character`s without splitting grapheme clusters.
    public static func clampCharacters(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        if limit == 1 { return "…" }
        return String(text.prefix(limit - 1)) + "…"
    }

    private static func redactInBoundedChunks(_ text: String) -> String {
        if text.utf8.count <= chunkScanLimitBytes {
            return applyRedactionPasses(text)
        }
        // Split on newline boundaries when text exceeds the 64 KiB single-pass scan window
        // so long multi-line conversations or CJK excerpts are redacted end-to-end.
        var output = ""
        output.reserveCapacity(text.count)
        var cursor = text.startIndex
        let utf8 = text.utf8
        while cursor < text.endIndex {
            let remaining = utf8.distance(from: cursor, to: text.endIndex)
            if remaining <= chunkScanLimitBytes {
                output.append(applyRedactionPasses(String(text[cursor...])))
                break
            }
            var splitIdx = utf8.index(cursor, offsetBy: chunkScanLimitBytes)
            while splitIdx > cursor && (utf8[splitIdx] & 0xC0) == 0x80 {
                splitIdx = utf8.index(before: splitIdx)
            }
            if let lastNewline = utf8[cursor..<splitIdx].lastIndex(of: 0x0A), lastNewline > cursor {
                splitIdx = utf8.index(after: lastNewline)
            }
            if splitIdx == cursor {
                splitIdx = text.index(after: cursor)
            }
            output.append(applyRedactionPasses(String(text[cursor..<splitIdx])))
            cursor = splitIdx
        }
        return output
    }

    private static func applyRedactionPasses(_ chunk: String) -> String {
        var result = StructuredTranscriptSanitizer.redactTokens(chunk)
        result = replace(extraKeyPrefix, in: result, template: redactedPlaceholder)
        result = replace(authHeaderToken, in: result, template: "$1\(redactedPlaceholder)")
        result = replace(chineseSecretKV, in: result, template: "$1$2\(redactedPlaceholder)")
        return result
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

    /// O(n) ANSI escape stripper that retains `\n` and `\t` intact for prose and code blocks.
    private static func stripANSIPreservingWhitespace(_ input: String) -> String {
        guard input.utf8.contains(0x1B) || input.utf8.contains(0x00) else { return input }
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x00 {
                i += 1
                continue
            }
            if b == 0x1B, i + 1 < bytes.count {
                let next = bytes[i + 1]
                if next == 0x5B { // CSI: ESC [ ... @-~
                    i += 2
                    while i < bytes.count && !(0x40...0x7E).contains(bytes[i]) { i += 1 }
                    if i < bytes.count { i += 1 }
                    continue
                }
                if next == 0x5D || next == 0x50 || next == 0x58 || next == 0x5E || next == 0x5F {
                    i += 2
                    while i < bytes.count {
                        if next == 0x5D && bytes[i] == 0x07 { i += 1; break }
                        if bytes[i] == 0x1B && i + 1 < bytes.count && bytes[i + 1] == 0x5C { i += 2; break }
                        i += 1
                    }
                    continue
                }
                if (0x20...0x7E).contains(next) {
                    i += 2
                    continue
                }
            }
            out.append(b)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Semantic role of one entry inside a `WorkbenchBot`'s unified `对话` (Conversation) stream.
public enum WorkbenchBotMessageRole: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case user
    case assistant
    case subtask
    case approval
    case quota
    case system
}

/// Persistent conversation message or synced child-terminal execution card inside a `WorkbenchBot`.
public struct WorkbenchBotMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var role: WorkbenchBotMessageRole
    public var title: String?
    public var text: String
    public var nodeID: UUID?
    /// The tab the message is about. Tab-level: it survives pane replacement.
    public var sessionID: TerminalTabID?
    public var engine: String?
    public var status: WorkbenchBotStepStatus
    public var toolName: String?
    public var command: String?
    public var exitCode: Int?
    public var outputExcerpt: String?
    public var cliSessionRef: String?
    public var isManualTerminalSync: Bool
    public var isStreaming: Bool
    public var createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64

    public init(
        id: UUID = UUID(),
        role: WorkbenchBotMessageRole,
        title: String? = nil,
        text: String = "",
        nodeID: UUID? = nil,
        sessionID: TerminalTabID? = nil,
        engine: String? = nil,
        status: WorkbenchBotStepStatus = .completed,
        toolName: String? = nil,
        command: String? = nil,
        exitCode: Int? = nil,
        outputExcerpt: String? = nil,
        cliSessionRef: String? = nil,
        isManualTerminalSync: Bool = false,
        isStreaming: Bool = false,
        createdAtUnixMs: Int64 = WorkbenchBot.nowUnixMs(),
        updatedAtUnixMs: Int64? = nil
    ) {
        self.id = id
        self.role = role
        self.title = Self.cleanOptional(title)
        self.text = text
        self.nodeID = nodeID
        self.sessionID = sessionID
        self.engine = engine.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : WorkbenchBot.normalizedEngine(trimmed)
        }
        self.status = status
        self.toolName = Self.cleanOptional(toolName)
        self.command = Self.cleanOptional(command)
        self.exitCode = exitCode
        self.outputExcerpt = BotSecretRedactor.redactExcerpt(outputExcerpt)
        self.cliSessionRef = Self.cleanOptional(cliSessionRef)
        self.isManualTerminalSync = isManualTerminalSync
        self.isStreaming = isStreaming
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs ?? createdAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, title, text, nodeID, sessionID, engine, status
        case toolName, command, exitCode, outputExcerpt, cliSessionRef
        case isManualTerminalSync, isStreaming, createdAtUnixMs, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let created = try c.decodeIfPresent(Int64.self, forKey: .createdAtUnixMs) ?? WorkbenchBot.nowUnixMs()
        self.init(
            id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            role: try c.decode(WorkbenchBotMessageRole.self, forKey: .role),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
            nodeID: try c.decodeIfPresent(UUID.self, forKey: .nodeID),
            sessionID: try c.decodeIfPresent(TerminalTabID.self, forKey: .sessionID),
            engine: try c.decodeIfPresent(String.self, forKey: .engine),
            status: try c.decodeIfPresent(WorkbenchBotStepStatus.self, forKey: .status) ?? .completed,
            toolName: try c.decodeIfPresent(String.self, forKey: .toolName),
            command: try c.decodeIfPresent(String.self, forKey: .command),
            exitCode: try c.decodeIfPresent(Int.self, forKey: .exitCode),
            outputExcerpt: try c.decodeIfPresent(String.self, forKey: .outputExcerpt),
            cliSessionRef: try c.decodeIfPresent(String.self, forKey: .cliSessionRef),
            isManualTerminalSync: try c.decodeIfPresent(Bool.self, forKey: .isManualTerminalSync) ?? false,
            isStreaming: try c.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false,
            createdAtUnixMs: created,
            updatedAtUnixMs: try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? created
        )
    }

    /// Returns a copy with all free-text fields scrubbed for credentials and `outputExcerpt` bounded.
    public func redacted(
        maxExcerptCharacters: Int = WorkbenchBot.maxExcerptCharacters
    ) -> WorkbenchBotMessage {
        var copy = self
        copy.title = title.flatMap { Self.cleanOptional(BotSecretRedactor.redact($0)) }
        copy.text = BotSecretRedactor.redact(text)
        copy.toolName = Self.cleanOptional(toolName)
        copy.command = command.flatMap { Self.cleanOptional(BotSecretRedactor.redact($0)) }
        copy.outputExcerpt = BotSecretRedactor.redactExcerpt(
            outputExcerpt,
            maxCharacters: maxExcerptCharacters
        )
        copy.cliSessionRef = Self.cleanOptional(cliSessionRef)
        return copy
    }

    private static func cleanOptional(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Persistent metadata linking one Bot-owned child Metal PTY terminal session back to its parent Bot.
public struct WorkbenchBotTerminalLink: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: TerminalTabID { sessionID }

    /// The Bot-owned tab.
    public var sessionID: TerminalTabID
    public var nodeID: UUID
    public var engine: String
    public var label: String
    public var isPrimary: Bool
    public var workingDirectory: String
    public var cliSessionRef: String?
    public var isInteractiveCLI: Bool
    public var status: WorkbenchBotStepStatus
    public var lastSummary: String?
    public var updatedAtUnixMs: Int64

    public init(
        sessionID: TerminalTabID,
        nodeID: UUID,
        engine: String = "auto",
        label: String = "",
        isPrimary: Bool = false,
        workingDirectory: String = "~",
        cliSessionRef: String? = nil,
        isInteractiveCLI: Bool = true,
        status: WorkbenchBotStepStatus = .pending,
        lastSummary: String? = nil,
        updatedAtUnixMs: Int64 = WorkbenchBot.nowUnixMs()
    ) {
        self.sessionID = sessionID
        self.nodeID = nodeID
        self.engine = WorkbenchBot.normalizedEngine(engine)
        self.label = BotSecretRedactor.redact(label.trimmingCharacters(in: .whitespacesAndNewlines))
        self.isPrimary = isPrimary
        let trimmedDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        self.workingDirectory = trimmedDir.isEmpty ? "~" : trimmedDir
        let trimmedRef = cliSessionRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.cliSessionRef = (trimmedRef?.isEmpty == false) ? trimmedRef : nil
        self.isInteractiveCLI = isInteractiveCLI
        self.status = status
        self.lastSummary = BotSecretRedactor.redactExcerpt(
            lastSummary,
            maxCharacters: WorkbenchBot.maxExcerptCharacters
        )
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, nodeID, engine, label, isPrimary, workingDirectory
        case cliSessionRef, isInteractiveCLI, status, lastSummary, updatedAtUnixMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionID: try c.decode(TerminalTabID.self, forKey: .sessionID),
            nodeID: try c.decodeIfPresent(UUID.self, forKey: .nodeID) ?? WorkbenchBot.defaultLocalNodeID,
            engine: try c.decodeIfPresent(String.self, forKey: .engine) ?? "auto",
            label: try c.decodeIfPresent(String.self, forKey: .label) ?? "",
            isPrimary: try c.decodeIfPresent(Bool.self, forKey: .isPrimary) ?? false,
            workingDirectory: try c.decodeIfPresent(String.self, forKey: .workingDirectory) ?? "~",
            cliSessionRef: try c.decodeIfPresent(String.self, forKey: .cliSessionRef),
            isInteractiveCLI: try c.decodeIfPresent(Bool.self, forKey: .isInteractiveCLI) ?? true,
            status: try c.decodeIfPresent(WorkbenchBotStepStatus.self, forKey: .status) ?? .pending,
            lastSummary: try c.decodeIfPresent(String.self, forKey: .lastSummary),
            updatedAtUnixMs: try c.decodeIfPresent(Int64.self, forKey: .updatedAtUnixMs) ?? WorkbenchBot.nowUnixMs()
        )
    }
}

// MARK: - WorkbenchBot Conversation & Terminal Link Mutations

extension WorkbenchBot {
    /// Redacts secrets, clamps `outputExcerpt`, appends `message`, and enforces `maxPersistedMessages`.
    public mutating func appendMessage(_ message: WorkbenchBotMessage) {
        let sanitized = message.redacted(maxExcerptCharacters: Self.maxExcerptCharacters)
        messages.append(sanitized)
        if messages.count > Self.maxPersistedMessages {
            messages.removeFirst(messages.count - Self.maxPersistedMessages)
        }
        updatedAtUnixMs = max(updatedAtUnixMs, sanitized.updatedAtUnixMs)
    }

    /// Safely mutates a message in place (e.g. streaming deltas/status), re-applying secret redaction and clamping.
    @discardableResult
    public mutating func updateMessage(
        id: UUID,
        _ mutate: (inout WorkbenchBotMessage) -> Void
    ) -> Bool {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return false }
        var updated = messages[index]
        mutate(&updated)
        updated = updated.redacted(maxExcerptCharacters: Self.maxExcerptCharacters)
        messages[index] = updated
        updatedAtUnixMs = max(updatedAtUnixMs, updated.updatedAtUnixMs)
        return true
    }

    /// Inserts or replaces a child PTY terminal link, keeping `sessionIDs`, primary flag, and `connectedNodeIDs` in sync.
    public mutating func upsertTerminalLink(_ link: WorkbenchBotTerminalLink) {
        if link.isPrimary {
            for idx in terminalLinks.indices where terminalLinks[idx].sessionID != link.sessionID {
                terminalLinks[idx].isPrimary = false
            }
        }
        if let idx = terminalLinks.firstIndex(where: { $0.sessionID == link.sessionID }) {
            terminalLinks[idx] = link
        } else {
            terminalLinks.append(link)
        }
        if !sessionIDs.contains(link.sessionID) {
            sessionIDs.append(link.sessionID)
        }
        if link.nodeID != primaryNodeID && !connectedNodeIDs.contains(link.nodeID) {
            connectedNodeIDs.append(link.nodeID)
        }
        updatedAtUnixMs = max(updatedAtUnixMs, link.updatedAtUnixMs)
    }

    /// Removes the linked metadata record for `sessionID`, if present.
    public mutating func removeTerminalLink(sessionID: TerminalTabID) {
        terminalLinks.removeAll { $0.sessionID == sessionID }
    }

    /// Clears transient in-flight `isStreaming` flags so reloads never show stuck spinners.
    public mutating func clearTransientStreamingState() {
        for idx in messages.indices where messages[idx].isStreaming {
            messages[idx].isStreaming = false
        }
    }
}
