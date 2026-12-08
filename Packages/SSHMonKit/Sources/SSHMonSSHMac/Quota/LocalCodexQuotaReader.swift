#if os(macOS)
import CoreFoundation
import Darwin
import Foundation
import SSHMonCore

/// Fast, sandbox-tolerant, symlink-safe tail reader for local Codex CLI rollout logs
/// (`~/.codex/sessions/.../*.jsonl`). Reads at most 256 KiB from EOF so multi-hundred-MB
/// logs complete in under 1 ms. Never throws or crashes on missing/inaccessible paths.
public enum LocalCodexQuotaReader: Sendable {
    public static let maxTailBytes = 256 * 1024
    public static let maxWalkDepth = 6
    public static let maxWalkEntries = 4096
    public static let maxCandidateFiles = 8
    private static let rateLimitsNeedle = Data("rate_limits".utf8)

    private struct CandidateFile {
        let path: String
        let mtimeSec: Int64
        let mtimeNsec: Int64
    }

    public static func defaultCodexHomeURL() -> URL {
        if let raw = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }

    /// Reads the newest valid `rate_limits` record under `<codexHome>/sessions/`.
    /// Returns `nil` when absent, unreadable (e.g. App Sandbox), symlink-escaping, or empty.
    public static func readLatest(
        codexHomeURL: URL? = nil,
        nodeID: String? = "local"
    ) -> AgentQuotaSnapshot? {
        let homeURL = codexHomeURL ?? defaultCodexHomeURL()
        let sessionsURL = homeURL.appendingPathComponent("sessions", isDirectory: true)
        guard let realHome = resolveRealPath(homeURL.path),
              let realSessions = resolveRealPath(sessionsURL.path),
              isPath(realSessions, within: realHome) else {
            return nil
        }

        let candidates = collectRecentJSONLFiles(under: realSessions)
        guard !candidates.isEmpty else { return nil }

        for candidate in candidates.prefix(maxCandidateFiles) {
            guard let (tail, trimmedStart, mtimeMs) = readBoundedTail(
                path: candidate.path,
                expectedRoot: realSessions,
                maxBytes: maxTailBytes
            ) else { continue }
            if let snap = parseJSONLData(
                tail,
                source: .localSessionLog,
                nodeID: nodeID,
                fallbackUpdatedAtUnixMs: mtimeMs,
                dropPartialFirstLine: trimmedStart
            ) {
                return snap
            }
        }
        return nil
    }

    /// Scans JSONL bytes backward for the newest record containing valid `rate_limits`.
    public static func parseJSONLData(
        _ data: Data,
        source: AgentQuotaSource = .localSessionLog,
        nodeID: String? = nil,
        fallbackUpdatedAtUnixMs: Int64? = nil,
        dropPartialFirstLine: Bool = false
    ) -> AgentQuotaSnapshot? {
        guard !data.isEmpty else { return nil }
        let startOffset: Int
        if dropPartialFirstLine, let firstNL = data.firstIndex(of: 0x0A) {
            startOffset = data.index(after: firstNL)
        } else {
            startOffset = data.startIndex
        }
        guard startOffset < data.endIndex else { return nil }

        var cursor = data.endIndex
        while cursor > startOffset {
            let lineStart: Int
            if let nl = data[startOffset..<cursor].lastIndex(of: 0x0A) {
                lineStart = data.index(after: nl)
            } else {
                lineStart = startOffset
            }
            let slice = trimLineWhitespace(data[lineStart..<cursor])
            if !slice.isEmpty, slice.range(of: rateLimitsNeedle) != nil,
               let snap = parseJSONLLine(
                Data(slice),
                source: source,
                nodeID: nodeID,
                fallbackUpdatedAtUnixMs: fallbackUpdatedAtUnixMs
               ) {
                return snap
            }
            if lineStart == startOffset { break }
            cursor = data.index(before: lineStart)
        }
        return nil
    }

    /// Parses a single Codex CLI JSONL record line into an `AgentQuotaSnapshot`.
    public static func parseJSONLLine(
        _ line: Data,
        source: AgentQuotaSource = .localSessionLog,
        nodeID: String? = nil,
        fallbackUpdatedAtUnixMs: Int64? = nil
    ) -> AgentQuotaSnapshot? {
        guard !line.isEmpty, line.count <= maxTailBytes,
              let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return nil
        }
        let payload = obj["payload"] as? [String: Any]
        let info = (payload?["info"] as? [String: Any]) ?? (obj["info"] as? [String: Any])
        let rateLimits = (payload?["rate_limits"] as? [String: Any])
            ?? (info?["rate_limits"] as? [String: Any])
            ?? (obj["rate_limits"] as? [String: Any])
        guard let rateLimits else { return nil }

        let nowMs = fallbackUpdatedAtUnixMs ?? Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let updatedMs = parseTimestampMs(obj["timestamp"])
            ?? parseTimestampMs(payload?["timestamp"])
            ?? nowMs

        var fiveHour: AgentQuotaWindow?
        var weekly: AgentQuotaWindow?
        if let primary = rateLimits["primary"] as? [String: Any],
           let win = parseWindow(primary, defaultMinutes: AgentQuotaWindow.fiveHourMinutes, baseUnixMs: updatedMs) {
            if win.windowMinutes >= 1440 { weekly = win } else { fiveHour = win }
        }
        if let secondary = rateLimits["secondary"] as? [String: Any],
           let win = parseWindow(secondary, defaultMinutes: AgentQuotaWindow.weeklyMinutes, baseUnixMs: updatedMs) {
            if win.windowMinutes < 1440, fiveHour == nil { fiveHour = win } else { weekly = win }
        }
        guard fiveHour != nil || weekly != nil else { return nil }

        let modelName = (payload?["model"] as? String)
            ?? (info?["model"] as? String)
            ?? (obj["model"] as? String)
            ?? ""
        let contextLimit = parsePositiveInt(info?["model_context_window"])
        let contextUsed = parseTokenUsage(info?["last_token_usage"])
            ?? parseTokenUsage(info?["total_token_usage"])
        let rateResetMs = (fiveHour?.isExhausted == true ? fiveHour?.resetAtUnixMs : nil)
            ?? (weekly?.isExhausted == true ? weekly?.resetAtUnixMs : nil)

        return AgentQuotaSnapshot(
            agentKind: .codex,
            modelName: modelName,
            contextUsedTokens: contextUsed,
            contextLimitTokens: contextLimit,
            rateLimitResetAtUnixMs: rateResetMs,
            sourceLabel: source == .remoteSessionLog ? "remote-codex-jsonl" : "codex-jsonl",
            updatedAtUnixMs: updatedMs,
            fiveHour: fiveHour,
            weekly: weekly,
            source: source,
            nodeID: nodeID
        )
    }

    private static func collectRecentJSONLFiles(under rootPath: String) -> [CandidateFile] {
        var stack: [(path: String, depth: Int)] = [(rootPath, 0)]
        var candidates: [CandidateFile] = []
        var visited = 0
        while let current = stack.popLast(), visited < maxWalkEntries {
            guard let dir = Darwin.opendir(current.path) else { continue }
            defer { Darwin.closedir(dir) }
            while visited < maxWalkEntries, let entryPtr = Darwin.readdir(dir) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                visited += 1
                let fullPath = current.path + "/" + name
                var st = stat()
                guard Darwin.lstat(fullPath, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK { continue }
                if mode == S_IFDIR {
                    if current.depth < maxWalkDepth { stack.append((fullPath, current.depth + 1)) }
                } else if mode == S_IFREG, name.hasSuffix(".jsonl") {
                    candidates.append(CandidateFile(
                        path: fullPath,
                        mtimeSec: Int64(st.st_mtimespec.tv_sec),
                        mtimeNsec: Int64(st.st_mtimespec.tv_nsec)
                    ))
                }
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.mtimeSec != rhs.mtimeSec { return lhs.mtimeSec > rhs.mtimeSec }
            if lhs.mtimeNsec != rhs.mtimeNsec { return lhs.mtimeNsec > rhs.mtimeNsec }
            return lhs.path > rhs.path
        }
        return candidates
    }

    private static func readBoundedTail(
        path: String,
        expectedRoot: String,
        maxBytes: Int
    ) -> (data: Data, trimmedStart: Bool, mtimeMs: Int64)? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else {
            return nil
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &pathBuf) == 0 else { return nil }
        let nulIdx = pathBuf.firstIndex(of: 0) ?? pathBuf.endIndex
        let openedPath = String(decoding: pathBuf[..<nulIdx].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard isPath(openedPath, within: expectedRoot) else { return nil }

        let fileSize = Int64(st.st_size)
        let cap = Int64(maxBytes)
        let offset = max(0, fileSize - cap)
        let trimmedStart = offset > 0
        if offset > 0, Darwin.lseek(fd, off_t(offset), SEEK_SET) < 0 { return nil }

        let toRead = Int(min(fileSize - offset, cap))
        var buffer = Data(count: toRead)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < toRead {
                let n = Darwin.read(fd, base.advanced(by: totalRead), toRead - totalRead)
                if n > 0 { totalRead += n }
                else if n == 0 { break }
                else if errno == EINTR { continue }
                else { return false }
            }
            return true
        }
        guard ok, totalRead > 0 else { return nil }
        if totalRead < buffer.count { buffer.removeSubrange(totalRead..<buffer.count) }
        let mtimeMs = Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec) / 1_000_000
        return (buffer, trimmedStart, mtimeMs)
    }

    private static func resolveRealPath(_ path: String) -> String? {
        guard let cPtr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cPtr) }
        return String(cString: cPtr)
    }

    private static func isPath(_ candidate: String, within root: String) -> Bool {
        if candidate == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(prefix)
    }

    private static func trimLineWhitespace(_ slice: Data.SubSequence) -> Data.SubSequence {
        var s = slice.startIndex, e = slice.endIndex
        while s < e && (slice[s] == 0x20 || slice[s] == 0x09 || slice[s] == 0x0D) { s = slice.index(after: s) }
        while e > s {
            let prev = slice.index(before: e)
            if slice[prev] == 0x20 || slice[prev] == 0x09 || slice[prev] == 0x0D { e = prev } else { break }
        }
        return slice[s..<e]
    }

    private static func parseWindow(_ dict: [String: Any], defaultMinutes: Int, baseUnixMs: Int64) -> AgentQuotaWindow? {
        let mins = parsePositiveInt(dict["window_minutes"]) ?? defaultMinutes
        var resetMs = parseTimestampMs(dict["resets_at"])
        if resetMs == nil, let relSec = parseFiniteDouble(dict["resets_in_seconds"]), relSec > 0, relSec <= 366 * 86_400 {
            resetMs = baseUnixMs + Int64((relSec * 1000.0).rounded())
        }
        if let rem = parseFiniteDouble(dict["remaining_percent"]) ?? parseFiniteDouble(dict["remaining_percentage"]) {
            return AgentQuotaWindow.fromRemainingPercent(rem, windowMinutes: mins, resetAtUnixMs: resetMs)
        }
        if let used = parseFiniteDouble(dict["used_percent"]) ?? parseFiniteDouble(dict["used_percentage"]) {
            return AgentQuotaWindow.fromUsedPercent(used, windowMinutes: mins, resetAtUnixMs: resetMs)
        }
        return nil
    }

    private static func parseTokenUsage(_ value: Any?) -> Int? {
        guard let dict = value as? [String: Any] else { return nil }
        if let total = parsePositiveInt(dict["total_tokens"]) { return total }
        let input = parseNonNegativeInt(dict["input_tokens"]) ?? 0
        let cached = parseNonNegativeInt(dict["cached_input_tokens"]) ?? 0
        let output = parseNonNegativeInt(dict["output_tokens"]) ?? 0
        let (s1, o1) = input.addingReportingOverflow(cached)
        let (s2, o2) = (o1 ? Int.max : s1).addingReportingOverflow(output)
        let sum = (o1 || o2) ? Int.max : s2
        return sum > 0 ? sum : nil
    }

    private static func parseFiniteDouble(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private static func parsePositiveInt(_ value: Any?) -> Int? {
        guard let d = parseFiniteDouble(value), d >= 1.0, d <= Double(Int.max) else { return nil }
        return Int(d.rounded())
    }

    private static func parseNonNegativeInt(_ value: Any?) -> Int? {
        guard let d = parseFiniteDouble(value), d >= 0.0, d <= Double(Int.max) else { return nil }
        return Int(d.rounded())
    }

    private static func parseTimestampMs(_ value: Any?) -> Int64? {
        if let d = parseFiniteDouble(value) {
            guard d > 0 else { return nil }
            if d < 1_000_000_000_000.0 { return Int64((d * 1000.0).rounded()) }
            if d < 1_000_000_000_000_000.0 { return Int64(d.rounded()) }
            if d < 1_000_000_000_000_000_000.0 { return Int64((d / 1000.0).rounded()) }
            return Int64((d / 1_000_000.0).rounded())
        }
        guard let str = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            return nil
        }
        if let num = Double(str), num.isFinite { return parseTimestampMs(NSNumber(value: num)) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: str) { return Int64((date.timeIntervalSince1970 * 1000.0).rounded()) }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: str) { return Int64((date.timeIntervalSince1970 * 1000.0).rounded()) }
        return nil
    }
}
#endif
