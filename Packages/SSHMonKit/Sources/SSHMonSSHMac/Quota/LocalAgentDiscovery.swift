#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Unified local 5-engine AI CLI discovery resilient to stripped GUI/`launchd` `PATH`.
public enum LocalAgentDiscovery: Sendable {
    typealias VersionProbe = @Sendable (String, [String], [String: String], TimeInterval) async throws -> LocalSubprocessResult

    public static let disableLoginShellProbeEnv = "AIRTTY_DISABLE_LOGIN_SHELL_PROBE"
    public static let defaultProbeTimeoutSeconds: Double = 2.5

    private static let loginShellTimeoutSeconds: Double = 1.5
    private static let maxLoginShellOutputBytes = 64 * 1024
    private static let maxPathEntries = 256
    private static let maxVersionedNodeDirs = 64
    private static let maxNVMAliasDepth = 8
    private static let loginShellBegin = "__AIRTTY_PATH_BEGIN__"
    private static let loginShellEnd = "__AIRTTY_PATH_END__"
    private static let shellCache = LoginShellPATHCache()

    /// Builds a deduplicated `PATH` preserving explicit `basePATH` precedence first and
    /// appending Homebrew, user-local, package-manager, and highest-semver NVM/FNM bin dirs.
    public static func enrichedPATH(
        basePATH: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        includeLoginShellFallback: Bool = false
    ) -> String {
        let home = sanitizePathEntry(homeDirectory.path)
        var candidates = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
        if !home.isEmpty {
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            let rels = [
                ".local/bin", ".npm-global/bin", ".pnpm", "Library/pnpm",
                ".bun/bin", ".volta/bin", ".local/share/mise/shims", ".asdf/shims",
                ".cargo/bin", "go/bin",
            ]
            candidates.append(contentsOf: rels.map { homeURL.appendingPathComponent($0).path })
            candidates.append(contentsOf: nvmBinDirs(homeURL: homeURL))
            candidates.append(contentsOf: fnmBinDirs(homeURL: homeURL))
        }
        var appDirs = [
            "/Applications/Antigravity.app/Contents/Resources/app/bin",
            "/Applications/Visual Studio Code.app/Contents/Resources/app/bin",
        ]
        if !home.isEmpty {
            appDirs.append("\(home)/Applications/Antigravity.app/Contents/Resources/app/bin")
        }
        candidates.append(contentsOf: appDirs.filter { isDirectory(atPath: $0) })

        var tailEntries: [String] = []
        if includeLoginShellFallback && !isLoginShellProbeDisabled() {
            let shell = effectiveLoginShell()
            let shellPATH = shellCache.value(forKey: "\(shell)\u{0}\(home)") {
                runBoundedLoginShellProbe(shell: shell)
            }
            tailEntries = shellPATH.split(separator: ":", omittingEmptySubsequences: true)
                .map(String.init).filter { $0.hasPrefix("/") }
        }
        let baseEntries = (basePATH ?? "").split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        return deduplicatedPATH(baseEntries + candidates + tailEntries)
    }

    /// Resolves an executable binary name along the enriched `PATH`, rejecting directories,
    /// non-executable files, broken symlinks, and symlink loops.
    public static func resolveBinary(
        _ name: String,
        basePATH: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        resolveBinary(name, usingEnrichedPATH: enrichedPATH(basePATH: basePATH, homeDirectory: homeDirectory))
    }

    /// Probes all 5 canonical AI CLI engines in parallel (`withTaskGroup`), running
    /// `--version` with an enriched `PATH` (including each binary's parent directory so
    /// `#!/usr/bin/env node` succeeds under stripped GUI `PATH`). Preserves catalog order.
    public static func detectAll(
        nodeID: String = "local",
        basePATH: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        probeVersions: Bool = true,
        perBinaryTimeoutSeconds: Double = defaultProbeTimeoutSeconds
    ) async -> [DetectedAgentCLI] {
        await detectAll(
            nodeID: nodeID, basePATH: basePATH, homeDirectory: homeDirectory,
            probeVersions: probeVersions, perBinaryTimeoutSeconds: perBinaryTimeoutSeconds, runVersion: runVersion
        )
    }

    static func detectAll(
        nodeID: String,
        basePATH: String?,
        homeDirectory: URL,
        probeVersions: Bool,
        perBinaryTimeoutSeconds: Double,
        runVersion: @escaping VersionProbe
    ) async -> [DetectedAgentCLI] {
        let trimmedNode = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedNodeID = trimmedNode.isEmpty ? "local" : trimmedNode
        let descriptors = AgentCLICatalog.all
        let enriched = enrichedPATH(basePATH: basePATH, homeDirectory: homeDirectory)
        let baseEnv = ProcessInfo.processInfo.environment
        let probedAtUnixMs = Int64(Date().timeIntervalSince1970 * 1000)
        let timeout = max(0.2, perBinaryTimeoutSeconds)

        var ordered = descriptors.map {
            DetectedAgentCLI.from(descriptor: $0, nodeID: normalizedNodeID, probedAtUnixMs: probedAtUnixMs)
        }
        await withTaskGroup(of: (Int, DetectedAgentCLI).self) { group in
            for (index, descriptor) in descriptors.enumerated() {
                group.addTask {
                    let item = await probeSingle(
                        descriptor: descriptor, nodeID: normalizedNodeID, homeDirectory: homeDirectory,
                        enrichedPATH: enriched, baseEnv: baseEnv, probeVersions: probeVersions,
                        timeout: timeout, probedAtUnixMs: probedAtUnixMs, runVersion: runVersion
                    )
                    return (index, item)
                }
            }
            for await (index, item) in group {
                ordered[index] = item
            }
        }
        return ordered
    }

    static func mergeExecutionPATH(binaryPath: String, enrichedPATH: String) -> String {
        var entries: [String] = []
        if binaryPath.hasPrefix("/") {
            entries.append(URL(fileURLWithPath: binaryPath).deletingLastPathComponent().path)
        }
        entries.append(contentsOf: enrichedPATH.split(separator: ":", omittingEmptySubsequences: true).map(String.init))
        return deduplicatedPATH(entries)
    }

    static func extractSanitizedShellPATH(from raw: String) -> String {
        guard let beginRange = raw.range(of: loginShellBegin, options: .backwards) else { return "" }
        let after = raw[beginRange.upperBound...]
        guard let endRange = after.range(of: loginShellEnd) else { return "" }
        let entries = after[..<endRange.lowerBound]
            .split(separator: ":", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { sanitizePathEntry($0).hasPrefix("/") }
        return deduplicatedPATH(entries)
    }

    static func runVersion(
        _ executablePath: String, _ arguments: [String], _ environment: [String: String], _ timeout: TimeInterval
    ) async throws -> LocalSubprocessResult {
        try await LocalSubprocessRunner.run(
            executablePath: executablePath, arguments: arguments, environment: environment, timeout: timeout,
            maxStdoutBytes: 16_384, maxStderrBytes: 16_384, truncateStdoutOnLimit: true
        )
    }

    private static func probeSingle(
        descriptor: AgentCLIDescriptor,
        nodeID: String,
        homeDirectory: URL,
        enrichedPATH: String,
        baseEnv: [String: String],
        probeVersions: Bool,
        timeout: Double,
        probedAtUnixMs: Int64,
        runVersion: VersionProbe
    ) async -> DetectedAgentCLI {
        let cfgPath = homeDirectory.appendingPathComponent(descriptor.relativeConfigDir, isDirectory: true).path
        let hasConfig = isDirectory(atPath: cfgPath)
        guard let binPath = resolveBinary(descriptor.binaryName, usingEnrichedPATH: enrichedPATH) else {
            return DetectedAgentCLI.from(
                descriptor: descriptor, nodeID: nodeID, hasConfigDir: hasConfig,
                configPath: hasConfig ? cfgPath : nil, probedAtUnixMs: probedAtUnixMs
            )
        }

        var version: String?
        if probeVersions {
            var env = baseEnv
            env["PATH"] = mergeExecutionPATH(binaryPath: binPath, enrichedPATH: enrichedPATH)
            let args = descriptor.versionArguments.isEmpty ? ["--version"] : descriptor.versionArguments
            do {
                let result = try await runVersion(binPath, args, env, timeout)
                if result.exitCode == 0 {
                    let stdout = String(decoding: result.stdout, as: UTF8.self)
                    let stderr = String(decoding: result.stderr, as: UTF8.self)
                    let combined = stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stderr : stdout
                    version = AgentCLICatalog.extractVersion(from: combined)
                }
            } catch {
                // A failed version probe leaves discovery's executable and config results intact.
                version = nil
            }
        }
        return DetectedAgentCLI.from(
            descriptor: descriptor, nodeID: nodeID, isInstalled: true, binaryPath: binPath,
            version: version, hasConfigDir: hasConfig, configPath: hasConfig ? cfgPath : nil,
            probedAtUnixMs: probedAtUnixMs
        )
    }

    private static func resolveBinary(_ name: String, usingEnrichedPATH enriched: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasControlChars(trimmed) else { return nil }
        if trimmed.contains("/") {
            let candidate = (trimmed as NSString).standardizingPath
            return isExecutableRegularFile(atPath: candidate) ? candidate : nil
        }
        for rawDir in enriched.split(separator: ":", omittingEmptySubsequences: true) {
            let dir = sanitizePathEntry(String(rawDir))
            guard !dir.isEmpty else { continue }
            let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(trimmed).path
            if isExecutableRegularFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func isExecutableRegularFile(atPath path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    private static func isDirectory(atPath path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func nvmBinDirs(homeURL: URL) -> [String] {
        let nvmRoot = homeURL.appendingPathComponent(".nvm", isDirectory: true)
        let versionsDir = nvmRoot.appendingPathComponent("versions/node", isDirectory: true)
        let sortedNames = sortedVersionDirNames(in: versionsDir)
        guard !sortedNames.isEmpty else { return [] }

        var seen: Set<String> = []
        var out: [String] = []
        func appendVersion(_ verName: String?) {
            guard let verName, !verName.isEmpty, seen.insert(verName).inserted else { return }
            let binPath = versionsDir.appendingPathComponent("\(verName)/bin", isDirectory: true).path
            if isDirectory(atPath: binPath) { out.append(binPath) }
        }
        appendVersion(resolveNVMAlias(nvmRoot: nvmRoot, aliasName: "default", sortedVersions: sortedNames))
        for name in sortedNames { appendVersion(name) }
        return out
    }

    private static func resolveNVMAlias(nvmRoot: URL, aliasName: String, sortedVersions: [String]) -> String? {
        var current = aliasName.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<maxNVMAliasDepth {
            guard !current.isEmpty, !hasControlChars(current), !current.contains(".."),
                  !current.hasPrefix("/"), !current.contains("\\") else { return nil }
            let url = nvmRoot.appendingPathComponent("alias/\(current)")
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { break }
            let next = text.split(whereSeparator: \.isNewline).first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            guard !next.isEmpty, next != current else { return nil }
            current = next
        }
        let lower = current.lowercased()
        if lower == "node" || lower == "stable" { return sortedVersions.first }
        if lower == "system" || lower == "default" { return nil }
        let stripped = current.hasPrefix("v") ? String(current.dropFirst()) : current
        guard !stripped.isEmpty else { return nil }
        let exact = "v" + stripped
        return sortedVersions.first(where: { $0 == exact || $0 == stripped })
            ?? sortedVersions.first(where: { $0.hasPrefix(exact + ".") || $0.hasPrefix(stripped + ".") })
    }

    private static func fnmBinDirs(homeURL: URL) -> [String] {
        let roots = [".fnm", "Library/Application Support/fnm", ".local/share/fnm"]
            .map { homeURL.appendingPathComponent($0, isDirectory: true) }
        var out: [String] = []
        for root in roots {
            let defBin = root.appendingPathComponent("aliases/default/bin", isDirectory: true).path
            if isDirectory(atPath: defBin) { out.append(defBin) }
            let versionsDir = root.appendingPathComponent("node-versions", isDirectory: true)
            for name in sortedVersionDirNames(in: versionsDir) {
                let binPath = versionsDir.appendingPathComponent("\(name)/installation/bin", isDirectory: true).path
                if isDirectory(atPath: binPath) { out.append(binPath) }
            }
        }
        return out
    }

    private static func sortedVersionDirNames(in parentURL: URL) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parentURL.path) else { return [] }
        let items: [(name: String, semver: ParsedSemver?)] = names.compactMap { name in
            guard !name.isEmpty, !name.hasPrefix("."),
                  isDirectory(atPath: parentURL.appendingPathComponent(name).path) else { return nil }
            return (name, ParsedSemver.parse(name))
        }
        return items.sorted { lhs, rhs in
            switch (lhs.semver, rhs.semver) {
            case let (a?, b?): return a != b ? a > b : lhs.name > rhs.name
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.name > rhs.name
            }
        }.prefix(maxVersionedNodeDirs).map(\.name)
    }

    private static func isLoginShellProbeDisabled() -> Bool {
        let val = (ProcessInfo.processInfo.environment[disableLoginShellProbeEnv] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return val == "1" || val == "true" || val == "yes"
    }

    private static func effectiveLoginShell() -> String {
        let allowed: Set<String> = ["sh", "zsh", "bash", "dash", "ksh", "ash"]
        if let raw = ProcessInfo.processInfo.environment["SHELL"] {
            let cleaned = sanitizePathEntry(raw)
            if cleaned.hasPrefix("/"), allowed.contains(URL(fileURLWithPath: cleaned).lastPathComponent),
               isExecutableRegularFile(atPath: cleaned) { return cleaned }
        }
        return "/bin/zsh"
    }

    private static func runBoundedLoginShellProbe(shell: String) -> String {
        guard shell.hasPrefix("/"), isExecutableRegularFile(atPath: shell) else { return "" }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shell)
        proc.arguments = ["-lc", "printf '\(loginShellBegin)%s\(loginShellEnd)' \"$PATH\""]
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        do { try proc.run() } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            return ""
        }
        try? outPipe.fileHandleForWriting.close()

        let readHandle = outPipe.fileHandleForReading
        let box = LockedDataBox(limit: maxLoginShellOutputBytes)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { try? readHandle.close(); group.leave() }
            while let chunk = (try? readHandle.read(upToCount: 8192)) ?? nil, !chunk.isEmpty {
                if !box.append(chunk) { if proc.isRunning { proc.terminate() }; break }
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + loginShellTimeoutSeconds)
        timer.setEventHandler {
            guard proc.isRunning else { return }
            proc.terminate()
            let pid = proc.processIdentifier
            if pid > 0 {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                    if proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
                }
            }
        }
        timer.resume()
        proc.waitUntilExit()
        timer.cancel()
        _ = group.wait(timeout: .now() + 0.5)
        return extractSanitizedShellPATH(from: String(decoding: box.snapshot(), as: UTF8.self))
    }

    private static func deduplicatedPATH(_ rawEntries: [String]) -> String {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawEntries {
            guard result.count < maxPathEntries else { break }
            let cleaned = sanitizePathEntry(raw)
            if !cleaned.isEmpty, seen.insert(cleaned).inserted { result.append(cleaned) }
        }
        return result.joined(separator: ":")
    }

    private static func sanitizePathEntry(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasControlChars(trimmed) else { return "" }
        let std = (trimmed as NSString).standardizingPath
        return std == "." && trimmed != "." ? "" : std
    }

    private static func hasControlChars(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

private struct ParsedSemver: Comparable, Sendable {
    let major: Int, minor: Int, patch: Int, prerelease: String

    static func parse(_ raw: String) -> ParsedSemver? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let plus = s.firstIndex(of: "+") { s = String(s[..<plus]) }
        var pre = ""
        if let dash = s.firstIndex(of: "-") {
            pre = String(s[s.index(after: dash)...])
            s = String(s[..<dash])
            guard !pre.isEmpty else { return nil }
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var nums = [0, 0, 0]
        for (i, p) in parts.enumerated() {
            guard !p.isEmpty, p.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                  let v = Int(p), v >= 0 else { return nil }
            nums[i] = v
        }
        return ParsedSemver(major: nums[0], minor: nums[1], patch: nums[2], prerelease: pre)
    }

    static func < (lhs: ParsedSemver, rhs: ParsedSemver) -> Bool {
        if (lhs.major, lhs.minor, lhs.patch) != (rhs.major, rhs.minor, rhs.patch) {
            return (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
        if lhs.prerelease == rhs.prerelease { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        let aParts = lhs.prerelease.split(separator: ".", omittingEmptySubsequences: false)
        let bParts = rhs.prerelease.split(separator: ".", omittingEmptySubsequences: false)
        for (a, b) in zip(aParts, bParts) where a != b {
            switch (Int(a), Int(b)) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
        return aParts.count < bParts.count
    }
}

private final class LoginShellPATHCache: @unchecked Sendable {
    private let probeLock = NSLock()
    private let lock = NSLock()
    private var key: String?
    private var cached = ""

    func value(forKey targetKey: String, compute: () -> String) -> String {
        if let hit = lock.withLock({ key == targetKey ? cached : nil }) { return hit }
        probeLock.lock()
        defer { probeLock.unlock() }
        if let hit = lock.withLock({ key == targetKey ? cached : nil }) { return hit }
        let fresh = compute()
        lock.withLock { key = targetKey; cached = fresh }
        return fresh
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()
    init(limit: Int) { self.limit = limit }
    func append(_ chunk: Data) -> Bool {
        lock.withLock {
            let rem = limit - storage.count
            if chunk.count <= rem { storage.append(chunk); return true }
            if rem > 0 { storage.append(chunk.prefix(rem)) }
            return false
        }
    }
    func snapshot() -> Data { lock.withLock { storage } }
}
#endif
