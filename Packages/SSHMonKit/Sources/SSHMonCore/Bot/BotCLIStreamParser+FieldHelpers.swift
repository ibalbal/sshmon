import Foundation

extension BotCLIStreamParser {
    mutating func recordSessionRef(_ raw: String) -> BotCLIStreamEvent? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastSessionRef else { return nil }
        lastSessionRef = trimmed
        return .sessionStarted(ref: trimmed)
    }

    mutating func recordAssistantMessage(_ text: String) {
        lastAssistantText = text
        accumulatedDelta = ""
    }

    mutating func rememberTool(id: String?, name: String) {
        guard let id, !id.isEmpty else { return }
        if toolNamesByID.count >= Self.maxTrackedToolEntries { toolNamesByID.removeAll(keepingCapacity: true) }
        toolNamesByID[id] = name
    }

    mutating func recordStartedCallID(_ id: String?) {
        guard let id, !id.isEmpty else { return }
        if emittedStartedCallIDs.count >= Self.maxTrackedToolEntries {
            emittedStartedCallIDs.removeAll(keepingCapacity: true)
        }
        emittedStartedCallIDs.insert(id)
    }

    mutating func makeToolStarted(from obj: [String: Any]) -> BotCLIStreamEvent? {
        guard let name = firstNonEmpty(
            stringField(obj, "name"),
            stringField(obj, "tool_name"),
            stringField(obj, "toolName"),
            stringField(obj, "tool")
        ) else { return nil }
        rememberTool(
            id: firstNonEmpty(stringField(obj, "id"), stringField(obj, "tool_id"), stringField(obj, "toolCallId")),
            name: name
        )
        let input = (obj["input"] ?? obj["parameters"] ?? obj["args"] ?? obj["arguments"]) as? [String: Any]
        let cmd = input.flatMap(extractToolCommand) ?? stringField(obj, "command")
        let desc = input.flatMap {
            firstNonEmpty(
                stringField($0, "description"),
                stringField($0, "file_path"),
                stringField($0, "path"),
                stringField($0, "pattern"),
                stringField($0, "query")
            )
        }
        return .toolStarted(
            name: name,
            summary: summarizeLine(firstNonEmpty(desc, cmd, stringField(obj, "title"), name) ?? name),
            command: cmd
        )
    }

    func makeToolFinished(from obj: [String: Any]) -> BotCLIStreamEvent {
        let toolID = firstNonEmpty(
            stringField(obj, "tool_use_id"),
            stringField(obj, "tool_id"),
            stringField(obj, "toolCallId")
        )
        let name = firstNonEmpty(
            stringField(obj, "tool_name"),
            stringField(obj, "name"),
            toolID.flatMap { toolNamesByID[$0] },
            "tool"
        ) ?? "tool"
        let status = (stringField(obj, "status") ?? "").lowercased()
        let exitCode = intField(obj, "exit_code") ?? intField(obj, "exitCode")
        let isErr = boolField(obj, "is_error") || status == "error" || status == "failed"
            || (exitCode.map { $0 != 0 } ?? false)
        let excerpt = firstNonEmpty(
            extractErrorMessage(obj),
            extractContentText(obj["content"]),
            stringField(obj, "output"),
            stringField(obj, "text")
        )
        return .toolFinished(name: name, exitCode: exitCode, excerpt: excerpt, isError: isErr)
    }

    func extractSessionRef(_ obj: [String: Any]) -> String? {
        firstNonEmpty(
            stringField(obj, "session_id"), stringField(obj, "sessionId"), stringField(obj, "sessionID"),
            stringField(obj, "conversation_id"), stringField(obj, "conversationId"),
            stringField(obj, "thread_id"), stringField(obj, "threadId")
        )
    }

    func extractErrorMessage(_ obj: [String: Any]) -> String? {
        if let errStr = stringField(obj, "error") { return errStr }
        if let errObj = obj["error"] as? [String: Any] {
            if let msg = stringField(errObj, "message") { return msg }
            if let data = errObj["data"] as? [String: Any], let msg = stringField(data, "message") { return msg }
            if let name = stringField(errObj, "name") { return name }
        }
        if let errs = obj["errors"] as? [String],
           let first = errs.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return first
        }
        return stringField(obj, "message")
    }

    func extractToolCommand(_ input: [String: Any]) -> String? {
        extractCommandString(input["command"] ?? input["cmd"])
    }

    func extractCommandString(_ raw: Any?) -> String? {
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let parts = raw as? [String] {
            let joined = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    func extractContentText(_ raw: Any?) -> String? {
        if let s = raw as? String { return s.isEmpty ? nil : s }
        if let d = raw as? [String: Any] {
            return firstNonEmpty(rawStringField(d, "text"), extractContentText(d["content"]))
        }
        if let arr = raw as? [[String: Any]] {
            let joined = arr.compactMap { rawStringField($0, "text") ?? extractContentText($0["content"]) }
                .joined(separator: "\n")
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    func extractCodexReasoning(_ item: [String: Any]) -> String? {
        if let arr = item["summary"] as? [String] {
            let joined = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !joined.isEmpty { return joined }
        }
        return stringField(item, "text")
    }

    func summarizeCodexChanges(_ raw: Any?) -> String? {
        guard let list = raw as? [[String: Any]], !list.isEmpty else { return nil }
        let parts = list.compactMap { ch -> String? in
            guard let path = stringField(ch, "path") else { return nil }
            if let kind = stringField(ch, "kind") { return "\(kind) \(path)" }
            return path
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    func parseEpochMs(_ raw: Any?) -> Int64? {
        let value = (raw as? NSNumber)?.doubleValue
            ?? (raw as? String).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let value, value.isFinite, value > 0 else { return nil }
        return value < 10_000_000_000 ? Int64((value * 1000.0).rounded()) : Int64(value.rounded())
    }

    func rawStringField(_ obj: [String: Any], _ key: String) -> String? { obj[key] as? String }

    func stringField(_ obj: [String: Any], _ key: String) -> String? {
        guard let s = obj[key] as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func intField(_ obj: [String: Any], _ key: String) -> Int? {
        if let n = obj[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        return nil
    }

    func boolField(_ obj: [String: Any], _ key: String) -> Bool { (obj[key] as? Bool) ?? false }

    func firstNonEmpty(_ values: String?...) -> String? {
        for v in values {
            if let v, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return v }
        }
        return nil
    }

    func summarizeLine(_ text: String, limit: Int = 160) -> String {
        let first = text
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        return BotSecretRedactor.clampCharacters(first, limit: limit)
    }

    func trimTrailingCR(_ data: Data) -> Data {
        var end = data.endIndex
        while end > data.startIndex && data[data.index(before: end)] == 0x0D {
            end = data.index(before: end)
        }
        return data[data.startIndex..<end]
    }

    func trimASCIIWhitespace(_ data: Data) -> Data {
        var start = data.startIndex
        var end = data.endIndex
        while start < end && (data[start] == 0x20 || data[start] == 0x09 || data[start] == 0x0A || data[start] == 0x0D) {
            start = data.index(after: start)
        }
        while end > start {
            let prev = data.index(before: end)
            if data[prev] == 0x20 || data[prev] == 0x09 || data[prev] == 0x0A || data[prev] == 0x0D {
                end = prev
            } else { break }
        }
        return data[start..<end]
    }
}
