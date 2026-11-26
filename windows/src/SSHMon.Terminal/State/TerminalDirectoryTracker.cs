using System.Text.RegularExpressions;

namespace SSHMon.Terminal.State;

public enum TerminalDirectorySource
{
    Osc7 = 0,
    PromptRegex = 1,
    CdHeuristic = 2,
    ExternalSync = 3
}

public sealed class TerminalDirectoryChangedEventArgs : EventArgs
{
    public string Directory { get; }
    public string CompactDirectory { get; }
    public TerminalDirectorySource Source { get; }

    public TerminalDirectoryChangedEventArgs(string directory, string compactDirectory, TerminalDirectorySource source)
    {
        Directory = directory;
        CompactDirectory = compactDirectory;
        Source = source;
    }
}

/// <summary>
/// Three-tier local working-directory tracker for real-time SFTP following:
/// Tier 1: OSC 7 (`file://host/path`)
/// Tier 2: Prompt regex (Bash, Zsh, Powerlevel10k, PowerShell, CMD)
/// Tier 3: `cd` shell command lexical heuristic
/// </summary>
public sealed partial class TerminalDirectoryTracker
{
    private readonly object _lock = new();
    private string _username = string.Empty;
    private string _currentDirectory = string.Empty;
    private ulong _directoryChangeSequence;

    public string Username
    {
        get { lock (_lock) { return _username; } }
        set { lock (_lock) { _username = value ?? string.Empty; } }
    }

    public string CurrentDirectory
    {
        get { lock (_lock) { return _currentDirectory; } }
    }

    public string CompactDirectory
    {
        get
        {
            lock (_lock)
            {
                return ShortenDirectory(_currentDirectory, _username);
            }
        }
    }

    public ulong DirectoryChangeSequence
    {
        get { lock (_lock) { return _directoryChangeSequence; } }
    }

    public event EventHandler<TerminalDirectoryChangedEventArgs>? DirectoryChanged;

    [GeneratedRegex(@"^PS\s+([A-Za-z]:[\\/][^\r\n>]*?)>$", RegexOptions.Compiled)]
    private static partial Regex PowerShellPromptRegex();

    [GeneratedRegex(@"^([A-Za-z]:[\\/][^\r\n>]*?)>$", RegexOptions.Compiled)]
    private static partial Regex CmdPromptRegex();

    [GeneratedRegex(@"^\[[^\]@]+@[^\]:\s]+\s+([~/][^\]]*)\][\$#%]$", RegexOptions.Compiled)]
    private static partial Regex BracketPromptRegex();

    [GeneratedRegex(@"^[^@\s]+@[^:\s]+(?::|\s+)([~/][^\$#%❯➜>]*?)\s*[\$#%❯➜>]$", RegexOptions.Compiled)]
    private static partial Regex PosixPromptRegex();

    [GeneratedRegex(@"(?:^|\s)([~/][^\s\$#%❯➜>]*)\s*(?:git:\([^\)]+\)\s*)?[❯➜λ]\s*$", RegexOptions.Compiled)]
    private static partial Regex P10kPromptRegex();

    public void Reset()
    {
        lock (_lock)
        {
            _currentDirectory = string.Empty;
            _directoryChangeSequence = 0;
        }
    }

    public bool HandleOsc7(string rawUri)
    {
        string parsed = ParseOsc7Path(rawUri);
        if (string.IsNullOrWhiteSpace(parsed))
        {
            return false;
        }
        return PublishDirectory(parsed, TerminalDirectorySource.Osc7);
    }

    public bool HandlePromptLine(string rawPromptPrefix)
    {
        string? extracted = ExtractDirectoryFromPromptPrefix(rawPromptPrefix);
        if (string.IsNullOrWhiteSpace(extracted))
        {
            return false;
        }
        return PublishDirectory(extracted, TerminalDirectorySource.PromptRegex);
    }

    public bool HandleCommandSubmitted(string echoedRow)
    {
        string? cdTarget = ExtractCdTarget(echoedRow);
        if (string.IsNullOrWhiteSpace(cdTarget))
        {
            return false;
        }

        string currentDir;
        lock (_lock)
        {
            currentDir = _currentDirectory;
        }

        string resolved = ResolveTargetPath(currentDir, cdTarget);
        return PublishDirectory(resolved, TerminalDirectorySource.CdHeuristic);
    }

    public bool SyncExternalDirectory(string confirmedPath)
    {
        string cleaned = TerminalTitleResolver.SanitizeControlAndAnsi(confirmedPath);
        if (string.IsNullOrWhiteSpace(cleaned))
        {
            return false;
        }
        return PublishDirectory(cleaned, TerminalDirectorySource.ExternalSync);
    }

    private bool PublishDirectory(string rawPath, TerminalDirectorySource source)
    {
        string cleaned = TerminalTitleResolver.SanitizeControlAndAnsi(rawPath);
        if (string.IsNullOrEmpty(cleaned))
        {
            return false;
        }

        if (cleaned.Length > 4096)
        {
            cleaned = cleaned[..4096];
        }

        TerminalDirectoryChangedEventArgs? args;
        lock (_lock)
        {
            if (string.Equals(_currentDirectory, cleaned, StringComparison.Ordinal))
            {
                return false;
            }

            _currentDirectory = cleaned;
            _directoryChangeSequence++;
            args = new TerminalDirectoryChangedEventArgs(
                _currentDirectory,
                ShortenDirectory(_currentDirectory, _username),
                source);
        }

        DirectoryChanged?.Invoke(this, args);
        return true;
    }

    public static string ParseOsc7Path(string rawDirectory)
    {
        if (string.IsNullOrWhiteSpace(rawDirectory))
        {
            return string.Empty;
        }

        string trimmed = rawDirectory.Trim();
        if (trimmed.StartsWith("file://", StringComparison.OrdinalIgnoreCase))
        {
            // Parse OSC 7 `file://<host>/<path>` directly so hostnames containing underscores
            // (e.g. `file://web_01/var/log`) and unescaped `#`/`?` characters in paths are preserved.
            string afterScheme = trimmed[7..];
            int slashIdx = afterScheme.IndexOf('/');
            if (slashIdx < 0)
            {
                return string.Empty;
            }

            string rawPath = afterScheme[slashIdx..];
            string unescaped;
            try
            {
                unescaped = Uri.UnescapeDataString(rawPath);
            }
            catch (UriFormatException)
            {
                unescaped = rawPath;
            }

            // Convert `/C:/Users/...` -> `C:/Users/...` for Windows paths emitted in file:// URIs
            if (unescaped.Length >= 3 && unescaped[0] == '/' && char.IsLetter(unescaped[1]) && unescaped[2] == ':')
            {
                unescaped = unescaped[1..];
            }
            return unescaped;
        }

        return trimmed;
    }

    public static string? ExtractDirectoryFromPromptPrefix(string rawPrefix)
    {
        string trimmed = TerminalTitleResolver.SanitizeControlAndAnsi(rawPrefix).Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return null;
        }

        // PowerShell: `PS C:\Users\Admin\Downloads>`
        var ps = PowerShellPromptRegex().Match(trimmed);
        if (ps.Success)
        {
            string inner = ps.Groups[1].Value.Trim();
            return string.IsNullOrEmpty(inner) ? null : inner;
        }

        // Windows CMD: `C:\Users\Admin>`
        var cmd = CmdPromptRegex().Match(trimmed);
        if (cmd.Success)
        {
            string inner = cmd.Groups[1].Value.Trim();
            return string.IsNullOrEmpty(inner) ? null : inner;
        }

        // Classic bracket: `[user@host /var/log]#`
        var bracket = BracketPromptRegex().Match(trimmed);
        if (bracket.Success)
        {
            string inner = bracket.Groups[1].Value.Trim();
            return string.IsNullOrEmpty(inner) ? null : inner;
        }

        // Standard POSIX: `user@host:/var/log$` or `user@host ~/Downloads %`
        var posix = PosixPromptRegex().Match(trimmed);
        if (posix.Success)
        {
            string inner = posix.Groups[1].Value.Trim();
            return string.IsNullOrEmpty(inner) ? null : inner;
        }

        // Powerlevel10k / Oh-My-Zsh / Starship: `~/projects/sshmon git:(main) ❯`
        var p10k = P10kPromptRegex().Match(trimmed);
        if (p10k.Success)
        {
            string inner = p10k.Groups[1].Value.Trim();
            return string.IsNullOrEmpty(inner) ? null : inner;
        }

        return null;
    }

    public static string? ExtractCdTarget(string rawEchoedRow)
    {
        string? commandLine = TerminalTitleResolver.ExtractCommandAfterPrompt(rawEchoedRow);
        if (string.IsNullOrEmpty(commandLine))
        {
            // Allow bare command lines (e.g., direct input tests without prompt prefix)
            string sanitized = TerminalTitleResolver.SanitizeControlAndAnsi(rawEchoedRow);
            if (sanitized.Equals("cd", StringComparison.Ordinal) ||
                sanitized.StartsWith("cd ", StringComparison.Ordinal) ||
                sanitized.StartsWith("cd\t", StringComparison.Ordinal))
            {
                commandLine = sanitized;
            }
            else
            {
                return null;
            }
        }

        string[] segments = commandLine
            .Replace("&&", "\n", StringComparison.Ordinal)
            .Replace(";", "\n", StringComparison.Ordinal)
            .Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        string? lastTarget = null;
        foreach (string segment in segments)
        {
            if (!segment.Equals("cd", StringComparison.Ordinal) &&
                !segment.StartsWith("cd ", StringComparison.Ordinal) &&
                !segment.StartsWith("cd\t", StringComparison.Ordinal))
            {
                continue;
            }

            string rest = segment.Length > 2 ? segment[2..].Trim() : string.Empty;
            if (string.IsNullOrEmpty(rest))
            {
                lastTarget = "~";
                continue;
            }

            var args = TerminalTitleResolver.ParseShellWords(rest);
            int idx = 0;
            while (idx < args.Count)
            {
                string tok = args[idx];
                if (tok == "--") { idx++; break; }
                if (tok is "-P" or "-L" or "-e" or "-@") { idx++; continue; }
                break;
            }

            if (idx >= args.Count)
            {
                lastTarget = "~";
                continue;
            }

            string target = args[idx];
            if (target == "-")
            {
                // `cd -` switches to $OLDPWD which cannot be inferred reliably without shell feedback
                lastTarget = null;
                continue;
            }
            if (target is "$HOME" or "${HOME}")
            {
                target = "~";
            }
            else if (target.StartsWith("$HOME/", StringComparison.Ordinal))
            {
                target = "~/" + target[6..];
            }
            else if (target.StartsWith("${HOME}/", StringComparison.Ordinal))
            {
                target = "~/" + target[8..];
            }

            if (target.Contains('$') || target.Contains('`'))
            {
                lastTarget = null;
                continue;
            }

            lastTarget = target;
        }

        return lastTarget;
    }

    public static string ResolveTargetPath(string currentDirectory, string target)
    {
        if (string.IsNullOrWhiteSpace(target))
        {
            return currentDirectory;
        }

        if (target == "~" || target.StartsWith("~/", StringComparison.Ordinal) ||
            target.StartsWith('/') || TerminalTitleResolver.IsWindowsDrivePath(target))
        {
            return NormalizePosixPath(target);
        }

        if (string.IsNullOrWhiteSpace(currentDirectory))
        {
            return target;
        }

        string combined = currentDirectory.TrimEnd('/') + "/" + target;
        return NormalizePosixPath(combined);
    }

    private static string NormalizePosixPath(string path)
    {
        if (TerminalTitleResolver.IsWindowsDrivePath(path))
        {
            return path;
        }

        bool isHome = path == "~" || path.StartsWith("~/", StringComparison.Ordinal);
        bool isAbsolute = path.StartsWith('/');
        string body = isHome ? (path.Length > 2 ? path[2..] : string.Empty) : path;

        var stack = new List<string>();
        foreach (string part in body.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (part == ".") continue;
            if (part == "..")
            {
                if (stack.Count > 0 && stack[^1] != "..")
                {
                    stack.RemoveAt(stack.Count - 1);
                }
                else if (!isAbsolute && !isHome)
                {
                    stack.Add("..");
                }
            }
            else
            {
                stack.Add(part);
            }
        }

        if (isHome)
        {
            return stack.Count == 0 ? "~" : "~/" + string.Join('/', stack);
        }
        if (isAbsolute)
        {
            return "/" + string.Join('/', stack);
        }
        return stack.Count == 0 ? "." : string.Join('/', stack);
    }

    public static string ShortenDirectory(string raw, string username = "")
    {
        string path = raw?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(path))
        {
            return string.Empty;
        }

        if (!string.IsNullOrEmpty(username))
        {
            foreach (string prefix in new[] { $"/home/{username}", $"/Users/{username}" })
            {
                if (path == prefix)
                {
                    path = "~";
                    break;
                }
                if (path.StartsWith(prefix + "/", StringComparison.Ordinal))
                {
                    path = "~" + path[prefix.Length..];
                    break;
                }
            }
        }

        if (path == "/root")
        {
            path = "~";
        }
        else if (path.StartsWith("/root/", StringComparison.Ordinal))
        {
            path = "~/" + path[6..];
        }

        if (path.Length <= 18)
        {
            return path;
        }

        bool isHome = path.StartsWith("~/", StringComparison.Ordinal);
        string[] components = path.Split(new[] { '/', '\\' }, StringSplitOptions.RemoveEmptyEntries);
        if (components.Length >= 2)
        {
            string tail = $"{components[^2]}/{components[^1]}";
            string formatted = isHome ? $"~/…/{tail}" : $"…/{tail}";
            if (formatted.Length <= 22)
            {
                return formatted;
            }
        }

        if (components.Length > 0)
        {
            string last = isHome ? $"~/…/{components[^1]}" : $"…/{components[^1]}";
            return TerminalTitleResolver.Truncate(last, 22);
        }

        return TerminalTitleResolver.Truncate(path, 18);
    }

    public static string ShellEscapePath(string path)
        => "'" + path.Replace("'", "'\\''", StringComparison.Ordinal) + "'";

    public static string? BuildInitialDirectoryCommand(string directory)
    {
        string cleaned = TerminalTitleResolver.SanitizeControlAndAnsi(directory);
        if (string.IsNullOrEmpty(cleaned) || cleaned == "~")
        {
            return null;
        }

        if (cleaned.StartsWith("~/", StringComparison.Ordinal))
        {
            string sub = cleaned[2..];
            if (string.IsNullOrEmpty(sub))
            {
                return null;
            }
            string escapedSub = sub.Replace("'", "'\\''", StringComparison.Ordinal);
            return $"cd -- \"$HOME\"/'{escapedSub}'";
        }

        return $"cd -- {ShellEscapePath(cleaned)}";
    }
}
