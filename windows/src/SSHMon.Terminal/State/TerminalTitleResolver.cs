using System.Text;
using System.Text.RegularExpressions;

namespace SSHMon.Terminal.State;

public enum OscTitleActivityHint
{
    None = 0,
    Idle = 1,
    Busy = 2
}

/// <summary>
/// Resolves OSC 0/1/2 window/icon titles, AI CLI spinner/idle glyphs, submitted command summaries,
/// and sensitive-content filtering aligned 1:1 with macOS SSH Mon 0a7db58.
/// </summary>
public static partial class TerminalTitleResolver
{
    public const int MaxActiveCommandLength = 42;

    private static readonly HashSet<string> IdleShellNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "bash", "-bash", "zsh", "-zsh", "sh", "-sh", "fish", "-fish", "login", "pwsh", "powershell", "cmd"
    };

    private static readonly HashSet<string> RuntimeNoiseNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "node", "bun", "deno", "npm", "npx", "pnpm", "pnpx", "yarn", "uv", "uvx", "tsx",
        "python", "python3", "tmux", "screen", "ssh"
    };

    private static readonly HashSet<string> GenericCliTitles = new(StringComparer.OrdinalIgnoreCase)
    {
        "claude", "claude code", "anthropic claude",
        "codex", "openai codex", "codex cli",
        "gemini", "gemini cli", "google gemini",
        "aider", "opencode", "oc", "qwen", "qwen code",
        "cursor", "cursor-agent", "goose", "amp", "cline", "droid",
        "ai", "ai 终端", "ai 新会话",
        "new session", "untitled", "session",
        "ready", "thinking", "thinking...", "thinking…",
        "working", "working...", "working…",
        "busy", "busy...", "busy…",
        "action required"
    };

    private static readonly string[] GenericCliPrefixes =
    {
        "ready (", "thinking (", "working (", "working... (", "working… (", "busy (", "action required (",
        "claude (", "claude code (", "claude code - ", "claude code — ",
        "codex (", "codex - ", "codex — ",
        "gemini (", "gemini - ", "gemini — ", "gemini cli (",
        "opencode (", "opencode - ", "opencode — "
    };

    private static readonly string[] ChromeMarkers =
    {
        "bypass permissions", "shift+tab", "for shortcuts", "esc to ",
        "ctrl+", "cmd+", "opt+", "context left", "auto-compact",
        "accept edits", "plan mode", "thinking off", "thinking on",
        "claude opus", "claude sonnet", "claude haiku",
        "type your message", "ask anything", "press enter to",
        "tab to cycle", "to toggle"
    };

    private static readonly string[] SensitiveMarkers =
    {
        "password", "passphrase", "api key", "api_key", "apikey",
        "sk-", "token", "verification code", "one-time", "otp",
        "secret", "pin:", "密码", "口令", "验证码"
    };

    private static readonly HashSet<string> InstantBuiltins = new(StringComparer.OrdinalIgnoreCase)
    {
        "cd", "pwd", "clear", "cls", "reset", "exit", "logout", "true", "false"
    };

    private static readonly HashSet<string> RejectedTopicWords = new(StringComparer.OrdinalIgnoreCase)
    {
        "exit", "quit", ":q", ":qa", ":wq", "logout", "y", "yes", "n", "no"
    };

    private static readonly HashSet<int> SpinnerScalarPrefixes = new()
    {
        0x2733, 0x2731, 0x25C7, 0x270B, // ✳, ✱, ◇, ✋
        0x2726, 0x2727, 0x2736, 0x273B, 0x273D, 0x2722, // ✦, ✧, ✶, ✻, ✽, ✢
        0x23F3, 0x231B, 0x1F504, 0x23F2, // ⏳, ⌛, 🔄, ⏲
        0x23F5, 0x23F8, // ⏵, ⏸
        0x00B7, 0x2022, 0xFE0E, 0xFE0F // ·, •, VS15, VS16
    };

    private static readonly char[] BoxAndSpaceChars =
        { '│', '┃', '▏', '╭', '╮', '╰', '╯', '─', '━', '═', '╌', '╍', '┄', '┅', '┈', '┉', '▀', '▄', '█', '░', '▒', '▓', ' ', '\t', '\r', '\n' };

    [GeneratedRegex(@"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])", RegexOptions.Compiled)]
    private static partial Regex AnsiEscapeRegex();

    [GeneratedRegex(@"^[^@\s]+@[^:\s]+[:\s]+", RegexOptions.Compiled)]
    private static partial Regex UserAtHostPrefixRegex();

    [GeneratedRegex(@"^v?\d+\.\d+(?:\.\d+)*(?:[-+][a-z0-9._-]+)?$", RegexOptions.Compiled | RegexOptions.IgnoreCase)]
    private static partial Regex SemverRegex();

    [GeneratedRegex(@"^[^\n]*?[\$#%>]\s+", RegexOptions.Compiled)]
    private static partial Regex ShellPromptDelimiterRegex();

    [GeneratedRegex(@"^[A-Za-z]:[\\/]", RegexOptions.Compiled)]
    private static partial Regex WindowsDrivePathRegex();

    public static bool IsIdleShellName(string name) => IdleShellNames.Contains(name.Trim());

    public static bool IsWindowsDrivePath(string text) => WindowsDrivePathRegex().IsMatch(text);

    public static string SanitizeControlAndAnsi(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }

        string noAnsi = AnsiEscapeRegex().Replace(raw, string.Empty);
        var sb = new StringBuilder(noAnsi.Length);
        foreach (char c in noAnsi)
        {
            if (c >= 0x20 && c != 0x7F)
            {
                sb.Append(c);
            }
            else if (c == '\t')
            {
                sb.Append(' ');
            }
        }
        return sb.ToString().Trim();
    }

    public static bool ContainsSensitiveContent(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }

        string lower = raw.ToLowerInvariant();
        foreach (string marker in SensitiveMarkers)
        {
            if (lower.Contains(marker, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    public static string StripUserAtHostPrefix(string raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }
        return UserAtHostPrefixRegex().Replace(raw, string.Empty).Trim();
    }

    public static (string PathPart, string CmdPart)? SplitCompositePathAndCommand(string body)
    {
        foreach (string sep in new[] { " — ", " - ", ": " })
        {
            int idx = body.IndexOf(sep, StringComparison.Ordinal);
            if (idx > 0)
            {
                string candidatePath = body[..idx].Trim();
                string candidateCmd = body[(idx + sep.Length)..].Trim();
                if (!string.IsNullOrEmpty(candidatePath) && !candidatePath.Contains(" -", StringComparison.Ordinal))
                {
                    return (candidatePath, candidateCmd);
                }
            }
        }
        return null;
    }

    public static OscTitleActivityHint ClassifyAiOscTitle(string rawBody)
    {
        if (string.IsNullOrWhiteSpace(rawBody))
        {
            return OscTitleActivityHint.None;
        }

        string trimmed = rawBody.TrimStart();
        if (trimmed.Length > 0 && Rune.TryGetRuneAt(trimmed, 0, out var firstRune))
        {
            int v = firstRune.Value;
            // Leading Idle / Waiting AI Glyph (`✳` Claude Code idle, `✱`, `◇` Gemini Ready, `✋` Gemini Action Required)
            if (v is 0x2733 or 0x2731 or 0x25C7 or 0x270B)
            {
                return OscTitleActivityHint.Idle;
            }

            // Leading Busy AI Glyph (`◐`..`◕`, `◴`..`◷`, Braille `U+2800..U+28FF`, `✦✧✶✻✽✢`, `⏳⌛🔄⏲`)
            if ((v >= 0x25D0 && v <= 0x25D5) ||
                (v >= 0x25F4 && v <= 0x25F7) ||
                (v >= 0x2800 && v <= 0x28FF) ||
                v is 0x2726 or 0x2727 or 0x2736 or 0x273B or 0x273D or 0x2722 or 0x23F3 or 0x231B or 0x1F504 or 0x23F2)
            {
                return OscTitleActivityHint.Busy;
            }
        }

        if (rawBody.Contains(" - Ready", StringComparison.Ordinal) ||
            rawBody.Contains("Action Required", StringComparison.Ordinal) ||
            rawBody.Equals("Ready", StringComparison.OrdinalIgnoreCase))
        {
            return OscTitleActivityHint.Idle;
        }

        string lower = rawBody.ToLowerInvariant();
        if (lower.Contains("working...", StringComparison.Ordinal) ||
            lower.Contains("working…", StringComparison.Ordinal))
        {
            return OscTitleActivityHint.Busy;
        }

        return OscTitleActivityHint.None;
    }

    public static string StripLeadingCliSpinnerPrefix(string raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }

        int idx = 0;
        while (idx < raw.Length && Rune.TryGetRuneAt(raw, idx, out var rune))
        {
            int v = rune.Value;
            bool isSkippable = Rune.IsWhiteSpace(rune)
                || SpinnerScalarPrefixes.Contains(v)
                || (v >= 0x25D0 && v <= 0x25D5)
                || (v >= 0x25F4 && v <= 0x25F7)
                || (v >= 0x2800 && v <= 0x28FF);

            if (!isSkippable)
            {
                break;
            }
            idx += rune.Utf16SequenceLength;
        }

        string sub = raw[idx..];
        if (sub.StartsWith("- ", StringComparison.Ordinal) ||
            sub.StartsWith("— ", StringComparison.Ordinal) ||
            sub.StartsWith("| ", StringComparison.Ordinal))
        {
            sub = sub[2..].TrimStart();
        }

        // OpenCode emits `OC | <session title>`
        if (sub.StartsWith("oc | ", StringComparison.OrdinalIgnoreCase))
        {
            sub = sub[5..].TrimStart();
        }
        else if (sub.StartsWith("oc |", StringComparison.OrdinalIgnoreCase))
        {
            sub = sub[4..].TrimStart();
        }

        return sub.Trim();
    }

    public static bool IsRuntimeOrVersionNoise(string raw)
    {
        string trimmed = raw.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return true;
        }

        if (RuntimeNoiseNames.Contains(trimmed))
        {
            return true;
        }

        if (SemverRegex().IsMatch(trimmed))
        {
            return true;
        }

        string lower = trimmed.ToLowerInvariant();
        foreach (string shell in IdleShellNames)
        {
            if (lower.StartsWith($"{shell} (", StringComparison.Ordinal) ||
                lower.StartsWith($"{shell} - ", StringComparison.Ordinal) ||
                lower.StartsWith($"{shell} — ", StringComparison.Ordinal))
            {
                return true;
            }
        }

        return false;
    }

    public static bool IsKnownAiCliTitle(string raw)
    {
        string trimmed = raw.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return false;
        }

        if (ClassifyAiOscTitle(trimmed) != OscTitleActivityHint.None)
        {
            return true;
        }

        string lower = trimmed.ToLowerInvariant();
        if (lower.StartsWith("oc |", StringComparison.Ordinal) ||
            lower.StartsWith("opencode", StringComparison.Ordinal) ||
            lower.StartsWith("claude", StringComparison.Ordinal) ||
            lower.StartsWith("codex", StringComparison.Ordinal) ||
            lower.StartsWith("gemini", StringComparison.Ordinal) ||
            lower.StartsWith("aider", StringComparison.Ordinal) ||
            lower.StartsWith("qwen code", StringComparison.Ordinal) ||
            lower.StartsWith("cursor-agent", StringComparison.Ordinal))
        {
            return true;
        }

        return IsInteractiveCliCommand(trimmed);
    }

    public static bool LooksLikeTuiStatusOrChrome(string raw)
    {
        string stripped = SanitizeControlAndAnsi(raw).Trim(BoxAndSpaceChars);
        if (string.IsNullOrEmpty(stripped))
        {
            return true;
        }

        if (Rune.TryGetRuneAt(stripped, 0, out var first))
        {
            int v = first.Value;
            if (v is 0x23F5 or 0x23F8 or 0x25B6 or 0x25AA or 0x2022 or 0x00B7 ||
                (v >= 0x2800 && v <= 0x28FF))
            {
                return true;
            }
        }

        string lower = stripped.ToLowerInvariant();
        foreach (string marker in ChromeMarkers)
        {
            if (lower.Contains(marker, StringComparison.Ordinal))
            {
                return true;
            }
        }

        if (lower.StartsWith("try \"", StringComparison.Ordinal) ||
            lower.StartsWith("try '", StringComparison.Ordinal) ||
            lower.StartsWith("tip:", StringComparison.Ordinal) ||
            lower.StartsWith("? for ", StringComparison.Ordinal))
        {
            return true;
        }

        return false;
    }

    public static bool IsGenericInteractiveCliTitle(string raw)
    {
        string normalized = StripLeadingCliSpinnerPrefix(raw).Trim();
        if (string.IsNullOrEmpty(normalized))
        {
            return true;
        }

        if (IsRuntimeOrVersionNoise(normalized) || LooksLikeTuiStatusOrChrome(normalized))
        {
            return true;
        }

        if (GenericCliTitles.Contains(normalized))
        {
            return true;
        }

        string lower = normalized.ToLowerInvariant();
        foreach (string prefix in GenericCliPrefixes)
        {
            if (lower.StartsWith(prefix, StringComparison.Ordinal))
            {
                return true;
            }
        }

        return IsInteractiveCliCommand(normalized);
    }

    public static (string? Topic, bool IsSessionReset) ExtractInteractiveCliPromptTopic(
        string rawRow,
        bool requirePromptMarker = false)
    {
        string boxStripped = SanitizeControlAndAnsi(rawRow).Trim(BoxAndSpaceChars);
        if (string.IsNullOrEmpty(boxStripped) || LooksLikeTuiStatusOrChrome(boxStripped))
        {
            return (null, false);
        }

        if (ContainsSensitiveContent(boxStripped))
        {
            return (null, false);
        }

        string candidate;
        char first = boxStripped[0];
        if (first is '❯' or '›' or '➜' or '>' or 'λ')
        {
            candidate = boxStripped.TrimStart('❯', '›', '➜', '>', 'λ', ' ', '\t');
        }
        else if (first is '?' or '*' && (boxStripped.Length == 1 || char.IsWhiteSpace(boxStripped[1])))
        {
            candidate = boxStripped[1..].TrimStart();
        }
        else if (ExtractCommandAfterPrompt(boxStripped) is { } afterPrompt)
        {
            candidate = afterPrompt;
        }
        else if (requirePromptMarker)
        {
            return (null, false);
        }
        else
        {
            candidate = boxStripped;
        }

        candidate = candidate.Trim(BoxAndSpaceChars);
        if (string.IsNullOrEmpty(candidate) || LooksLikeTuiStatusOrChrome(candidate))
        {
            return (null, false);
        }

        char last = candidate[^1];
        if (last is '❯' or '›' or '➜' or '>' or 'λ' or '$' or '#' or '%' && !candidate.Contains(' '))
        {
            return (null, false);
        }

        if (candidate.StartsWith('/'))
        {
            string cmdWord = candidate.Split(' ', StringSplitOptions.RemoveEmptyEntries)[0].ToLowerInvariant();
            if (cmdWord is "/clear" or "/new" or "/reset")
            {
                return (null, true);
            }
            return (null, false);
        }

        if (candidate.StartsWith('!'))
        {
            return (null, false);
        }

        string normalized = string.Join(' ', candidate.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        if (string.IsNullOrEmpty(normalized) || RejectedTopicWords.Contains(normalized))
        {
            return (null, false);
        }

        if (normalized.All(char.IsDigit))
        {
            return (null, false);
        }

        if (normalized.Length == 1 && normalized[0] < 0x80)
        {
            return (null, false);
        }

        if (IsGenericInteractiveCliTitle(normalized))
        {
            return (null, false);
        }

        return (Truncate(normalized, MaxActiveCommandLength), false);
    }

    public static bool IsInteractiveCliCommand(string rawCommandLine)
    {
        if (string.IsNullOrWhiteSpace(rawCommandLine))
        {
            return false;
        }

        string[] segments = rawCommandLine
            .Replace("&&", "\n", StringComparison.Ordinal)
            .Replace(";", "\n", StringComparison.Ordinal)
            .Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        if (segments.Length == 0)
        {
            return false;
        }

        var words = ParseShellWords(segments[^1]);
        if (words.Count == 0)
        {
            return false;
        }

        int idx = 0;
        while (idx < words.Count)
        {
            string tok = words[idx];
            if (IsEnvAssignment(tok))
            {
                idx++;
                continue;
            }

            string baseName = GetLastPathComponent(tok).ToLowerInvariant();
            if (baseName == "env")
            {
                idx++;
                while (idx < words.Count)
                {
                    string arg = words[idx];
                    if (arg == "--") { idx++; break; }
                    if (arg is "-u" or "-C" or "-S") { idx += 2; continue; }
                    if (arg.StartsWith('-') || IsEnvAssignment(arg)) { idx++; continue; }
                    break;
                }
                continue;
            }
            if (baseName == "sudo")
            {
                idx++;
                while (idx < words.Count)
                {
                    string arg = words[idx];
                    if (arg == "--") { idx++; break; }
                    if (arg is "-u" or "-g" or "-C" or "-D" or "-h" or "-p" or "-R" or "-T" or "-U") { idx += 2; continue; }
                    if (arg.StartsWith('-')) { idx++; continue; }
                    break;
                }
                continue;
            }
            if (baseName is "command" or "exec" or "time")
            {
                idx++;
                while (idx < words.Count && words[idx].StartsWith('-'))
                {
                    if (words[idx] == "--") { idx++; break; }
                    idx++;
                }
                continue;
            }
            if (baseName is "npx" or "bunx" or "uvx" or "pnpx")
            {
                idx++;
                while (idx < words.Count)
                {
                    string arg = words[idx];
                    if (arg == "--") { idx++; break; }
                    if (arg is "-p" or "--package" or "--from") { idx += 2; continue; }
                    if (arg.StartsWith('-')) { idx++; continue; }
                    break;
                }
                continue;
            }
            break;
        }

        if (idx >= words.Count)
        {
            return false;
        }

        string rawExec = GetLastPathComponent(words[idx]).ToLowerInvariant();
        int atIdx = rawExec.IndexOf('@');
        string execName = atIdx > 0 ? rawExec[..atIdx] : rawExec;
        var args = words.Skip(idx + 1).ToList();
        var lowerArgs = args.Select(a => a.ToLowerInvariant()).ToList();

        if (lowerArgs.Any(a => a is "-v" or "--version" or "-h" or "--help"))
        {
            return false;
        }

        return execName switch
        {
            "claude" or "claude-code" => !lowerArgs.Any(a => a is "-p" or "--print" || a.StartsWith("--print=", StringComparison.Ordinal)),
            "gemini" or "gemini-cli" => !lowerArgs.Any(a => a is "-p" or "--prompt" || a.StartsWith("--prompt=", StringComparison.Ordinal)),
            "codex" => !lowerArgs.Any(a => a is "exec" or "-q" or "--quiet"),
            "opencode" or "opencode-ai" => lowerArgs.FirstOrDefault() != "run",
            "aider" or "aider-chat" => true,
            "python" or "python3" or "ipython" => lowerArgs.Count == 0 || lowerArgs.Contains("-i"),
            "node" => lowerArgs.Count == 0 || lowerArgs.Contains("-i") || lowerArgs.Contains("--interactive"),
            "deno" => lowerArgs.Count == 0 || lowerArgs[0] == "repl",
            "psql" => !lowerArgs.Any(a => a is "-c" or "--command" or "-f" or "--file"),
            "mysql" => !lowerArgs.Any(a => a is "-e" or "--execute"),
            "sqlite3" => !lowerArgs.Contains("-batch") && !lowerArgs.Contains("-cmd") && args.Count(a => !a.StartsWith('-')) <= 1,
            "mongosh" => !lowerArgs.Any(a => a is "--eval" or "--file" || a.EndsWith(".js", StringComparison.Ordinal)),
            "lldb" or "gdb" => !lowerArgs.Contains("--batch") && !lowerArgs.Contains("-batch"),
            _ => false
        };
    }

    public static string? ExtractCommandAfterPrompt(string rawRow)
    {
        string sanitized = SanitizeControlAndAnsi(rawRow);
        if (string.IsNullOrEmpty(sanitized) || ContainsSensitiveContent(sanitized))
        {
            return null;
        }

        int lastGlyph = sanitized.LastIndexOfAny(new[] { '❯', '➜', 'λ', '›' });
        if (lastGlyph >= 0)
        {
            string candidate = sanitized[(lastGlyph + 1)..].Trim();
            return string.IsNullOrEmpty(candidate) ? null : candidate;
        }

        var match = ShellPromptDelimiterRegex().Match(sanitized);
        if (match.Success)
        {
            string candidate = sanitized[(match.Index + match.Length)..].Trim();
            return string.IsNullOrEmpty(candidate) ? null : candidate;
        }

        return null;
    }

    public static string? ExtractCommandSummary(string rawRow)
    {
        string sanitized = SanitizeControlAndAnsi(rawRow);
        if (string.IsNullOrEmpty(sanitized) || ContainsSensitiveContent(sanitized))
        {
            return null;
        }

        string candidate;
        int lastGlyph = sanitized.LastIndexOfAny(new[] { '❯', '➜', 'λ', '›' });
        if (lastGlyph >= 0)
        {
            candidate = sanitized[(lastGlyph + 1)..].Trim();
        }
        else
        {
            var match = ShellPromptDelimiterRegex().Match(sanitized);
            if (match.Success)
            {
                candidate = sanitized[(match.Index + match.Length)..].Trim();
            }
            else if (sanitized.EndsWith('$') || sanitized.EndsWith('#') || sanitized.EndsWith('%') || sanitized.EndsWith('>'))
            {
                return null;
            }
            else
            {
                candidate = sanitized;
            }
        }

        if (string.IsNullOrEmpty(candidate))
        {
            return null;
        }

        string[] tokens = candidate.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (tokens.Length == 0)
        {
            return null;
        }

        string executable = GetLastPathComponent(tokens[0]).ToLowerInvariant();
        if (InstantBuiltins.Contains(executable))
        {
            return null;
        }

        var normalizedTokens = tokens.Take(4).Select(t =>
            t.StartsWith('/') && t.Length > 16 ? GetLastPathComponent(t) : t);

        string summary = string.Join(' ', normalizedTokens);
        return Truncate(summary, MaxActiveCommandLength);
    }

    public static List<string> ParseShellWords(string input)
    {
        var words = new List<string>();
        var current = new StringBuilder();
        bool inSingle = false;
        bool inDouble = false;
        bool escaped = false;

        foreach (char ch in input)
        {
            if (escaped)
            {
                current.Append(ch);
                escaped = false;
                continue;
            }

            if (ch == '\\' && !inSingle)
            {
                escaped = true;
                continue;
            }

            if (ch == '\'' && !inDouble)
            {
                inSingle = !inSingle;
                continue;
            }

            if (ch == '"' && !inSingle)
            {
                inDouble = !inDouble;
                continue;
            }

            if (char.IsWhiteSpace(ch) && !inSingle && !inDouble)
            {
                if (current.Length > 0)
                {
                    words.Add(current.ToString());
                    current.Clear();
                }
                continue;
            }

            current.Append(ch);
        }

        if (current.Length > 0)
        {
            words.Add(current.ToString());
        }

        return words;
    }

    private static bool IsEnvAssignment(string token)
    {
        if (token.StartsWith('-'))
        {
            return false;
        }
        int eq = token.IndexOf('=');
        if (eq <= 0)
        {
            return false;
        }
        for (int i = 0; i < eq; i++)
        {
            char c = token[i];
            if (!char.IsLetterOrDigit(c) && c != '_')
            {
                return false;
            }
        }
        return true;
    }

    public static string GetLastPathComponent(string path)
    {
        if (string.IsNullOrEmpty(path))
        {
            return string.Empty;
        }
        string trimmed = path.TrimEnd('/', '\\');
        int idx = trimmed.LastIndexOfAny(new[] { '/', '\\' });
        return idx >= 0 ? trimmed[(idx + 1)..] : trimmed;
    }

    public static string Truncate(string s, int maxLen)
    {
        if (string.IsNullOrEmpty(s) || maxLen <= 0)
        {
            return string.Empty;
        }
        if (s.Length <= maxLen)
        {
            return s;
        }

        int cut = maxLen;
        if (cut > 0 && char.IsHighSurrogate(s[cut - 1]))
        {
            cut--;
        }
        return s[..cut];
    }
}
