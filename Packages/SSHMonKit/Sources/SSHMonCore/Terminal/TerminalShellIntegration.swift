import Foundation

/// Opt-in persistent remote session multiplexer mode (`tmux` / `zellij`) so standard SSH reconnects reattach cleanly without `SIGHUP`.
public enum TerminalPersistentSessionMode: String, Codable, CaseIterable, Sendable {
    case off
    case tmux
    case zellij
    case auto

    public var title: String {
        switch self {
        case .off: return "关闭（普通 SSH Shell）"
        case .tmux: return "自动接入 tmux 会话"
        case .zellij: return "自动接入 zellij 会话"
        case .auto: return "智能优先 tmux / 备选 zellij"
        }
    }

    public var shortBadge: String? {
        switch self {
        case .off: return nil
        case .tmux: return "tmux"
        case .zellij: return "zellij"
        case .auto: return "tmux/zellij"
        }
    }
}

/// Zero-file-pollution OSC 133 + OSC 7 shell integration bootstrap & persistent multiplexer session builders.
public enum TerminalShellIntegration {
    public enum ShellKind: String, CaseIterable, Sendable {
        case auto
        case zsh
        case bash
        case fish
    }

    public nonisolated static let persistentModeStoragePrefix = "terminal.persistentSessionMode.v1."
    public nonisolated static let globalPersistentModeKey = "terminal.persistentSessionMode.default.v1"

    public nonisolated static func preferredPersistentSessionMode(
        for serverID: UUID? = nil,
        defaults: UserDefaults? = .standard
    ) -> TerminalPersistentSessionMode {
        if let serverID,
           let perServerRaw = defaults?.string(forKey: persistentModeStoragePrefix + serverID.uuidString.lowercased()),
           let mode = TerminalPersistentSessionMode(rawValue: perServerRaw) {
            return mode
        }
        if let globalRaw = defaults?.string(forKey: globalPersistentModeKey),
           let mode = TerminalPersistentSessionMode(rawValue: globalRaw) {
            return mode
        }
        return .off
    }

    public nonisolated static func savePreferredPersistentSessionMode(
        _ mode: TerminalPersistentSessionMode,
        for serverID: UUID? = nil,
        defaults: UserDefaults? = .standard
    ) {
        if let serverID {
            defaults?.set(mode.rawValue, forKey: persistentModeStoragePrefix + serverID.uuidString.lowercased())
        } else {
            defaults?.set(mode.rawValue, forKey: globalPersistentModeKey)
        }
    }

    public nonisolated static func clearServerPersistentSessionOverride(
        for serverID: UUID,
        defaults: UserDefaults? = .standard
    ) {
        defaults?.removeObject(forKey: persistentModeStoragePrefix + serverID.uuidString.lowercased())
    }

    /// Deterministic safe multiplexer session name (`[a-zA-Z0-9_-]`) for a tab/split slot so reconnects reattach cleanly.
    public nonisolated static func sanitizedSessionName(
        basePrefix: String = "sshmon",
        instanceNumber: Int = 1,
        paneSlot: Int = 0
    ) -> String {
        let safePrefix = String(basePrefix.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }.prefix(20))
        let prefix = safePrefix.isEmpty ? "sshmon" : safePrefix
        let tabIndex = max(1, instanceNumber)
        if paneSlot > 0 {
            return "\(prefix)-\(tabIndex)-p\(paneSlot)"
        }
        return "\(prefix)-\(tabIndex)"
    }

    /// Builds a safe, single-line shell command that attaches or creates a persistent `tmux` / `zellij` session
    /// without touching remote rc files, optionally changing to `initialDirectory` first.
    public nonisolated static func buildPersistentAttachCommand(
        mode: TerminalPersistentSessionMode,
        sessionName: String,
        initialDirectory: String? = nil
    ) -> String? {
        guard mode != .off else { return nil }
        let safeName = sanitizedRawSessionIdentifier(sessionName)
        let quotedName = "'" + safeName + "'"
        let cdPrefix: String = {
            guard let dir = initialDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !dir.isEmpty, dir != "~" else { return "" }
            let cleanDir = String(dir.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            if cleanDir.hasPrefix("~/") {
                let sub = String(cleanDir.dropFirst(2)).replacingOccurrences(of: "'", with: "'\\''")
                return "cd -- \"$HOME\"/'\(sub)' 2>/dev/null; "
            }
            let quotedDir = "'" + cleanDir.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "cd -- \(quotedDir) 2>/dev/null; "
        }()

        // Leading space prevents polluting bash/zsh command history when HISTCONTROL=ignorespace / HIST_IGNORE_SPACE is set.
        switch mode {
        case .off:
            return nil
        case .tmux:
            return " \(cdPrefix)if command -v tmux >/dev/null 2>&1; then tmux new-session -A -s \(quotedName); fi"
        case .zellij:
            return " \(cdPrefix)if command -v zellij >/dev/null 2>&1; then zellij attach --create \(quotedName); fi"
        case .auto:
            return " \(cdPrefix)if command -v tmux >/dev/null 2>&1; then tmux new-session -A -s \(quotedName); elif command -v zellij >/dev/null 2>&1; then zellij attach --create \(quotedName); fi"
        }
    }

    /// Builds an idempotent, zero-file-pollution shell integration hook that emits `OSC 133` (`A`/`B`/`C`/`D;exit`)
    /// and `OSC 7` (`file://$HOSTNAME$PWD`) across `zsh`, `bash` (using native `PS0` preexec), and `fish`.
    /// Never writes any dotfile on the remote machine.
    public nonisolated static func buildZeroInvasionBootstrapCommand(shell: ShellKind = .auto) -> String {
        switch shell {
        case .zsh:
            return " " + zshSnippet
        case .bash:
            return " " + bashSnippet
        case .fish:
            return " " + fishSnippet
        case .auto:
            // Wrap each shell's hook body inside single quotes and isolate each check with `;` so zsh, bash,
            // and fish never parse foreign shell grammar and `&&`/`||` precedence never leaks across branches.
            let quotedZsh = singleQuotedShellBody(zshSnippet)
            let quotedBash = singleQuotedShellBody(bashSnippet)
            let quotedFish = singleQuotedShellBody(fishSnippet)
            return " [ -n \"$ZSH_VERSION\" ] && eval \(quotedZsh);"
                + " [ -n \"$BASH_VERSION\" ] && eval \(quotedBash);"
                + " [ -n \"$FISH_VERSION\" ] && eval \(quotedFish); true"
        }
    }

    private nonisolated static func singleQuotedShellBody(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static let zshSnippet: String =
        #"if [ -z "${__SSHMON_OSC133:-}" ]; then __SSHMON_OSC133=1; "#
        + #"__sshmon_precmd() { local ec=$?; builtin printf "\033]133;D;%d\007\033]7;file://%s%s\007\033]133;A\007" "$ec" "${HOST:-localhost}" "$PWD"; }; "#
        + #"__sshmon_preexec() { builtin printf "\033]133;C\007"; }; "#
        + #"precmd_functions+=(__sshmon_precmd); preexec_functions+=(__sshmon_preexec); "#
        + #"PS1="${PS1}%{$(builtin printf "\033]133;B\007")%}"; fi"#

    private nonisolated static let bashSnippet: String =
        #"if [ -z "${__SSHMON_OSC133:-}" ]; then __SSHMON_OSC133=1; "#
        + #"__sshmon_prompt_cmd() { local ec=$?; builtin printf "\033]133;D;%d\007\033]7;file://%s%s\007\033]133;A\007" "$ec" "${HOSTNAME:-localhost}" "$PWD"; }; "#
        + #"PROMPT_COMMAND="__sshmon_prompt_cmd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"; "#
        + #"PS1="${PS1}\[\e]133;B\a\]"; PS0="\[\e]133;C\a\]${PS0:-}"; fi"#

    private nonisolated static let fishSnippet: String =
        #"if not set -q __SSHMON_OSC133; set -g __SSHMON_OSC133 1; "#
        + #"function __sshmon_prompt --on-event fish_prompt; set -l ec $status; printf "\033]133;D;%d\007\033]7;file://%s%s\007\033]133;A\007\033]133;B\007" $ec (hostname) "$PWD"; end; "#
        + #"function __sshmon_preexec --on-event fish_preexec; printf "\033]133;C\007"; end; end"#

    private nonisolated static func sanitizedRawSessionIdentifier(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }.prefix(48))
        return filtered.isEmpty ? "sshmon-1" : filtered
    }
}
