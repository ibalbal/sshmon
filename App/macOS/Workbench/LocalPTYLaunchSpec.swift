import Foundation
import SSHMonCore

/// Stateless launch-specification builder for netd-hosted local PTY sessions (§13.5).
///
/// Guarantees:
/// - Plain default login shells (`~` + no explicit command/env/hook injection) produce
///   `requiresManagedCreate == false` so they open directly via `ConnectionService.openPTY(.local, resume: nil)`.
/// - Explicit commands preserve exact argv boundaries (`command` + `args`, never concatenating args into `command`).
/// - Never copies full App environment, never overrides proxy vars (N10), and strips forbidden loader/shell
///   keys and hook secrets (`injectHookEnv` lets `netd` inject broker env directly without crossing App memory).
enum LocalPTYLaunchSpec {
    static let defaultTerm = "xterm-256color"

    static func resolveLoginShell(environment: [String: String]) -> String {
        if let raw = environment["SHELL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"),
           FileManager.default.isExecutableFile(atPath: raw) {
            return raw
        }
        for candidate in ["/bin/zsh", "/bin/bash", "/bin/sh"] where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/bin/sh"
    }

    static func resolveWorkingDirectory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = NSHomeDirectory()
        if trimmed.isEmpty || trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            return URL(fileURLWithPath: home).appendingPathComponent(suffix).standardizedFileURL.path
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        let base = FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: base).appendingPathComponent(trimmed).standardizedFileURL.path
    }

    static func resolveCommandSpec(shellPath: String, command: String?) -> (command: String?, args: [String]) {
        guard let trimmed = command?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return (nil, [])
        }
        return (shellPath, ["-l", "-i", "-c", trimmed])
    }

    /// Returns only explicit minimal overrides that pass §13.5 allow/deny checks and preserve
    /// the daemon's native proxy environment (N10) while keeping hook secrets out of App memory.
    static func sanitizeEnvOverrides(_ raw: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in raw.keys.sorted() {
            guard result.count < AirTTYLocalPTYLaunchRequest.maxEnvCount else { break }
            guard let value = raw[key] else { continue }
            guard isValidEnvKey(key),
                  !AirTTYLocalPTYLaunchRequest.isForbiddenEnvKey(key),
                  !value.contains("\0"),
                  value.utf8.count <= AirTTYLocalPTYLaunchRequest.maxEnvValueBytes else {
                continue
            }
            result[key] = value
        }
        return result
    }

    /// Builds non-secret session metadata labels (including `agentKind` so `ptyhost` selects the 2 MiB agent ring).
    /// `paneId` names the pane the PTY belongs to: a pane can later join another tab, so the
    /// launch-time label never names a tab.
    static func buildLabels(
        sessionID: TerminalPaneID,
        agentKind: WorkbenchAgentKind?,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var labels: [String: String] = [
            "paneId": sessionID.uuidString,
            "node": "local"
        ]
        if let agentKind {
            labels["agentKind"] = agentKind.canonicalKind.rawValue
        }
        for key in extra.keys.sorted() {
            guard labels.count < AirTTYLocalPTYLaunchRequest.maxLabelsCount else { break }
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty,
                  trimmedKey.utf8.count <= AirTTYLocalPTYLaunchRequest.maxLabelKeyBytes,
                  !AirTTYLocalPTYLaunchRequest.isSecretBearingLabelKey(trimmedKey),
                  !containsControlChar(trimmedKey),
                  let value = extra[key],
                  value.utf8.count <= AirTTYLocalPTYLaunchRequest.maxLabelValueBytes,
                  !containsControlChar(value) else {
                continue
            }
            labels[trimmedKey] = value
        }
        return labels
    }

    static func buildRequest(
        sessionID: TerminalPaneID,
        launchRequest: WorkbenchLaunchRequest,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        additionalEnv: [String: String] = [:],
        injectHookEnv: Bool = false,
        term: String = defaultTerm,
        size: TerminalSize = TerminalSize(cols: 80, rows: 24),
        extraLabels: [String: String] = [:]
    ) -> AirTTYLocalPTYLaunchRequest {
        let normalizedDir = launchRequest.normalizedDirectory
        let cwd: String? = (normalizedDir.isEmpty || normalizedDir == "~")
            ? nil
            : resolveWorkingDirectory(normalizedDir)
        let shellPath = resolveLoginShell(environment: environment)
        let spec = resolveCommandSpec(shellPath: shellPath, command: launchRequest.resolvedCommand)
        let agentKind = launchRequest.preset.agentKind
            ?? launchRequest.resolvedCommand.flatMap { inferAgentKind(from: $0) }
        var mergedEnv = additionalEnv
        if injectHookEnv, mergedEnv["AIRTTY_WORKSPACE_ROOT"] == nil {
            mergedEnv["AIRTTY_WORKSPACE_ROOT"] = resolveWorkingDirectory(normalizedDir)
        }
        return AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID.rawValue,
            cwd: cwd,
            command: spec.command,
            args: spec.args,
            env: sanitizeEnvOverrides(mergedEnv),
            injectHookEnv: injectHookEnv,
            term: term,
            size: clampedSize(size),
            labels: buildLabels(sessionID: sessionID, agentKind: agentKind, extra: extraLabels)
        )
    }

    static func buildExecutableRequest(
        sessionID: TerminalPaneID,
        cwd: String?,
        executablePath: String,
        args: [String],
        additionalEnv: [String: String] = [:],
        injectHookEnv: Bool = false,
        term: String = defaultTerm,
        size: TerminalSize = TerminalSize(cols: 80, rows: 24),
        agentKind: WorkbenchAgentKind? = nil,
        extraLabels: [String: String] = [:]
    ) -> AirTTYLocalPTYLaunchRequest {
        let resolvedCwd: String? = cwd.flatMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : resolveWorkingDirectory(trimmed)
        }
        var mergedEnv = additionalEnv
        if injectHookEnv, mergedEnv["AIRTTY_WORKSPACE_ROOT"] == nil {
            mergedEnv["AIRTTY_WORKSPACE_ROOT"] = resolvedCwd ?? NSHomeDirectory()
        }
        return AirTTYLocalPTYLaunchRequest(
            sessionID: sessionID.rawValue,
            cwd: resolvedCwd,
            command: executablePath.trimmingCharacters(in: .whitespacesAndNewlines),
            args: args,
            env: sanitizeEnvOverrides(mergedEnv),
            injectHookEnv: injectHookEnv,
            term: term,
            size: clampedSize(size),
            labels: buildLabels(sessionID: sessionID, agentKind: agentKind, extra: extraLabels)
        )
    }

    static func inferAgentKind(from command: String) -> WorkbenchAgentKind? {
        let lower = command.lowercased()
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        if lower.contains("gemini") { return .gemini }
        if lower.contains("opencode") { return .opencode }
        if lower == "agy" || lower.hasPrefix("agy ") || lower.contains("antigravity") { return .agy }
        return nil
    }

    private static func clampedSize(_ size: TerminalSize) -> TerminalSize {
        TerminalSize(
            cols: min(AirTTYLocalPTYLaunchRequest.maxColumns, max(2, size.cols)),
            rows: min(AirTTYLocalPTYLaunchRequest.maxRows, max(1, size.rows))
        )
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard !bytes.isEmpty, bytes.count <= AirTTYLocalPTYLaunchRequest.maxEnvKeyBytes else { return false }
        let first = bytes[0]
        guard (65...90).contains(first) || (97...122).contains(first) || first == 95 else { return false }
        return bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
        }
    }

    private static func containsControlChar(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}
