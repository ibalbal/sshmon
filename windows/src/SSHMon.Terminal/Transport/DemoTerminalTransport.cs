using System.Text;

namespace SSHMon.Terminal.Transport;

/// <summary>
/// Built-in zero-server interactive demo shell transport supporting realistic colored output
/// for `ls`, `git status`, `uptime`, `claude`, `top`, `cd` (with OSC 7), `progress` (with OSC 9;4),
/// `clear`, and `help` so Demo mode works natively out of the box.
/// </summary>
public sealed class DemoTerminalTransport : ITerminalTransport
{
    private readonly string _hostname;
    private readonly string _username;
    private readonly StringBuilder _lineBuffer = new();
    private readonly List<string> _history = new();
    private readonly object _stateLock = new();

    private CancellationTokenSource? _activeDemoCts;
    private string _cwd = "/srv/sshmon";
    private int _historyIndex = -1;
    private volatile bool _inTopTui;
    private volatile bool _isConnected;

    public bool IsConnected => _isConnected;
    public string RouteLabel => "Demo 本地交互终端";

    public event EventHandler<ReadOnlyMemory<byte>>? DataReceived;
    public event EventHandler<TerminalTransportStatusChangedEventArgs>? StatusChanged;
    public event EventHandler<int>? RttUpdated;

    public DemoTerminalTransport(string hostname = "prod-web-01", string username = "deploy")
    {
        _hostname = hostname;
        _username = username;
    }

    public Task ConnectAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        _isConnected = true;
        StatusChanged?.Invoke(this, new TerminalTransportStatusChangedEventArgs(TerminalTransportStatus.Connected, "Demo Ready"));
        RttUpdated?.Invoke(this, 6);

        var banner = new StringBuilder();
        banner.Append("\x1b[1;38;2;166;217;186mSSH Mon Native Terminal\x1b[0m ");
        banner.Append("\x1b[38;5;245m(Pure C# + WPF DirectWrite · Zero WebView)\x1b[0m\r\n");
        banner.Append("\x1b[38;5;244mTry commands: \x1b[38;2;121;192;255mhelp\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mls\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mgit status\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255muptime\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mclaude\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mtop\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mcd /var/log\x1b[38;5;244m, ");
        banner.Append("\x1b[38;2;121;192;255mprogress\x1b[0m\r\n\r\n");

        Emit(banner.ToString());
        EmitOsc7(_cwd);
        EmitPrompt();
        return Task.CompletedTask;
    }

    public Task SendAsync(ReadOnlyMemory<byte> data, CancellationToken cancellationToken = default)
    {
        if (!_isConnected || data.IsEmpty)
        {
            return Task.CompletedTask;
        }

        string text = Encoding.UTF8.GetString(data.Span);

        // Strip bracketed paste wrappers cleanly
        text = text.Replace("\x1b[200~", string.Empty, StringComparison.Ordinal)
                   .Replace("\x1b[201~", string.Empty, StringComparison.Ordinal);

        if (_inTopTui)
        {
            if (text.Contains('q') || text.Contains('Q') || text.Contains('\x03'))
            {
                ExitTopTui();
            }
            return Task.CompletedTask;
        }

        // Handle arrow history keys
        if (text == "\x1b[A" || text == "\x1bOA")
        {
            RecallHistory(-1);
            return Task.CompletedTask;
        }
        if (text == "\x1b[B" || text == "\x1bOB")
        {
            RecallHistory(1);
            return Task.CompletedTask;
        }

        for (int i = 0; i < text.Length; i++)
        {
            char ch = text[i];

            // Consume unhandled ESC / CSI (`\x1b[...`) / SS3 (`\x1bO.`) / OSC sequences instead of echoing `[C` or `[3~`
            if (ch == '\x1b')
            {
                if (i + 1 < text.Length)
                {
                    char next = text[i + 1];
                    if (next == '[')
                    {
                        i += 2;
                        while (i < text.Length && text[i] >= 0x20 && text[i] <= 0x3F)
                        {
                            i++;
                        }
                        continue;
                    }
                    if (next == 'O')
                    {
                        i = Math.Min(text.Length - 1, i + 2);
                        continue;
                    }
                    if (next == ']')
                    {
                        i += 2;
                        while (i < text.Length && text[i] != '\x07')
                        {
                            if (text[i] == '\x1b' && i + 1 < text.Length && text[i + 1] == '\\')
                            {
                                i++;
                                break;
                            }
                            i++;
                        }
                        continue;
                    }
                    i++;
                }
                continue;
            }

            if (ch == '\u009B') // C1 8-bit CSI
            {
                i++;
                while (i < text.Length && text[i] >= 0x20 && text[i] <= 0x3F)
                {
                    i++;
                }
                continue;
            }

            if (ch == '\x03') // Ctrl+C
            {
                CancelActiveDemoTask();
                lock (_stateLock) { _lineBuffer.Clear(); }
                Emit("^C\r\n");
                EmitPrompt();
                return Task.CompletedTask;
            }

            if (ch == '\x0C') // Ctrl+L
            {
                Emit("\x1b[2J\x1b[H");
                EmitPrompt();
                string snapshot;
                lock (_stateLock) { snapshot = _lineBuffer.ToString(); }
                Emit(snapshot);
                return Task.CompletedTask;
            }

            if (ch is '\r' or '\n')
            {
                string cmd;
                lock (_stateLock)
                {
                    cmd = _lineBuffer.ToString().Trim();
                    _lineBuffer.Clear();
                    if (!string.IsNullOrEmpty(cmd))
                    {
                        _history.Add(cmd);
                        _historyIndex = _history.Count;
                    }
                }
                Emit("\r\n");
                _ = ExecuteCommandAsync(cmd);
                continue;
            }

            if (ch is '\x7F' or '\b')
            {
                bool erased = false;
                lock (_stateLock)
                {
                    if (_lineBuffer.Length > 0)
                    {
                        _lineBuffer.Length--;
                        erased = true;
                    }
                }
                if (erased)
                {
                    Emit("\b \b");
                }
                continue;
            }

            if (ch >= 0x20)
            {
                lock (_stateLock) { _lineBuffer.Append(ch); }
                Emit(ch.ToString());
            }
        }

        return Task.CompletedTask;
    }

    public Task ResizeAsync(int cols, int rows, CancellationToken cancellationToken = default)
        => Task.CompletedTask;

    public Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        CancelActiveDemoTask();
        _isConnected = false;
        StatusChanged?.Invoke(this, new TerminalTransportStatusChangedEventArgs(TerminalTransportStatus.Ended, "Demo Stopped"));
        return Task.CompletedTask;
    }

    public ValueTask DisposeAsync()
    {
        CancelActiveDemoTask();
        _isConnected = false;
        return ValueTask.CompletedTask;
    }

    private async Task ExecuteCommandAsync(string command)
    {
        if (string.IsNullOrWhiteSpace(command))
        {
            EmitPrompt();
            return;
        }

        Emit("\x1b]133;C\x07");

        string[] parts = command.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        string cmd = parts[0].ToLowerInvariant();
        string arg = parts.Length > 1 ? command[(parts[0].Length + 1)..].Trim() : string.Empty;

        switch (cmd)
        {
            case "help":
                Emit(
                    "\x1b[1;36mAvailable Demo Commands:\x1b[0m\r\n" +
                    "  \x1b[32mls\x1b[0m             List workspace files with ANSI colors\r\n" +
                    "  \x1b[32mcd <path>\x1b[0m      Change directory (emits OSC 7 for SFTP sync)\r\n" +
                    "  \x1b[32mpwd\x1b[0m            Print working directory\r\n" +
                    "  \x1b[32mgit status\x1b[0m     Show simulated Git status\r\n" +
                    "  \x1b[32muptime\x1b[0m         Show host load averages & uptime\r\n" +
                    "  \x1b[32mclaude\x1b[0m         Simulate AI CLI (DEC 2026 + OSC 0 spinner + OSC 9;4 progress)\r\n" +
                    "  \x1b[32mtop\x1b[0m            Enter Alternate Screen TUI (press \x1b[1mq\x1b[0m to exit)\r\n" +
                    "  \x1b[32mprogress\x1b[0m       Demonstrate OSC 9;4 determinate progress bar\r\n" +
                    "  \x1b[32mclear\x1b[0m          Clear screen\r\n");
                Emit("\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "clear":
            case "cls":
                Emit("\x1b[2J\x1b[H\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "pwd":
                Emit($"{_cwd}\r\n\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "whoami":
                Emit($"{_username}\r\n\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "uname":
                Emit("Linux prod-web-01 6.8.0-45-generic #45-Ubuntu SMP x86_64 GNU/Linux\r\n\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "cd":
                HandleCd(arg);
                Emit("\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "ls":
            case "ll":
                Emit(
                    "\x1b[1;34mdrwxr-xr-x\x1b[0m  6 deploy deploy  4.0K Nov 25 14:20 \x1b[1;38;2;121;192;255mconfig/\x1b[0m\r\n" +
                    "\x1b[1;34mdrwxr-xr-x\x1b[0m 12 deploy deploy  4.0K Nov 25 15:10 \x1b[1;38;2;121;192;255msrc/\x1b[0m\r\n" +
                    "-rw-r--r--  1 deploy deploy  2.8K Nov 25 15:02 \x1b[38;2;226;232;240mdocker-compose.yml\x1b[0m\r\n" +
                    "-rwxr-xr-x  1 deploy deploy   14M Nov 25 15:18 \x1b[1;38;2;86;211;100msshmon-netd\x1b[0m\r\n" +
                    "-rw-r--r--  1 deploy deploy  8.4K Nov 25 14:55 \x1b[38;2;249;226;175mREADME.md\x1b[0m\r\n" +
                    "\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "git":
                if (arg.StartsWith("status", StringComparison.OrdinalIgnoreCase))
                {
                    Emit(
                        "On branch \x1b[1;32mmain\x1b[0m\r\n" +
                        "Your branch is up to date with '\x1b[36morigin/main\x1b[0m'.\r\n\r\n" +
                        "Changes not staged for commit:\r\n" +
                        "  \x1b[31mmodified:   windows/src/SSHMon.Terminal/Controls/NativeTerminalControl.cs\x1b[0m\r\n" +
                        "  \x1b[32mnew file:   windows/src/SSHMon.Terminal/Engine/VtParser.cs\x1b[0m\r\n\r\n" +
                        "\x1b]133;D;0\x07");
                }
                else
                {
                    Emit($"git: simulated command '{command}' completed.\r\n\x1b]133;D;0\x07");
                }
                EmitPrompt();
                break;

            case "uptime":
                Emit($" {DateTime.Now:HH:mm:ss} up 42 days,  7:18,  2 users,  load average: \x1b[32m0.38\x1b[0m, \x1b[32m0.44\x1b[0m, \x1b[32m0.51\x1b[0m\r\n\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "echo":
                Emit($"{arg}\r\n\x1b]133;D;0\x07");
                EmitPrompt();
                break;

            case "top":
                EnterTopTui();
                break;

            case "progress":
                await RunProgressDemoAsync().ConfigureAwait(false);
                break;

            case "claude":
                await RunClaudeAiDemoAsync().ConfigureAwait(false);
                break;

            default:
                Emit($"\x1b[31mzsh: command not found:\x1b[0m {cmd}  \x1b[90m(type 'help' for demo commands)\x1b[0m\r\n\x1b]133;D;127\x07");
                EmitPrompt();
                break;
        }
    }

    private void HandleCd(string target)
    {
        if (string.IsNullOrWhiteSpace(target) || target == "~")
        {
            _cwd = $"/home/{_username}";
        }
        else if (target == "..")
        {
            int idx = _cwd.TrimEnd('/').LastIndexOf('/');
            _cwd = idx <= 0 ? "/" : _cwd[..idx];
        }
        else if (target.StartsWith('/'))
        {
            _cwd = target;
        }
        else
        {
            _cwd = _cwd.TrimEnd('/') + "/" + target;
        }
        EmitOsc7(_cwd);
    }

    private void EnterTopTui()
    {
        _inTopTui = true;
        Emit("\x1b[?1049h\x1b[?25l\x1b[H\x1b[2J");
        Emit("\x1b[?2026h");
        Emit("\x1b[1;37;44m top - " + DateTime.Now.ToString("HH:mm:ss") + " up 42 days, 2 users, load average: 0.38, 0.44, 0.51 \x1b[K\x1b[0m\r\n");
        Emit("Tasks: \x1b[1m184\x1b[0m total, \x1b[1;32m2\x1b[0m running, 182 sleeping\r\n");
        Emit("%Cpu(s): \x1b[32m11.4\x1b[0m us, \x1b[33m2.8\x1b[0m sy, 0.0 ni, \x1b[36m85.4\x1b[0m id\r\n");
        Emit("MiB Mem : 16384.0 total,  6412.2 free,  5820.4 used,  4151.4 buff/cache\r\n\r\n");
        Emit("\x1b[7m  PID USER      PR  NI    VIRT    RES    SHR S  %CPU  %MEM     TIME+ COMMAND                  \x1b[0m\r\n");
        Emit(" 1420 deploy    20   0  982412  84210  28100 S   6.2   0.5   4:18.22 sshmon-netd\r\n");
        Emit(" 2188 deploy    20   0 1428104 218400  64200 S   3.4   1.3  12:41.09 node (claude-code)\r\n");
        Emit("  812 postgres  20   0  648120  92140  81200 S   1.1   0.6   9:02.44 postgres: writer\r\n");
        Emit("\r\n\x1b[90m[Alternate Screen Active — Hold Alt+Drag to force-select text, press 'q' to exit]\x1b[0m");
        Emit("\x1b[?2026l");
    }

    private void ExitTopTui()
    {
        _inTopTui = false;
        Emit("\x1b[?25h\x1b[?1049l\x1b]133;D;0\x07");
        EmitPrompt();
    }

    private async Task RunProgressDemoAsync()
    {
        var ct = ReplaceActiveDemoTaskToken();

        try
        {
            Emit("\x1b[36mBuilding release bundle...\x1b[0m\r\n");
            for (int p = 10; p <= 100; p += 15)
            {
                ct.ThrowIfCancellationRequested();
                Emit($"\x1b]9;4;1;{p}\x07\r\x1b[2K  Progress: [\x1b[32m{new string('█', p / 5)}{new string('░', 20 - p / 5)}\x1b[0m] {p}%");
                await Task.Delay(180, ct).ConfigureAwait(false);
            }
            Emit("\x1b]9;4;0;0\x07\r\n\x1b[1;32m✓ Build succeeded.\x1b[0m\r\n\x1b]133;D;0\x07");
            EmitPrompt();
        }
        catch (OperationCanceledException)
        {
            Emit("\x1b]9;4;0;0\x07");
        }
    }

    private async Task RunClaudeAiDemoAsync()
    {
        var ct = ReplaceActiveDemoTaskToken();

        try
        {
            Emit("\x1b[?2026h\x1b]0;⠋ Inspecting Windows WPF Terminal\x07\x1b]9;4;3;0\x07");
            Emit("\x1b[38;2;217;119;87m╭──────────────────────────────────────────────╮\x1b[0m\r\n");
            Emit("\x1b[38;2;217;119;87m│\x1b[0m \x1b[1mClaude Code\x1b[0m · Pure Native DirectWrite Demo   \x1b[38;2;217;119;87m│\x1b[0m\r\n");
            Emit("\x1b[38;2;217;119;87m╰──────────────────────────────────────────────╯\x1b[0m\r\n\x1b[?2026l");

            string[] frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴" };
            for (int i = 0; i < frames.Length; i++)
            {
                ct.ThrowIfCancellationRequested();
                int pct = (i + 1) * 16;
                Emit($"\x1b[?2026h\x1b]0;{frames[i]} Inspecting Windows WPF Terminal\x07\x1b]9;4;1;{pct}\x07");
                Emit($"\r\x1b[2K\x1b[38;2;166;227;161m{frames[i]}\x1b[0m Analyzing VT100/DEC 2026 pipeline ({pct}%)...");
                Emit("\x1b[?2026l");
                await Task.Delay(220, ct).ConfigureAwait(false);
            }

            Emit("\x1b[?2026h\r\x1b[2K\x1b[38;2;166;227;161m✓\x1b[0m All 60fps dirty-row DirectWrite checks passed with zero flicker.\r\n");
            Emit("\x1b]9;4;0;0\x07\x1b]0;✳ Inspecting Windows WPF Terminal\x07\x1b[?2026l");
            Emit("\x1b]133;D;0\x07");
            EmitPrompt();
        }
        catch (OperationCanceledException)
        {
            Emit("\x1b]9;4;0;0\x07\x1b]0;✳ Ready\x07");
        }
    }

    private void RecallHistory(int delta)
    {
        string next;
        lock (_stateLock)
        {
            if (_history.Count == 0)
            {
                return;
            }
            _historyIndex = Math.Clamp(_historyIndex + delta, 0, _history.Count);
            next = _historyIndex < _history.Count ? _history[_historyIndex] : string.Empty;
            _lineBuffer.Clear();
            _lineBuffer.Append(next);
        }

        Emit("\r\x1b[2K");
        EmitPrompt();
        if (!string.IsNullOrEmpty(next))
        {
            Emit(next);
        }
    }

    private CancellationToken ReplaceActiveDemoTaskToken()
    {
        CancellationTokenSource? previous;
        var next = new CancellationTokenSource();
        lock (_stateLock)
        {
            previous = _activeDemoCts;
            _activeDemoCts = next;
        }

        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            try { previous.Dispose(); } catch { }
        }

        return next.Token;
    }

    private void CancelActiveDemoTask()
    {
        CancellationTokenSource? previous;
        lock (_stateLock)
        {
            previous = _activeDemoCts;
            _activeDemoCts = null;
        }

        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            try { previous.Dispose(); } catch { }
        }
    }

    private void EmitOsc7(string path)
        => Emit($"\x1b]7;file://{_hostname}{path}\x07");

    private void EmitPrompt()
    {
        string shortPath = _cwd.Replace($"/home/{_username}", "~", StringComparison.Ordinal);
        Emit($"\x1b]133;A\x07\x1b[38;2;154;201;169m{_username}@{_hostname}\x1b[0m:\x1b[38;2;139;172;196m{shortPath}\x1b[0m\x1b]133;B\x07$ ");
    }

    private void Emit(string text)
    {
        if (_isConnected && !string.IsNullOrEmpty(text))
        {
            DataReceived?.Invoke(this, Encoding.UTF8.GetBytes(text));
        }
    }
}
