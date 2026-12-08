import Foundation

extension BotCLIStreamParser {
    // MARK: - Codex (`codex exec --json`)

    mutating func parseCodexObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var out: [BotCLIStreamEvent] = []
        switch (stringField(obj, "type") ?? "").lowercased() {
        case "thread.started":
            if let ref = firstNonEmpty(stringField(obj, "thread_id"), stringField(obj, "threadId")),
               let ev = recordSessionRef(ref) {
                out.append(ev)
            }
        case "turn.started":
            out.append(.progressStep(title: "正在思考…"))
        case "item.started":
            if let item = obj["item"] as? [String: Any] {
                out.append(contentsOf: parseCodexItem(item, completed: false, now: now, timeZone: timeZone))
            }
        case "item.updated":
            if let item = obj["item"] as? [String: Any] {
                let kind = (stringField(item, "type") ?? "").lowercased()
                if (kind == "agent_message" || kind == "agentmessage"),
                   let delta = rawStringField(item, "delta"), !delta.isEmpty {
                    accumulatedDelta.append(delta)
                    out.append(.assistantDelta(text: delta))
                } else if kind == "reasoning", let summary = extractCodexReasoning(item) {
                    out.append(.progressStep(title: summarizeLine(summary)))
                }
            }
        case "item.agent_message.delta", "response.output_text.delta":
            if let delta = rawStringField(obj, "delta"), !delta.isEmpty {
                accumulatedDelta.append(delta)
                out.append(.assistantDelta(text: delta))
            }
        case "item.completed":
            if let item = obj["item"] as? [String: Any] {
                out.append(contentsOf: parseCodexItem(item, completed: true, now: now, timeZone: timeZone))
            }
        case "turn.completed":
            didEmitTerminalEvent = true
            out.append(.completed(
                summary: firstNonEmpty(lastAssistantText, accumulatedDelta),
                exitCode: 0,
                cliSessionRef: lastSessionRef
            ))
        case "turn.failed":
            didEmitTerminalEvent = true
            let msg = extractErrorMessage(obj) ?? "Codex turn failed"
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            out.append(.failed(message: msg, exitCode: nil))
        case "error":
            let msg = extractErrorMessage(obj) ?? "Codex stream error"
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            if msg.lowercased().contains("reconnect") {
                out.append(.progressStep(title: summarizeLine(msg)))
            } else {
                out.append(.failed(message: msg, exitCode: nil))
            }
        default:
            break
        }
        return out
    }

    private mutating func parseCodexItem(
        _ item: [String: Any],
        completed: Bool,
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        let kind = (stringField(item, "type") ?? "").lowercased()
        let status = (stringField(item, "status") ?? "").lowercased()
        switch kind {
        case "agent_message", "agentmessage":
            guard completed, let text = rawStringField(item, "text"), !text.isEmpty else { return [] }
            recordAssistantMessage(text)
            return [.assistantMessage(text: text)]
        case "reasoning":
            guard let summary = extractCodexReasoning(item) else { return [] }
            return [.progressStep(title: summarizeLine(summary))]
        case "command_execution", "commandexecution":
            let cmd = extractCommandString(item["command"])
            if !completed {
                return [.toolStarted(name: "shell", summary: summarizeLine(cmd ?? "Run command"), command: cmd)]
            }
            let exitCode = intField(item, "exit_code") ?? intField(item, "exitCode")
            let output = firstNonEmpty(stringField(item, "aggregated_output"), stringField(item, "aggregatedOutput"))
            let isErr = status == "failed" || status == "error" || (exitCode.map { $0 != 0 } ?? false)
            return [.toolFinished(name: "shell", exitCode: exitCode, excerpt: output, isError: isErr)]
        case "file_change", "filechange":
            let summary = summarizeCodexChanges(item["changes"]) ?? stringField(item, "text") ?? "File change"
            if !completed {
                return [.toolStarted(name: "edit", summary: summarizeLine(summary), command: nil)]
            }
            return [.toolFinished(name: "edit", exitCode: nil, excerpt: summary, isError: status == "failed" || status == "error")]
        case "mcp_tool_call", "mcptoolcall":
            let tool = firstNonEmpty(stringField(item, "tool"), stringField(item, "name"), "mcp") ?? "mcp"
            let summary = firstNonEmpty(stringField(item, "server").map { "\($0)/\(tool)" }, tool) ?? tool
            if !completed { return [.toolStarted(name: tool, summary: summary, command: nil)] }
            let errMsg = extractErrorMessage(item)
            let excerpt = firstNonEmpty(errMsg, extractContentText(item["result"]), stringField(item, "text"))
            return [.toolFinished(name: tool, exitCode: nil, excerpt: excerpt, isError: errMsg != nil || status == "failed")]
        case "web_search", "websearch":
            let query = firstNonEmpty(stringField(item, "query"), "web_search") ?? "web_search"
            if !completed { return [.toolStarted(name: "web_search", summary: summarizeLine(query), command: nil)] }
            return [.toolFinished(name: "web_search", exitCode: nil, excerpt: query, isError: status == "failed")]
        case "todo_list", "todolist":
            return [.progressStep(title: "更新任务清单")]
        case "error":
            let msg = extractErrorMessage(item) ?? "Codex item error"
            var events: [BotCLIStreamEvent] = []
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { events.append(quota) }
            events.append(.failed(message: msg, exitCode: nil))
            return events
        default:
            return []
        }
    }

    // MARK: - Gemini (`gemini --output-format stream-json --prompt=...`)

    mutating func parseGeminiObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var out: [BotCLIStreamEvent] = []
        if let ref = extractSessionRef(obj), let ev = recordSessionRef(ref) { out.append(ev) }
        switch (stringField(obj, "type") ?? "").lowercased() {
        case "init", "system":
            break
        case "message":
            let role = (stringField(obj, "role") ?? "assistant").lowercased()
            guard role != "user",
                  let content = rawStringField(obj, "content") ?? extractContentText(obj["content"]),
                  !content.isEmpty else { return out }
            if boolField(obj, "delta") {
                accumulatedDelta.append(content)
                out.append(.assistantDelta(text: content))
            } else {
                recordAssistantMessage(content)
                out.append(.assistantMessage(text: content))
            }
        case "thought", "thinking":
            if let text = firstNonEmpty(stringField(obj, "content"), stringField(obj, "text")) {
                out.append(.progressStep(title: summarizeLine(text)))
            }
        case "tool_use", "tool_call":
            if let ev = makeToolStarted(from: obj) { out.append(ev) }
        case "tool_result":
            out.append(makeToolFinished(from: obj))
        case "error":
            let msg = extractErrorMessage(obj) ?? "Gemini error"
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            if (stringField(obj, "severity") ?? "").lowercased() == "warning" {
                out.append(.progressStep(title: summarizeLine(msg)))
            } else {
                out.append(.failed(message: msg, exitCode: intField(obj, "exit_code")))
                didEmitTerminalEvent = true
            }
        case "result":
            let status = (stringField(obj, "status") ?? "success").lowercased()
            let isErr = status == "error" || status == "failed" || boolField(obj, "is_error")
            didEmitTerminalEvent = true
            if isErr {
                let msg = extractErrorMessage(obj) ?? "Gemini turn failed"
                if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
                out.append(.failed(message: msg, exitCode: intField(obj, "exit_code")))
            } else {
                let summary = firstNonEmpty(
                    stringField(obj, "response"), stringField(obj, "result"), lastAssistantText, accumulatedDelta
                )
                out.append(.completed(summary: summary, exitCode: 0, cliSessionRef: lastSessionRef))
            }
        default:
            break
        }
        return out
    }

    // MARK: - OpenCode (`opencode run --format json`)

    mutating func parseOpenCodeObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        var out: [BotCLIStreamEvent] = []
        let part = obj["part"] as? [String: Any]
        if let ref = extractSessionRef(obj) ?? part.flatMap(extractSessionRef),
           let ev = recordSessionRef(ref) {
            out.append(ev)
        }
        switch (stringField(obj, "type") ?? "").lowercased() {
        case "step_start":
            if let title = part.flatMap({ stringField($0, "title") }) {
                out.append(.progressStep(title: summarizeLine(title)))
            }
        case "text":
            if let delta = part.flatMap({ rawStringField($0, "delta") }) ?? rawStringField(obj, "delta"), !delta.isEmpty {
                accumulatedDelta.append(delta)
                out.append(.assistantDelta(text: delta))
            } else if let text = part.flatMap({ rawStringField($0, "text") }) ?? rawStringField(obj, "text"), !text.isEmpty {
                recordAssistantMessage(text)
                out.append(.assistantMessage(text: text))
            }
        case "reasoning":
            if let text = part.flatMap({ stringField($0, "text") }) ?? stringField(obj, "text") {
                out.append(.progressStep(title: summarizeLine(text)))
            }
        case "tool_use":
            guard let part else { return out }
            let tool = firstNonEmpty(stringField(part, "tool"), stringField(part, "name"), "tool") ?? "tool"
            let callID = stringField(part, "callID") ?? stringField(part, "id")
            let state = part["state"] as? [String: Any] ?? [:]
            let status = (stringField(state, "status") ?? "").lowercased()
            let cmd = (state["input"] as? [String: Any]).flatMap(extractToolCommand)
            let summary = firstNonEmpty(stringField(state, "title"), cmd, tool) ?? tool
            if status == "pending" || status == "running" {
                recordStartedCallID(callID)
                out.append(.toolStarted(name: tool, summary: summarizeLine(summary), command: cmd))
            } else if status == "completed" || status == "error" || status == "failed" {
                if callID.map({ !emittedStartedCallIDs.contains($0) }) ?? true {
                    recordStartedCallID(callID)
                    out.append(.toolStarted(name: tool, summary: summarizeLine(summary), command: cmd))
                }
                let meta = state["metadata"] as? [String: Any]
                let exitCode = meta.flatMap { intField($0, "exit") ?? intField($0, "exitCode") }
                let isErr = status == "error" || status == "failed" || (exitCode.map { $0 != 0 } ?? false)
                let excerpt = firstNonEmpty(stringField(state, "error"), stringField(state, "output"))
                out.append(.toolFinished(name: tool, exitCode: exitCode, excerpt: excerpt, isError: isErr))
            }
        case "step_finish":
            let reason = (part.flatMap { stringField($0, "reason") } ?? "").lowercased()
            if reason == "stop" || reason == "end_turn" || reason == "completed" {
                didEmitTerminalEvent = true
                out.append(.completed(
                    summary: firstNonEmpty(lastAssistantText, accumulatedDelta),
                    exitCode: 0,
                    cliSessionRef: lastSessionRef
                ))
            } else if reason == "error" {
                didEmitTerminalEvent = true
                let msg = extractErrorMessage(obj) ?? "OpenCode step failed"
                if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
                out.append(.failed(message: msg, exitCode: nil))
            }
        case "error":
            let msg = extractErrorMessage(obj) ?? "OpenCode error"
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            out.append(.failed(message: msg, exitCode: nil))
            didEmitTerminalEvent = true
        default:
            break
        }
        return out
    }

    // MARK: - Antigravity (`agy --output-format stream-json --print=...`)

    mutating func parseAgyObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        let type = (stringField(obj, "type") ?? "").lowercased()
        if type == "message" || type == "thought" || type == "thinking" {
            return parseGeminiObject(obj, now: now, timeZone: timeZone)
        }
        return parseClaudeObject(obj, now: now, timeZone: timeZone)
    }

    // MARK: - JSON-RPC 2.0 Fallback (ACP & Codex app-server)

    mutating func parseJSONRPCObject(
        _ obj: [String: Any],
        now: Date,
        timeZone: TimeZone
    ) -> [BotCLIStreamEvent] {
        if let err = obj["error"] as? [String: Any], let msg = stringField(err, "message") {
            var out: [BotCLIStreamEvent] = []
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            out.append(.failed(message: msg, exitCode: nil))
            didEmitTerminalEvent = true
            return out
        }
        if let result = obj["result"] as? [String: Any], let sid = extractSessionRef(result),
           let ev = recordSessionRef(sid) {
            return [ev]
        }
        guard let method = stringField(obj, "method"), let params = obj["params"] as? [String: Any] else { return [] }
        if method == "session/update", let update = params["update"] as? [String: Any] {
            var out: [BotCLIStreamEvent] = []
            if let sid = extractSessionRef(params), let ev = recordSessionRef(sid) { out.append(ev) }
            let kind = (stringField(update, "sessionUpdate") ?? "").lowercased()
            let text = firstNonEmpty(extractContentText(update["content"]), stringField(update, "text"))
            switch kind {
            case "agent_message_chunk", "message", "assistant_text":
                if let text {
                    accumulatedDelta.append(text)
                    out.append(.assistantDelta(text: text))
                }
            case "agent_thought_chunk", "thought", "thought_summary", "plan":
                if let text { out.append(.progressStep(title: summarizeLine(text))) }
            case "tool_call":
                let name = firstNonEmpty(stringField(update, "toolName"), stringField(update, "kind"), "tool") ?? "tool"
                let cmd = (update["rawInput"] as? [String: Any]).flatMap(extractToolCommand)
                out.append(.toolStarted(name: name, summary: summarizeLine(stringField(update, "title") ?? cmd ?? name), command: cmd))
            case "tool_call_update", "tool_result":
                let status = (stringField(update, "status") ?? "").lowercased()
                if status != "running" && status != "in_progress" && status != "pending" {
                    let name = firstNonEmpty(stringField(update, "toolName"), stringField(update, "kind"), "tool") ?? "tool"
                    out.append(.toolFinished(name: name, exitCode: nil, excerpt: text, isError: status == "failed" || status == "error" || status == "denied"))
                }
            case "turn_completed", "turn_complete", "completed":
                didEmitTerminalEvent = true
                out.append(.completed(summary: firstNonEmpty(text, lastAssistantText, accumulatedDelta), exitCode: 0, cliSessionRef: lastSessionRef))
            case "turn_failed", "error":
                didEmitTerminalEvent = true
                let msg = text ?? "ACP turn failed"
                if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
                out.append(.failed(message: msg, exitCode: nil))
            default:
                break
            }
            return out
        }
        if method == "item/agentMessage/delta", let delta = rawStringField(params, "delta"), !delta.isEmpty {
            accumulatedDelta.append(delta)
            return [.assistantDelta(text: delta)]
        }
        if method == "turn/completed" {
            didEmitTerminalEvent = true
            return [.completed(summary: firstNonEmpty(lastAssistantText, accumulatedDelta), exitCode: 0, cliSessionRef: lastSessionRef)]
        }
        if method == "turn/failed" || method == "turn/error" {
            didEmitTerminalEvent = true
            let msg = extractErrorMessage(params) ?? "Turn failed"
            var out: [BotCLIStreamEvent] = []
            if let quota = detectQuotaHit(in: msg, now: now, timeZone: timeZone) { out.append(quota) }
            out.append(.failed(message: msg, exitCode: nil))
            return out
        }
        return []
    }
}
