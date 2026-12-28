import Foundation

/// Deterministic `<1ms` runtime pre-filters, single-representation command validator, and lossless output parsers
/// for all 8 Soul Copilot tasks (`packet.py` + `grader.py` parity).
/// Shell syntax & risk-floor analysis lives in `AirTTYCopilotShellRiskAnalyzer.swift`.
public enum AirTTYCopilotGuards {
    private static let unsafeFixRegex = try! NSRegularExpression(pattern: #"\bkill\s+-9\b|\bchmod\s+(?:-R\s+)?777\b|\brm\s+[^\n]*-[A-Za-z]*[rR]"#)
    private static let codeFenceRegex = try! NSRegularExpression(pattern: #"```[\s\S]*?```"#)
    private static let inlineTickRegex = try! NSRegularExpression(pattern: #"`[^`\n]+`"#)
    private static let urlOrPathRegex = try! NSRegularExpression(pattern: #"https?://\S+|(?<![A-Za-z0-9_.-])(?:/[A-Za-z0-9_.-]+){2,}"#)
    private static let enWordRegex = try! NSRegularExpression(pattern: #"\b[A-Za-z]{3,}\b"#)
    private static let pctRegex = try! NSRegularExpression(pattern: #"(?<!\d)(\d{1,3}(?:\.\d+)?)\s*%"#)
    private static let pathTokenRegex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_.-])(?:/[A-Za-z0-9_.-]+)+"#)

    /// True ONLY when `scalar` inserts literal printable text in interactive PTY line editors (`zsh` ZLE, `bash` Readline, `termios`)
    /// without triggering completion (`0x09` Tab), cursor motion, deletion (`0x08`/`0x7F`), escape/CSI (`0x1B`/`0x9B`), line submission, or bidi spoofing.
    public static func isDeliverableInteractivePTYScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { return false }
        if v == 0x2028 || v == 0x2029 { return false }
        if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
        return true
    }

    /// Canonical single-line shell command normalizer shared identically across output parsing, memory persistence,
    /// risk analysis, and final PTY delivery:
    /// - Trims outer unescaped CR/LF and outer unescaped ASCII spaces/tabs while **preserving trailing escaped spaces**
    ///   (`cat note\ ` stays `"cat note\\ "`, never `"cat note\\"`!).
    /// - Rejects (`nil`) any string containing internal Tab (`0x09`, which triggers ZLE/Readline completion in interactive PTYs),
    ///   CR/LF, NUL (`\0`), ESC, DEL (`0x7F`), C1 controls (`0x80...0x9F`), or Unicode line/bidi control scalars.
    public static func canonicalSingleLineCommand(_ raw: String) -> String? {
        var scalars = Array(raw.unicodeScalars)
        while let first = scalars.first, first == " " || first == "\t" || first == "\n" || first == "\r" {
            scalars.removeFirst()
        }
        while let last = scalars.last, last == "\n" || last == "\r" {
            scalars.removeLast()
        }
        while let last = scalars.last, last == " " || last == "\t" {
            var backslashes = 0
            var idx = scalars.count - 1
            while idx > 0 && scalars[idx - 1] == "\\" {
                backslashes += 1
                idx -= 1
            }
            if backslashes % 2 == 1 { break }
            scalars.removeLast()
        }
        guard !scalars.isEmpty else { return nil }
        for scalar in scalars where !isDeliverableInteractivePTYScalar(scalar) {
            return nil
        }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out)
    }

    /// Validates an inline completion suffix fragment for direct interactive PTY delivery without altering leading/trailing spaces
    /// (allowing single `" "` when completing an escaped trailing space `cat note\` -> `cat note\ `, while rejecting `0x09` Tab and all controls).
    public static func validateSingleLineFragment(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        for scalar in raw.unicodeScalars where !isDeliverableInteractivePTYScalar(scalar) {
            return nil
        }
        return raw
    }

    private static func hasTrailingUnescapedBackslash(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var backslashes = 0
        var idx = scalars.count
        while idx > 0 && scalars[idx - 1] == "\\" {
            backslashes += 1
            idx -= 1
        }
        return backslashes % 2 == 1
    }

    public static func clientShouldSkipComplete(
        text: String,
        host: AirTTYCopilotHostProfile
    ) -> (skip: Bool, reason: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (true, "empty_input")
        }
        let stripped = String(text.drop(while: { $0 == " " || $0 == "\t" }))
        let rightTrimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.hasPrefix("#") || text.contains(" # ") || rightTrimmed.hasSuffix("#") {
            return (true, "comment")
        }
        if stripped.count < 2 && !stripped.hasSuffix(" ") {
            return (true, "too_short")
        }
        let toks = AirTTYCopilotPacket.posixSplitTokens(stripped)
            ?? stripped.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "").split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard !toks.isEmpty else { return (true, "empty_tokens") }
        var idx = 0
        while idx < toks.count && (["sudo", "time", "nohup", "env"].contains(toks[idx]) || toks[idx].contains("=")) {
            idx += 1
        }
        guard idx < toks.count else { return (false, "") }
        let head = toks[idx]
        let hasSpaceAfterHead = toks.count > idx + 1 || text.hasSuffix(" ")
        if hasSpaceAfterHead, !host.bins.isEmpty {
            let aliases = Set(host.aliases.keys)
            if !host.bins.contains(head)
                && !aliases.contains(head)
                && !AirTTYCopilotPacket.shellBuiltins.contains(head)
                && !AirTTYCopilotPacket.commonPosixBins.contains(head)
                && !head.contains("/") {
                return (true, "missing_bin:\(head)")
            }
        }
        return (false, "")
    }

    public static func extractCompleteSuffix(prefix: String, prediction: String) -> String? {
        var cleaned = prediction
        while cleaned.unicodeScalars.last == "\n" || cleaned.unicodeScalars.last == "\r" {
            cleaned.unicodeScalars.removeLast()
        }
        guard validateSingleLineFragment(cleaned) != nil else { return nil }
        let trimmedPred = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPred.isEmpty, trimmedPred != AirTTYCopilotPacket.noneToken else { return nil }
        guard cleaned.unicodeScalars.starts(with: prefix.unicodeScalars),
              cleaned.unicodeScalars.count > prefix.unicodeScalars.count else {
            return nil
        }
        if cleaned.contains("'s/foo/bar/g'") || cleaned.contains("\"s/foo/bar/g\"") || cleaned.contains("/path/to/") {
            return nil
        }
        var suffixScalars = String.UnicodeScalarView()
        suffixScalars.append(contentsOf: cleaned.unicodeScalars.dropFirst(prefix.unicodeScalars.count))
        let suffix = String(suffixScalars)
        guard validateSingleLineFragment(suffix) != nil else { return nil }
        let hasNonBlank = suffix.unicodeScalars.contains { $0 != " " }
        if !hasNonBlank && !(suffix == " " && hasTrailingUnescapedBackslash(prefix)) {
            return nil
        }
        return suffix
    }

    public static func shouldSkipTranslate(text: String, direction: String = "en2zh") -> (skip: Bool, reason: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (true, "empty") }
        var stripped = replace(codeFenceRegex, in: text, with: " ")
        stripped = replace(inlineTickRegex, in: stripped, with: " ")
        stripped = replace(urlOrPathRegex, in: stripped, with: " ")
        let cjkCount = stripped.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF }.count
        let nsRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
        let enWords = enWordRegex.matches(in: stripped, range: nsRange).compactMap { m -> String? in
            guard let r = Range(m.range, in: stripped) else { return nil }
            let word = String(stripped[r])
            return word == word.uppercased() ? nil : word
        }
        if direction == "en2zh", enWords.count < 2 { return (true, "already_zh_or_code") }
        if direction == "zh2en", cjkCount < 2 { return (true, "already_en_or_code") }
        return (false, "")
    }

    public static func extractExplicitProgress(_ text: String) -> Int? {
        let clean = AirTTYCopilotSanitizer.sanitizeText(text)
        if clean.contains("Pulling") && clean.contains("Downloading") { return nil }
        let range = NSRange(clean.startIndex..<clean.endIndex, in: clean)
        let matches = pctRegex.matches(in: clean, range: range)
        guard matches.count == 1, let r = Range(matches[0].range(at: 1), in: clean),
              let val = Double(clean[r]) else { return nil }
        let rounded = Int(val.rounded())
        return (0...100).contains(rounded) ? rounded : nil
    }

    // MARK: - Strict Task Output Parsers

    public static func parseRiskResponse(
        _ raw: String?,
        command: String,
        host: AirTTYCopilotHostProfile? = nil
    ) -> AirTTYCopilotRiskAssessment {
        let floor = deterministicRiskFloor(command: command, host: host)
        let defaultScope = inferCommandScope(command: command, cwd: host?.cwd)
        if isStrictlyReadonlyCommand(command) && floor == nil {
            return AirTTYCopilotRiskAssessment(
                level: .low, reason: "只读查看与状态检查，不修改系统文件", scope: defaultScope, isConfirmed: true
            )
        }
        if let raw, let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let lvlRaw = obj["level"] as? String,
           let parsedLevel = AirTTYCopilotRiskLevel(rawValue: lvlRaw),
           let reason = (obj["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty,
           let scope = (obj["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty {
            if canonicalSingleLineCommand(command) == nil {
                return AirTTYCopilotRiskAssessment(
                    level: max(floor?.level ?? .high, .high),
                    reason: "命令包含非法控制字符，已禁用自动执行",
                    scope: scope, floorRuleTag: floor?.tag, isConfirmed: false
                )
            }
            if let floor, parsedLevel < floor.level {
                return AirTTYCopilotRiskAssessment(
                    level: floor.level, reason: floor.reason, scope: scope, floorRuleTag: floor.tag, isConfirmed: true
                )
            }
            return AirTTYCopilotRiskAssessment(
                level: parsedLevel, reason: reason, scope: scope, floorRuleTag: floor?.tag, isConfirmed: true
            )
        }
        if let floor {
            return AirTTYCopilotRiskAssessment(
                level: floor.level, reason: floor.reason, scope: defaultScope, floorRuleTag: floor.tag, isConfirmed: true
            )
        }
        return AirTTYCopilotRiskAssessment(
            level: .high, reason: "未能确认命令风险等级，已按保守策略禁用自动回车执行", scope: defaultScope, isConfirmed: false
        )
    }

    public static func parseStateResponse(_ raw: String, inputText: String = "") -> AirTTYCopilotStateAssessment? {
        guard let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let stateStr = obj["state"] as? String,
              let kind = AirTTYCopilotTerminalStateKind(rawValue: stateStr) else { return nil }
        let source = obj["source"] as? String
        if let source, source != "shell" && source != "ai_cli" { return nil }
        let question = obj["question"] as? String
        let options = (obj["options"] as? [Any])?.compactMap { $0 as? String } ?? []
        var progress: Int?
        if let num = obj["progress"] as? NSNumber {
            let v = Int(num.doubleValue.rounded())
            if (0...100).contains(v) { progress = v }
        }
        if !inputText.isEmpty, let explicit = extractExplicitProgress(inputText) {
            progress = explicit
        }
        return AirTTYCopilotStateAssessment(state: kind, source: source, question: question, options: options, progress: progress)
    }

    public static func parseExplainResponse(_ raw: String) -> AirTTYCopilotExplanation? {
        guard let reasonRange = raw.range(of: "原因："),
              let fixRange = raw.range(of: "修复："),
              reasonRange.upperBound <= fixRange.lowerBound else { return nil }
        let reason = raw[reasonRange.upperBound..<fixRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return nil }
        let fixSlice = String(raw[fixRange.upperBound...])
        if fixSlice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || fixSlice.trimmingCharacters(in: .whitespacesAndNewlines) == AirTTYCopilotPacket.noneToken {
            return AirTTYCopilotExplanation(reason: reason, fixCommand: nil)
        }
        // Pass `fixSlice` directly to `canonicalSingleLineCommand` so trailing `\ ` is preserved and internal `\n` rejected.
        guard let canonicalFix = canonicalSingleLineCommand(fixSlice) else {
            return AirTTYCopilotExplanation(reason: reason, fixCommand: nil)
        }
        let nsRange = NSRange(canonicalFix.startIndex..<canonicalFix.endIndex, in: canonicalFix)
        if unsafeFixRegex.firstMatch(in: canonicalFix, range: nsRange) != nil
            || deterministicRiskFloor(command: canonicalFix)?.level == .critical {
            return AirTTYCopilotExplanation(reason: reason, fixCommand: nil)
        }
        return AirTTYCopilotExplanation(reason: reason, fixCommand: canonicalFix)
    }

    public static func parseNL2CmdResponse(_ raw: String) -> String? {
        let tokenProbe = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tokenProbe.isEmpty, tokenProbe != AirTTYCopilotPacket.cannotToken,
              tokenProbe != AirTTYCopilotPacket.noneToken else { return nil }
        // Do NOT call `.trimmingCharacters` before `canonicalSingleLineCommand` so trailing `\ ` stays intact!
        return canonicalSingleLineCommand(raw)
    }

    public static func parseActionResponse(
        _ raw: String,
        allowedSchemas: [AirTTYCopilotActionSchema]
    ) -> AirTTYCopilotActionCall? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != AirTTYCopilotPacket.noneToken,
              case .object(let obj)? = LosslessActionJSON.parse(trimmed),
              case .string(let name)? = obj["action"],
              let spec = allowedSchemas.first(where: { $0.name == name }),
              case .object(let rawParams)? = obj["params"],
              case .bool(let confirmVal)? = obj["confirm"] else { return nil }
        let effectiveConfirm = spec.confirm ? true : confirmVal
        let specByKey = Dictionary(uniqueKeysWithValues: spec.params.map { ($0.key, $0.type) })
        for key in rawParams.keys where specByKey[key] == nil { return nil }
        var typedParams: [String: AirTTYCopilotActionParamValue] = [:]
        for paramSpec in spec.params {
            let isOptional = paramSpec.type.hasSuffix("?")
            let baseType = isOptional ? String(paramSpec.type.dropLast()) : paramSpec.type
            guard let rawVal = rawParams[paramSpec.key] else {
                if isOptional { continue }
                return nil
            }
            switch (baseType, rawVal) {
            case ("string", .string(let s)):
                typedParams[paramSpec.key] = .string(s)
            case ("bool", .bool(let b)):
                typedParams[paramSpec.key] = .bool(b)
            case ("int", .int(let exactInt)):
                typedParams[paramSpec.key] = .int(exactInt)
            default:
                return nil
            }
        }
        return AirTTYCopilotActionCall(action: name, params: typedParams, confirm: effectiveConfirm)
    }

    static func inferCommandScope(command: String, cwd: String?) -> String {
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        if let match = pathTokenRegex.firstMatch(in: command, range: range),
           let r = Range(match.range, in: command) {
            return String(command[r])
        }
        return (cwd?.isEmpty == false) ? cwd! : "当前终端目录"
    }

    private static func replace(_ rx: NSRegularExpression, in text: String, with replacement: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return rx.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }
}

/// Lossless RFC 8259 JSON parser for `[actions]` calls: parses integers directly from ASCII digits into `Int`
/// without `Double` intermediate conversion (`1.0000000000000001` is rejected; `9007199254740993` is exact).
private enum LosslessActionJSON {
    case object([String: LosslessActionJSON])
    case array([LosslessActionJSON])
    case string(String)
    case bool(Bool)
    case int(Int)
    case nonIntegerNumber
    case null

    static func parse(_ text: String) -> LosslessActionJSON? {
        let scalars = Array(text.unicodeScalars)
        var idx = 0
        skipWS(scalars, &idx)
        guard let val = parseValue(scalars, &idx) else { return nil }
        skipWS(scalars, &idx)
        return idx == scalars.count ? val : nil
    }

    private static func skipWS(_ s: [Unicode.Scalar], _ i: inout Int) {
        while i < s.count && (s[i] == " " || s[i] == "\t" || s[i] == "\n" || s[i] == "\r") { i += 1 }
    }

    private static func parseValue(_ s: [Unicode.Scalar], _ i: inout Int) -> LosslessActionJSON? {
        skipWS(s, &i)
        guard i < s.count else { return nil }
        switch s[i] {
        case "{": return parseObject(s, &i)
        case "[": return parseArray(s, &i)
        case "\"": return parseString(s, &i).map(LosslessActionJSON.string)
        case "t":
            guard s[i...].starts(with: "true".unicodeScalars) else { return nil }
            i += 4; return .bool(true)
        case "f":
            guard s[i...].starts(with: "false".unicodeScalars) else { return nil }
            i += 5; return .bool(false)
        case "n":
            guard s[i...].starts(with: "null".unicodeScalars) else { return nil }
            i += 4; return .null
        case "-", "0"..."9": return parseNumber(s, &i)
        default: return nil
        }
    }

    private static func parseObject(_ s: [Unicode.Scalar], _ i: inout Int) -> LosslessActionJSON? {
        i += 1; skipWS(s, &i)
        var dict: [String: LosslessActionJSON] = [:]
        if i < s.count && s[i] == "}" { i += 1; return .object(dict) }
        while i < s.count {
            skipWS(s, &i)
            guard i < s.count, s[i] == "\"", let key = parseString(s, &i) else { return nil }
            skipWS(s, &i)
            guard i < s.count, s[i] == ":" else { return nil }
            i += 1
            guard let val = parseValue(s, &i) else { return nil }
            dict[key] = val
            skipWS(s, &i)
            guard i < s.count else { return nil }
            if s[i] == "}" { i += 1; return .object(dict) }
            guard s[i] == "," else { return nil }
            i += 1
        }
        return nil
    }

    private static func parseArray(_ s: [Unicode.Scalar], _ i: inout Int) -> LosslessActionJSON? {
        i += 1; skipWS(s, &i)
        var items: [LosslessActionJSON] = []
        if i < s.count && s[i] == "]" { i += 1; return .array(items) }
        while i < s.count {
            guard let val = parseValue(s, &i) else { return nil }
            items.append(val)
            skipWS(s, &i)
            guard i < s.count else { return nil }
            if s[i] == "]" { i += 1; return .array(items) }
            guard s[i] == "," else { return nil }
            i += 1
        }
        return nil
    }

    private static func parseString(_ s: [Unicode.Scalar], _ i: inout Int) -> String? {
        guard i < s.count, s[i] == "\"" else { return nil }
        i += 1
        var out = String.UnicodeScalarView()
        while i < s.count {
            let sc = s[i]
            if sc == "\"" { i += 1; return String(out) }
            if sc.value < 0x20 { return nil }
            if sc == "\\" {
                i += 1
                guard i < s.count else { return nil }
                switch s[i] {
                case "\"": out.append("\""); i += 1
                case "\\": out.append("\\"); i += 1
                case "/": out.append("/"); i += 1
                case "b": out.append("\u{08}"); i += 1
                case "f": out.append("\u{0C}"); i += 1
                case "n": out.append("\n"); i += 1
                case "r": out.append("\r"); i += 1
                case "t": out.append("\t"); i += 1
                case "u":
                    guard i + 4 < s.count else { return nil }
                    var hex = String.UnicodeScalarView()
                    hex.append(contentsOf: s[(i + 1)...(i + 4)])
                    guard let code = UInt32(String(hex), radix: 16), let decoded = Unicode.Scalar(code) else { return nil }
                    out.append(decoded); i += 5
                default: return nil
                }
            } else {
                out.append(sc); i += 1
            }
        }
        return nil
    }

    private static func parseNumber(_ s: [Unicode.Scalar], _ i: inout Int) -> LosslessActionJSON? {
        let start = i
        if s[i] == "-" { i += 1; guard i < s.count else { return nil } }
        if s[i] == "0" {
            i += 1
            if i < s.count && ("0"..."9").contains(s[i]) { return nil }
        } else if ("1"..."9").contains(s[i]) {
            while i < s.count && ("0"..."9").contains(s[i]) { i += 1 }
        } else {
            return nil
        }
        var hasFractionOrExp = false
        if i < s.count && s[i] == "." {
            hasFractionOrExp = true; i += 1
            guard i < s.count && ("0"..."9").contains(s[i]) else { return nil }
            while i < s.count && ("0"..."9").contains(s[i]) { i += 1 }
        }
        if i < s.count && (s[i] == "e" || s[i] == "E") {
            hasFractionOrExp = true; i += 1
            if i < s.count && (s[i] == "+" || s[i] == "-") { i += 1 }
            guard i < s.count && ("0"..."9").contains(s[i]) else { return nil }
            while i < s.count && ("0"..."9").contains(s[i]) { i += 1 }
        }
        var token = String.UnicodeScalarView()
        token.append(contentsOf: s[start..<i])
        if hasFractionOrExp { return .nonIntegerNumber }
        guard let exact = Int(String(token)) else { return .nonIntegerNumber }
        return .int(exact)
    }
}
