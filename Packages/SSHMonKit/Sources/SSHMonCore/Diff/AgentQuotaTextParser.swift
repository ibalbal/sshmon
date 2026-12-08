import Foundation

/// Linear-time, bounded passive parser for CLI `/usage`, `/status`, status-line,
/// and rate-limit banner text (zero backtracking regexes, zero fabricated percentages).
public enum AgentQuotaTextParser: Sendable {
    public static let maxInputBytes = 64 * 1024
    private static let maxRelativeSeconds: Int64 = 366 * 86_400
    private enum WindowSlot { case fiveHour, weekly }

    private static let weekdays: [String: Int] = [
        "sun": 1, "sunday": 1, "mon": 2, "monday": 2, "tue": 3, "tues": 3, "tuesday": 3,
        "wed": 4, "wednesday": 4, "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
        "fri": 6, "friday": 6, "sat": 7, "saturday": 7,
    ]
    private static let months: [String: Int] = [
        "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3, "apr": 4, "april": 4,
        "may": 5, "jun": 6, "june": 6, "jul": 7, "july": 7, "aug": 8, "august": 8,
        "sep": 9, "sept": 9, "september": 9, "oct": 10, "october": 10,
        "nov": 11, "november": 11, "dec": 12, "december": 12,
    ]
    private static let relMarkers = ["resets in ", "reset in ", "try again in ", "retry after ", "retry-after:", "retry-after "]
    private static let absMarkers = ["resets ", "resets:", "reset ", "reset:"]

    /// Parses terminal output into a partial or full `AgentQuotaSnapshot`, or `nil` if absent.
    public static func parse(
        agentKind: CanonicalAgentKind, text: String, now: Date = Date(), timeZone: TimeZone = .current, nodeID: String? = nil
    ) -> AgentQuotaSnapshot? {
        let lines = stripANSI(truncateTailUTF8(text, maxBytes: maxInputBytes))
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { let s = normalizeLine(String($0)); return s.isEmpty ? nil : s }
        guard !lines.isEmpty else { return nil }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        var fiveHour: AgentQuotaWindow?, weekly: AgentQuotaWindow?, rateResetMs: Int64?
        var sawUsage = false, sawRateLimit = false, lastWasLimit = false
        var i = 0
        while i < lines.count {
            let line = lines[i], lower = asciiLower(line)
            let segs = splitInlineSections(line)
            if segs.count > 1 {
                for seg in segs {
                    if let (slot, win) = parseSegmentUsage(seg, now: now, tz: timeZone) {
                        if slot == .fiveHour { fiveHour = win } else { weekly = win }
                        sawUsage = true; lastWasLimit = false
                    }
                }
                i += 1; continue
            }
            if let slot = sectionHeader(lower), !isModelSublimit(lower) {
                var pct = extractPercent(lower), reset = extractResetMs(line, now: now, tz: timeZone), consumed = 0
                for step in 1...2 where i + step < lines.count {
                    let nl = lines[i + step], nlow = asciiLower(nl)
                    if sectionHeader(nlow) != nil || nlow.contains("extra usage") { break }
                    if pct == nil, let p = extractPercent(nlow) { pct = p; consumed = step }
                    if reset == nil, let r = extractResetMs(nl, now: now, tz: timeZone) { reset = r; consumed = step }
                }
                if let (val, isUsed) = pct, let win = makeWindow(slot: slot, val: val, isUsed: isUsed, reset: reset) {
                    if slot == .fiveHour { fiveHour = win } else { weekly = win }
                    sawUsage = true; lastWasLimit = win.isExhausted
                    if win.isExhausted, let reset { rateResetMs = reset }
                    i += consumed + 1; continue
                }
            }
            let prev = i > 0 ? asciiLower(lines[i - 1]) : ""
            let next = i + 1 < lines.count ? lines[i + 1] : nil
            if let (slot, reset) = parseBanner(line: line, lower: lower, prev: prev, next: next, now: now, tz: timeZone) {
                sawRateLimit = true; lastWasLimit = true
                if let reset { rateResetMs = reset }
                if let slot, let win = AgentQuotaWindow(
                    windowMinutes: slot == .fiveHour ? AgentQuotaWindow.fiveHourMinutes : AgentQuotaWindow.weeklyMinutes,
                    remainingFraction: 0.0, resetAtUnixMs: reset
                ) {
                    if slot == .fiveHour { fiveHour = win } else { weekly = win }
                }
            }
            i += 1
        }
        guard sawUsage || sawRateLimit else { return nil }
        let anyExhausted = (fiveHour?.isExhausted == true) || (weekly?.isExhausted == true)
        let src: AgentQuotaSource = sawRateLimit && (lastWasLimit || anyExhausted) ? .terminalRateLimit : .terminalUsage
        return AgentQuotaSnapshot(
            agentKind: agentKind, rateLimitResetAtUnixMs: rateResetMs,
            sourceLabel: src == .terminalRateLimit ? "terminal-rate-limit" : "terminal-usage",
            updatedAtUnixMs: nowMs, fiveHour: fiveHour, weekly: weekly, source: src, nodeID: nodeID
        )
    }

    /// Strips CSI, OSC, DCS/APC/PM/SOS, and 2-byte ANSI escape sequences in O(n) time.
    public static func stripANSI(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []; out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x1B, i + 1 < bytes.count {
                let n = bytes[i + 1]
                if n == 0x5B {
                    i += 2; while i < bytes.count && !(0x40...0x7E).contains(bytes[i]) { i += 1 }
                    if i < bytes.count { if bytes[i] == 0x43 { out.append(0x20) }; i += 1 }
                    continue
                }
                if n == 0x5D || n == 0x50 || n == 0x58 || n == 0x5E || n == 0x5F {
                    i += 2
                    while i < bytes.count {
                        if n == 0x5D && bytes[i] == 0x07 { i += 1; break }
                        if bytes[i] == 0x1B && i + 1 < bytes.count && bytes[i + 1] == 0x5C { i += 2; break }
                        i += 1
                    }
                    continue
                }
                if (0x20...0x7E).contains(n) { i += 2; continue }
            }
            if b == 0x0D { out.append(0x0A); i += (i + 1 < bytes.count && bytes[i + 1] == 0x0A) ? 2 : 1; continue }
            if b == 0x09 { out.append(0x20); i += 1; continue }
            if b < 0x20 && b != 0x0A { i += 1; continue }
            out.append(b); i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func truncateTailUTF8(_ text: String, maxBytes: Int) -> String {
        let u = text.utf8; guard u.count > maxBytes else { return text }
        var s = u.index(u.endIndex, offsetBy: -maxBytes)
        while s < u.endIndex && (u[s] & 0xC0) == 0x80 { s = u.index(after: s) }
        return String(decoding: u[s...], as: UTF8.self)
    }
    private static func asciiLower(_ s: String) -> String {
        var b = Array(s.utf8); for i in 0..<b.count where b[i] >= 0x41 && b[i] <= 0x5A { b[i] &+= 0x20 }
        return String(decoding: b, as: UTF8.self)
    }
    private static func normalizeLine(_ line: String) -> String {
        var out = "", prev = true; out.reserveCapacity(line.count)
        for sc in line.unicodeScalars {
            let v = sc.value
            if (0x2500...0x259F).contains(v) || v == 0x25AA || v == 0x25AB || v == 0x25CF || v == 0x25CB || v == 0x20 || v == 0xA0 || v == 0x5B || v == 0x5D {
                if !prev { out.append(" "); prev = true }
            } else { out.unicodeScalars.append(sc); prev = false }
        }
        return prev ? String(out.dropLast()) : out
    }
    private static func makeWindow(slot: WindowSlot, val: Double, isUsed: Bool, reset: Int64?) -> AgentQuotaWindow? {
        let m = slot == .fiveHour ? AgentQuotaWindow.fiveHourMinutes : AgentQuotaWindow.weeklyMinutes
        return isUsed ? .fromUsedPercent(val, windowMinutes: m, resetAtUnixMs: reset) : .fromRemainingPercent(val, windowMinutes: m, resetAtUnixMs: reset)
    }

    private static func splitInlineSections(_ line: String) -> [String] {
        let parts = line.split(whereSeparator: { $0 == "|" || $0 == "·" || $0 == "∙" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count >= 2 else { return [line] }
        let hits = parts.filter { let l = asciiLower($0); return sectionHeader(l) != nil && extractPercent(l) != nil }.count
        return hits >= 2 ? parts : [line]
    }

    private static func parseSegmentUsage(_ seg: String, now: Date, tz: TimeZone) -> (WindowSlot, AgentQuotaWindow)? {
        let l = asciiLower(seg)
        guard let slot = sectionHeader(l), !isModelSublimit(l), let (v, u) = extractPercent(l),
              let w = makeWindow(slot: slot, val: v, isUsed: u, reset: extractResetMs(seg, now: now, tz: tz)) else { return nil }
        return (slot, w)
    }

    private static func sectionHeader(_ l: String) -> WindowSlot? {
        if l.contains("current session") || l.contains("5-hour limit") || l.contains("5 hour limit")
            || l.contains("5h limit") || l.contains("session limit") || hasPrefixToken(l, "5h:")
            || (hasPrefixToken(l, "5h") && l.contains("%")) { return .fiveHour }
        if l.contains("current week") || l.contains("weekly limit") || l.contains("7-day limit")
            || l.contains("7 day limit") || l.contains("7d limit") || hasPrefixToken(l, "7d:")
            || (hasPrefixToken(l, "7d") && l.contains("%")) { return .weekly }
        return nil
    }

    private static func isModelSublimit(_ l: String) -> Bool { l.contains("(sonnet") || l.contains("(opus") || l.contains("(haiku") }
    private static func hasPrefixToken(_ s: String, _ p: String) -> Bool {
        guard s.hasPrefix(p) else { return false }
        if s.count == p.count || p.hasSuffix(":") { return true }
        let ch = s[s.index(s.startIndex, offsetBy: p.count)]; return ch == " " || ch == ":"
    }

    private static func extractPercent(_ lower: String) -> (Double, Bool)? {
        let c = Array(lower.utf8)
        for i in 0..<c.count where c[i] == 0x25 {
            var end = i; while end > 0 && c[end - 1] == 0x20 { end -= 1 }
            var start = end, dot = false
            while start > 0 {
                let b = c[start - 1]
                if (0x30...0x39).contains(b) { start -= 1 }
                else if b == 0x2E && !dot { dot = true; start -= 1 } else { break }
            }
            guard start < end else { continue }
            if start > 0 { let p = c[start - 1]; if p == 0x2D || p == 0x2E || (0x61...0x7A).contains(p) { continue } }
            guard let val = Double(String(decoding: c[start..<end], as: UTF8.self)), val.isFinite, (0.0...100.0).contains(val) else { continue }
            var a = i + 1; while a < c.count && c[a] == 0x20 { a += 1 }
            let we = c[a...].prefix(while: { (0x61...0x7A).contains($0) }).endIndex
            let w = String(decoding: c[a..<we], as: UTF8.self)
            if w == "used" { return (val, true) }
            if w == "left" || w == "remaining" { return (val, false) }
        }
        return nil
    }

    private static func parseBanner(line: String, lower: String, prev: String, next: String?, now: Date, tz: TimeZone) -> (WindowSlot?, Int64?)? {
        if let (v, u) = extractPercent(lower), (u && v < 100.0) || (!u && v > 0.0) { return nil }
        let weekly = lower.contains("weekly") || lower.contains("7-day") || lower.contains("7 day") || lower.contains("7d limit")
        let fiveH = lower.contains("5-hour") || lower.contains("5 hour") || lower.contains("5h ") || lower.contains("5h-") || lower.contains("session limit")
        let hit = lower.contains("you've hit your limit") || lower.contains("you have hit your limit")
            || lower.contains("you've hit your weekly limit") || lower.contains("you have hit your weekly limit")
        let usage = lower.contains("usage limit") && (lower.contains("reached") || lower.contains("hit") || lower.contains("exceeded"))
        let exhaust = lower.contains("limit reached") || lower.contains("limit exceeded") || lower.contains("quota exceeded")
            || lower.contains("rate limit exceeded") || lower.contains("rate_limit_exceeded") || lower.contains("too many requests")
            || lower.contains("resource_exhausted") || lower.contains("exhausted") || hit || usage
        let ctx = exhaust || lower.contains("rate limit") || lower.contains("429")
            || prev.contains("limit") || prev.contains("quota") || prev.contains("429")
        let retry = lower.contains("try again in") || lower.contains("retry after") || lower.contains("retry-after")
        guard exhaust || (retry && ctx) || (lower.contains("rate limit") && lower.contains("reset")) else { return nil }
        let reset = extractResetMs(line, now: now, tz: tz) ?? next.flatMap { extractResetMs($0, now: now, tz: tz) }
        return (weekly ? .weekly : ((fiveH || hit || usage) ? .fiveHour : nil), reset)
    }

    private static func extractResetMs(_ line: String, now: Date, tz: TimeZone) -> Int64? {
        let lb = Array(line.utf8), lowb = Array(asciiLower(line).utf8)
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        for m in relMarkers {
            if let off = findEnd(Array(m.utf8), in: lowb), let s = parseRelSecs(sliceClause(String(decoding: lb[off...], as: UTF8.self))) {
                return nowMs + s * 1000
            }
        }
        for m in absMarkers {
            if let off = findEnd(Array(m.utf8), in: lowb) {
                var tail = sliceClause(String(decoding: lb[off...], as: UTF8.self))
                let tl = asciiLower(tail)
                if tl.hasPrefix("at ") || tl.hasPrefix("on ") { tail = String(tail.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
                else if tl.hasPrefix("in "), let s = parseRelSecs(String(tail.dropFirst(3))) { return nowMs + s * 1000 }
                if let ms = parseAbsReset(tail, now: now, fallbackTZ: tz) { return ms }
            }
        }
        return nil
    }

    private static func findEnd(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) {
            var ok = true
            for j in 0..<needle.count where hay[i + j] != needle[j] { ok = false; break }
            if ok { return i + needle.count }
        }
        return nil
    }

    private static func sliceClause(_ tail: String) -> String {
        var depth = 0, end = tail.startIndex
        while end < tail.endIndex {
            let ch = tail[end]
            if ch == "(" { depth += 1 }
            else if ch == ")" { if depth == 0 { break }; depth -= 1 }
            else if depth == 0 && (ch == "|" || ch == "·" || ch == "∙" || ch == ";") { break }
            end = tail.index(after: end)
        }
        return tail[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " .,"))
    }

    private static func parseRelSecs(_ raw: String) -> Int64? {
        let c = Array(asciiLower(raw).utf8); var i = 0, total: Int64 = 0, matched = false
        while i < c.count {
            while i < c.count && (c[i] == 0x20 || c[i] == 0x2C) { i += 1 }
            if matched && i + 4 <= c.count && c[i] == 0x61 && c[i + 1] == 0x6E && c[i + 2] == 0x64 && c[i + 3] == 0x20 { i += 4; continue }
            let ns = i; while i < c.count && (0x30...0x39).contains(c[i]) { i += 1 }
            guard i > ns else { break }
            guard let qty = Int64(String(decoding: c[ns..<i], as: UTF8.self)), qty >= 0 else { return nil }
            while i < c.count && c[i] == 0x20 { i += 1 }
            let us = i; while i < c.count && (0x61...0x7A).contains(c[i]) { i += 1 }
            let mult: Int64
            switch String(decoding: c[us..<i], as: UTF8.self) {
            case "d", "day", "days": mult = 86_400
            case "h", "hr", "hrs", "hour", "hours": mult = 3_600
            case "m", "min", "mins", "minute", "minutes": mult = 60
            case "s", "sec", "secs", "second", "seconds": mult = 1
            default: return matched && total > 0 ? total : nil
            }
            let (part, o1) = qty.multipliedReportingOverflow(by: mult)
            let (sum, o2) = total.addingReportingOverflow(part)
            guard !o1 && !o2 && sum <= maxRelativeSeconds else { return nil }
            total = sum; matched = true
        }
        return (matched && total > 0) ? total : nil
    }

    private static func parseAbsReset(_ raw: String, now: Date, fallbackTZ: TimeZone) -> Int64? {
        let (body, tz) = extractTZ(raw, fallback: fallbackTZ)
        let trimmed = body.trimmingCharacters(in: CharacterSet(charactersIn: " .,"))
        guard !trimmed.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            iso.formatOptions = opts
            if let d = iso.date(from: trimmed) { return Int64((d.timeIntervalSince1970 * 1000.0).rounded()) }
        }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let toks = asciiLower(trimmed).split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init).filter { $0 != "at" && !$0.isEmpty }
        guard !toks.isEmpty else { return nil }
        if let wd = weekdays[toks[0]] {
            let (h, m) = parseClock(Array(toks.dropFirst())) ?? (0, 0)
            let cur = cal.dateComponents([.year, .month, .day, .weekday], from: now)
            guard let cwd = cur.weekday,
                  let base = cal.date(from: DateComponents(year: cur.year, month: cur.month, day: cur.day, hour: h, minute: m)) else { return nil }
            var delta = (wd - cwd + 7) % 7
            if let cand = cal.date(byAdding: .day, value: delta, to: base), cand <= now { delta += 7 }
            return cal.date(byAdding: .day, value: delta, to: base).map { Int64(($0.timeIntervalSince1970 * 1000.0).rounded()) }
        }
        if let mo = months[toks[0]], toks.count >= 2, let day = Int(toks[1]), (1...31).contains(day) {
            var rest = Array(toks.dropFirst(2)), explicitYear: Int?
            if let f = rest.first, f.count == 4, let y = Int(f), (2000...2100).contains(y) { explicitYear = y; rest.removeFirst() }
            let (h, m) = parseClock(rest) ?? (0, 0)
            let ny = cal.component(.year, from: now)
            for y in explicitYear.map({ [$0] }) ?? [ny, ny + 1] {
                guard let c = cal.date(from: DateComponents(year: y, month: mo, day: day, hour: h, minute: m)),
                      cal.component(.month, from: c) == mo, cal.component(.day, from: c) == day else { continue }
                if explicitYear != nil || c.timeIntervalSince(now) > -60 { return Int64((c.timeIntervalSince1970 * 1000.0).rounded()) }
            }
            return nil
        }
        if let (h, m) = parseClock(toks) {
            var cur = cal.dateComponents([.year, .month, .day], from: now); cur.hour = h; cur.minute = m; cur.second = 0
            guard let today = cal.date(from: cur) else { return nil }
            let target = today > now ? today : (cal.date(byAdding: .day, value: 1, to: today) ?? today)
            return Int64((target.timeIntervalSince1970 * 1000.0).rounded())
        }
        return nil
    }

    private static func extractTZ(_ raw: String, fallback: TimeZone) -> (String, TimeZone) {
        guard let o = raw.lastIndex(of: "("), let c = raw[o...].firstIndex(of: ")"), c > o else { return (raw, fallback) }
        let inner = String(raw[raw.index(after: o)..<c]).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty, inner.count <= 64 else { return (raw, fallback) }
        let tz = (inner == "UTC" || inner == "GMT" || inner == "Z") ? TimeZone(secondsFromGMT: 0) : (TimeZone(identifier: inner) ?? TimeZone(abbreviation: inner))
        let stripped = String(raw[..<o]).trimmingCharacters(in: .whitespaces)
        return (stripped.isEmpty ? raw : stripped, tz ?? fallback)
    }

    private static func parseClock(_ toks: [String]) -> (Int, Int)? {
        guard var spec = toks.first else { return nil }
        if toks.count >= 2 && (toks[1] == "am" || toks[1] == "pm") { spec += toks[1] }
        let am = spec.hasSuffix("am"), pm = spec.hasSuffix("pm")
        if am || pm { spec = String(spec.dropLast(2)) }
        let p = spec.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(p.count), let h = Int(p[0]), let m = (p.count == 2 ? Int(p[1]) : 0), (0...59).contains(m) else { return nil }
        if am || pm { guard (1...12).contains(h) else { return nil }; return ((h % 12) + (pm ? 12 : 0), m) }
        return (p.count == 2 && (0...23).contains(h)) ? (h, m) : nil
    }
}
