import Foundation

/// Vendor-neutral incremental events emitted while streaming a Bot CLI turn (`claude`, `codex`,
/// `gemini`, `agy`, `opencode`) over local `Process` pipes or remote SSH execution.
public enum BotCLIStreamEvent: Equatable, Sendable {
    case sessionStarted(ref: String)
    case assistantDelta(text: String)
    case assistantMessage(text: String)
    case progressStep(title: String)
    case toolStarted(name: String, summary: String, command: String?)
    case toolFinished(name: String, exitCode: Int?, excerpt: String?, isError: Bool)
    case quotaLimitHit(engine: String, resetAtUnixMs: Int64?, message: String)
    case completed(summary: String?, exitCode: Int, cliSessionRef: String?)
    case failed(message: String, exitCode: Int?)

    /// Returns a credential-redacted copy with excerpts clamped to `maxExcerptCharacters`.
    public func redacted(
        maxExcerptCharacters: Int = WorkbenchBot.maxExcerptCharacters
    ) -> BotCLIStreamEvent {
        switch self {
        case .sessionStarted(let ref):
            return .sessionStarted(ref: ref)
        case .assistantDelta(let text):
            return .assistantDelta(text: BotSecretRedactor.redact(text))
        case .assistantMessage(let text):
            return .assistantMessage(text: BotSecretRedactor.redact(text))
        case .progressStep(let title):
            return .progressStep(title: BotSecretRedactor.redact(title, maxCharacters: 240))
        case .toolStarted(let name, let summary, let command):
            return .toolStarted(
                name: name,
                summary: BotSecretRedactor.redact(summary, maxCharacters: 400),
                command: command.flatMap { BotSecretRedactor.redactExcerpt($0, maxCharacters: 1_200) }
            )
        case .toolFinished(let name, let exitCode, let excerpt, let isError):
            return .toolFinished(
                name: name,
                exitCode: exitCode,
                excerpt: BotSecretRedactor.redactExcerpt(excerpt, maxCharacters: maxExcerptCharacters),
                isError: isError
            )
        case .quotaLimitHit(let engine, let resetAtUnixMs, let message):
            return .quotaLimitHit(
                engine: engine,
                resetAtUnixMs: resetAtUnixMs,
                message: BotSecretRedactor.redact(message, maxCharacters: 600)
            )
        case .completed(let summary, let exitCode, let cliSessionRef):
            return .completed(
                summary: summary.flatMap { BotSecretRedactor.redactExcerpt($0, maxCharacters: maxExcerptCharacters) },
                exitCode: exitCode,
                cliSessionRef: cliSessionRef
            )
        case .failed(let message, let exitCode):
            return .failed(
                message: BotSecretRedactor.redact(message, maxCharacters: maxExcerptCharacters),
                exitCode: exitCode
            )
        }
    }
}

/// Incremental, ReDoS-free, bounded line-by-line NDJSON/JSONL parser with plain-text fallback
/// for `claude`, `codex`, `gemini`, `opencode`, and `agy`.
/// Enforces a strict `256 KiB` per-line decoding cap and scans stderr/error lines via `AgentQuotaTextParser`.
public struct BotCLIStreamParser: Sendable {
    public static let maxLineBytes = 256 * 1024
    static let maxTrackedToolEntries = 256
    private static let oversizedQuotaScanBytes = 4 * 1024

    public let engine: String
    public internal(set) var lastSessionRef: String?
    public internal(set) var lastAssistantText: String?
    public internal(set) var didEmitTerminalEvent = false

    var accumulatedDelta = ""
    var toolNamesByID: [String: String] = [:]
    var emittedStartedCallIDs = Set<String>()
    private var lastQuotaSignature: String?

    public init(engine: String) {
        self.engine = BotCLIInvocationBuilder.resolveConcreteEngine(engine)
    }

    /// Parses one raw UTF-8 line from stdout or stderr, rejecting JSON payloads larger than `256 KiB`.
    public mutating func parseLineData(
        _ data: Data,
        isStderr: Bool = false,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [BotCLIStreamEvent] {
        guard !data.isEmpty else { return [] }
        if data.count > Self.maxLineBytes {
            return handleOversizedLine(data, isStderr: isStderr, now: now, timeZone: timeZone)
        }
        let trimmed = trimTrailingCR(data)
        let stripped = trimASCIIWhitespace(trimmed)
        guard !stripped.isEmpty else { return [] }

        if !isStderr, stripped.first == 0x7B,
           let obj = (try? JSONSerialization.jsonObject(with: stripped, options: [])) as? [String: Any] {
            return parseJSONObject(obj, now: now, timeZone: timeZone).map { $0.redacted() }
        }
        let line = String(decoding: trimmed, as: UTF8.self)
        return parsePlainTextLine(line, isStderr: isStderr, now: now, timeZone: timeZone).map { $0.redacted() }
    }

    /// Parses one `String` line from stdout or stderr.
    public mutating func parseLine(
        _ rawLine: String,
        isStderr: Bool = false,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [BotCLIStreamEvent] {
        parseLineData(Data(rawLine.utf8), isStderr: isStderr, now: now, timeZone: timeZone)
    }

    /// Emits a final `.completed` or `.failed` event (plus any newly detected `.quotaLimitHit`) when the process exits.
    public mutating func finish(
        exitCode: Int32,
        stderrTail: String? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [BotCLIStreamEvent] {
        var events: [BotCLIStreamEvent] = []
        if let tail = stderrTail, !tail.isEmpty,
           let quota = detectQuotaHit(in: tail, now: now, timeZone: timeZone) {
            events.append(quota)
        }
        guard !didEmitTerminalEvent else { return events.map { $0.redacted() } }
        didEmitTerminalEvent = true
        if exitCode == 0 {
            let summary = firstNonEmpty(lastAssistantText, accumulatedDelta)
            events.append(.completed(summary: summary, exitCode: 0, cliSessionRef: lastSessionRef))
        } else {
            let detail = firstNonEmpty(stderrTail, "CLI exited with status \(exitCode)")
                ?? "CLI exited with status \(exitCode)"
            events.append(.failed(message: detail, exitCode: Int(exitCode)))
        }
        return events.map { $0.redacted() }
    }

    // MARK: - Dispatch

    private mutating func parseJSONObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        if let rpc = stringField(obj, "jsonrpc"), rpc == "2.0" {
            return parseJSONRPCObject(obj, now: now, timeZone: timeZone)
        }
        switch engine {
        case "claude":
            return parseClaudeObject(obj, now: now, timeZone: timeZone)
        case "codex":
            return parseCodexObject(obj, now: now, timeZone: timeZone)
        case "gemini":
            return parseGeminiObject(obj, now: now, timeZone: timeZone)
        case "opencode":
            return parseOpenCodeObject(obj, now: now, timeZone: timeZone)
        case "agy":
            return parseAgyObject(obj, now: now, timeZone: timeZone)
        default:
            return parseClaudeObject(obj, now: now, timeZone: timeZone)
        }
    }

    // MARK: - Claude (`--print --verbose --output-format stream-json --include-partial-messages`)

    mutating func parseClaudeObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var out: [BotCLIStreamEvent] = []
        let type = (stringField(obj, "type") ?? "").lowercased()
        let sessionRef = extractSessionRef(obj)
        if type != "result", let sessionRef, let ev = recordSessionRef(sessionRef) {
            out.append(ev)
        } else if let sessionRef {
            lastSessionRef = sessionRef
        }

        switch type {
        case "system", "init":
            let sub = (stringField(obj, "subtype") ?? "").lowercased()
            if !sub.isEmpty && sub != "init",
               let text = firstNonEmpty(stringField(obj, "message"), stringField(obj, "text"), sub) {
                out.append(.progressStep(title: summarizeLine(text)))
            }

        case "stream_event":
            if let inner = obj["event"] as? [String: Any] {
                let innerType = (stringField(inner, "type") ?? "").lowercased()
                if innerType == "content_block_delta", let delta = inner["delta"] as? [String: Any],
                   (stringField(delta, "type") ?? "").lowercased() == "text_delta",
                   let text = rawStringField(delta, "text"), !text.isEmpty {
                    accumulatedDelta.append(text)
                    out.append(.assistantDelta(text: text))
                } else if innerType == "content_block_start", let blk = inner["content_block"] as? [String: Any] {
                    let bt = (stringField(blk, "type") ?? "").lowercased()
                    if bt == "thinking" {
                        out.append(.progressStep(title: "正在思考…"))
                    } else if bt == "tool_use", let name = stringField(blk, "name") {
                        rememberTool(id: stringField(blk, "id"), name: name)
                    }
                }
            }

        case "assistant":
            if let message = obj["message"] as? [String: Any],
               let blocks = message["content"] as? [[String: Any]], !blocks.isEmpty {
                for blk in blocks {
                    out.append(contentsOf: parseClaudeBlock(blk))
                }
            } else if let text = rawStringField(obj, "text"), !text.isEmpty {
                recordAssistantMessage(text)
                out.append(.assistantMessage(text: text))
            }

        case "user":
            if let message = obj["message"] as? [String: Any],
               let blocks = message["content"] as? [[String: Any]] {
                for blk in blocks where (stringField(blk, "type") ?? "").lowercased() == "tool_result" {
                    out.append(contentsOf: parseClaudeBlock(blk))
                }
            }

        case "tool_use", "tool_call":
            if let ev = makeToolStarted(from: obj) { out.append(ev) }

        case "tool_result":
            out.append(makeToolFinished(from: obj))

        case "rate_limit_event":
            if let info = obj["rate_limit_info"] as? [String: Any] {
                let status = (stringField(info, "status") ?? "").lowercased()
                if status == "rejected" || status == "rate_limited" || status == "exhausted" {
                    let resetMs = parseEpochMs(info["resetsAt"] ?? info["resets_at"])
                    let msg = firstNonEmpty(
                        stringField(info, "message"),
                        stringField(info, "rateLimitType").map { "Rate limit hit (\($0))" },
                        "Rate limit exceeded"
                    ) ?? "Rate limit exceeded"
                    out.append(.quotaLimitHit(engine: engine, resetAtUnixMs: resetMs, message: msg))
                }
            }

        case "result":
            let sub = (stringField(obj, "subtype") ?? "").lowercased()
            let status = (stringField(obj, "status") ?? "").lowercased()
            let isErr = boolField(obj, "is_error") || sub.hasPrefix("error") || status == "error" || status == "failed"
            let body = firstNonEmpty(
                stringField(obj, "result"),
                stringField(obj, "response"),
                extractErrorMessage(obj),
                stringField(obj, "text")
            )
            didEmitTerminalEvent = true
            if isErr {
                let errText = body ?? "CLI returned error result"
                if let quota = detectQuotaHit(in: errText, now: now, timeZone: timeZone) { out.append(quota) }
                out.append(.failed(message: errText, exitCode: intField(obj, "exit_code")))
            } else {
                let summary = firstNonEmpty(body, lastAssistantText, accumulatedDelta)
                out.append(.completed(summary: summary, exitCode: 0, cliSessionRef: lastSessionRef))
            }

        case "error":
            let errText = extractErrorMessage(obj) ?? "CLI stream error"
            if let quota = detectQuotaHit(in: errText, now: now, timeZone: timeZone) { out.append(quota) }
            out.append(.failed(message: errText, exitCode: intField(obj, "exit_code")))
            didEmitTerminalEvent = true

        default:
            break
        }
        return out
    }

    private mutating func parseClaudeBlock(_ blk: [String: Any]) -> [BotCLIStreamEvent] {
        switch (stringField(blk, "type") ?? "").lowercased() {
        case "thinking":
            let text = firstNonEmpty(stringField(blk, "thinking"), stringField(blk, "text")) ?? "正在思考…"
            return [.progressStep(title: summarizeLine(text))]
        case "text":
            guard let text = rawStringField(blk, "text"), !text.isEmpty else { return [] }
            recordAssistantMessage(text)
            return [.assistantMessage(text: text)]
        case "tool_use", "tool_call":
            return makeToolStarted(from: blk).map { [$0] } ?? []
        case "tool_result":
            return [makeToolFinished(from: blk)]
        default:
            return []
        }
    }

    // MARK: - Plain Text, Oversized Lines & Quota Scanning

    private mutating func parsePlainTextLine(
        _ line: String,
        isStderr: Bool,
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var events: [BotCLIStreamEvent] = []
        if let quota = detectQuotaHit(in: line, now: now, timeZone: timeZone) {
            events.append(quota)
        }
        guard !isStderr else { return events }
        let cleaned = BotSecretRedactor.redact(line)
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return events }
        if !accumulatedDelta.isEmpty { accumulatedDelta.append("\n") }
        accumulatedDelta.append(cleaned)
        events.append(.assistantDelta(text: cleaned + "\n"))
        return events
    }

    private mutating func handleOversizedLine(
        _ data: Data,
        isStderr: Bool,
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var events: [BotCLIStreamEvent] = []
        let head = String(decoding: data.prefix(Self.oversizedQuotaScanBytes), as: UTF8.self)
        let tail = String(decoding: data.suffix(Self.oversizedQuotaScanBytes), as: UTF8.self)
        if let quota = detectQuotaHit(in: head, now: now, timeZone: timeZone)
            ?? detectQuotaHit(in: tail, now: now, timeZone: timeZone) {
            events.append(quota)
        }
        if !isStderr {
            events.append(.progressStep(title: "输出单行超过 256 KiB，已安全截断跳过"))
        }
        return events.map { $0.redacted() }
    }

    mutating func detectQuotaHit(in text: String, now: Date, timeZone: TimeZone) -> BotCLIStreamEvent? {
        let kind = CanonicalAgentKind(rawValue: engine) ?? .other
        guard let snap = AgentQuotaTextParser.parse(
            agentKind: kind,
            text: text,
            now: now,
            timeZone: timeZone
        ) else { return nil }
        guard snap.source == .terminalRateLimit || snap.isAnyWindowExhausted else { return nil }
        let resetMs = snap.earliestExhaustedResetAtUnixMs ?? snap.rateLimitResetAtUnixMs
        let message = summarizeLine(AgentQuotaTextParser.stripANSI(text), limit: 300)
        let sig = "\(resetMs ?? -1)|\(message)"
        guard sig != lastQuotaSignature else { return nil }
        lastQuotaSignature = sig
        return .quotaLimitHit(engine: engine, resetAtUnixMs: resetMs, message: message)
    }
}
