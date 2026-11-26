using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using Renci.SshNet;
using Renci.SshNet.Common;

namespace SSHMon.Terminal.Transport;

public sealed record SshConnectionOptions
{
    public required string Host { get; init; }
    public int Port { get; init; } = 22;
    public required string Username { get; init; }
    public string? Password { get; init; }
    public string? PrivateKeyPath { get; init; }
    public string? PrivateKeyContent { get; init; }
    public string? PrivateKeyPassphrase { get; init; }
    public string TermType { get; init; } = "xterm-256color";
    public TimeSpan ConnectTimeout { get; init; } = TimeSpan.FromSeconds(15);
    public SshConnectionOptions? JumpHost { get; init; }
    public bool BypassTun { get; init; }
    public string? DirectDialNetdPath { get; init; }
}

/// <summary>
/// Native SSH interactive PTY transport built on SSH.NET's SshClient.CreateShellStream.
/// Supports direct connections, single-hop jump hosts (ProxyJump), PTY window resizes,
/// background async read loop, and 4-second RTT keepalive probes.
/// </summary>
public sealed class SshShellTerminalTransport : ITerminalTransport
{
    private readonly SshConnectionOptions _options;
    private readonly SemaphoreSlim _writeLock = new(1, 1);

    private SshClient? _jumpClient;
    private ForwardedPortLocal? _jumpForward;
    private DirectDialBridge? _directDialBridge;
    private SshClient? _client;
    private ShellStream? _shellStream;
    private CancellationTokenSource? _sessionCts;
    private Task? _readLoopTask;
    private Task? _rttLoopTask;

    private volatile bool _isConnected;

    public bool IsConnected => _isConnected;
    public string RouteLabel => _options.JumpHost is not null ? "跳板 SSH" : "SSH 直连";

    public event EventHandler<ReadOnlyMemory<byte>>? DataReceived;
    public event EventHandler<TerminalTransportStatusChangedEventArgs>? StatusChanged;
    public event EventHandler<int>? RttUpdated;

    public SshShellTerminalTransport(SshConnectionOptions options)
    {
        _options = options ?? throw new ArgumentNullException(nameof(options));
    }

    public async Task ConnectAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        await DisconnectAsync(cancellationToken).ConfigureAwait(false);
        RaiseStatus(TerminalTransportStatus.Connecting, $"Connecting to {_options.Host}:{_options.Port}...");

        try
        {
            string targetHost = _options.Host;
            int targetPort = _options.Port;

            if (_options.JumpHost is not null)
            {
                var jumpInfo = BuildConnectionInfo(_options.JumpHost, _options.JumpHost.Host, _options.JumpHost.Port);
                _jumpClient = new SshClient(jumpInfo);
                await _jumpClient.ConnectAsync(cancellationToken).ConfigureAwait(false);

                _jumpForward = new ForwardedPortLocal("127.0.0.1", 0, _options.Host, (uint)_options.Port);
                _jumpClient.AddForwardedPort(_jumpForward);
                _jumpForward.Start();

                targetHost = "127.0.0.1";
                targetPort = (int)_jumpForward.BoundPort;
            }
            else if (_options.BypassTun
                     && !string.IsNullOrWhiteSpace(_options.DirectDialNetdPath)
                     && File.Exists(_options.DirectDialNetdPath))
            {
                int timeoutSec = Math.Clamp((int)Math.Ceiling(_options.ConnectTimeout.TotalSeconds), 5, 300);
                _directDialBridge = new DirectDialBridge(_options.DirectDialNetdPath, _options.Host, _options.Port, timeoutSec);
                targetHost = "127.0.0.1";
                targetPort = _directDialBridge.LocalPort;
            }

            var targetInfo = BuildConnectionInfo(_options, targetHost, targetPort);
            _client = new SshClient(targetInfo)
            {
                KeepAliveInterval = TimeSpan.FromSeconds(30)
            };

            await _client.ConnectAsync(cancellationToken).ConfigureAwait(false);

            uint safeCols = (uint)Math.Max(2, cols);
            uint safeRows = (uint)Math.Max(1, rows);

            var modes = new Dictionary<TerminalModes, uint>
            {
                [TerminalModes.ECHO] = 1,
                [TerminalModes.TTY_OP_ISPEED] = 38400,
                [TerminalModes.TTY_OP_OSPEED] = 38400
            };

            _shellStream = _client.CreateShellStream(_options.TermType, safeCols, safeRows, 0, 0, 65536, modes);
            _isConnected = true;
            _sessionCts = new CancellationTokenSource();

            RaiseStatus(TerminalTransportStatus.Connected, $"Connected ({RouteLabel})");

            _readLoopTask = Task.Run(() => ReadLoopAsync(_sessionCts.Token), CancellationToken.None);
            _rttLoopTask = Task.Run(() => RttHeartbeatLoopAsync(_sessionCts.Token), CancellationToken.None);
        }
        catch (Exception ex)
        {
            await CleanupResourcesAsync().ConfigureAwait(false);
            RaiseStatus(TerminalTransportStatus.Failed, ex.Message);
            throw;
        }
    }

    public async Task SendAsync(ReadOnlyMemory<byte> data, CancellationToken cancellationToken = default)
    {
        if (!_isConnected || _shellStream is null || data.IsEmpty)
        {
            return;
        }

        await _writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (_shellStream is not null && _isConnected)
            {
                await _shellStream.WriteAsync(data, cancellationToken).ConfigureAwait(false);
                await _shellStream.FlushAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _writeLock.Release();
        }
    }

    public Task ResizeAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        var stream = _shellStream;
        if (!_isConnected || stream is null)
        {
            return Task.CompletedTask;
        }

        uint safeCols = (uint)Math.Max(2, cols);
        uint safeRows = (uint)Math.Max(1, rows);

        try
        {
            SendWindowChange(stream, safeCols, safeRows);
        }
        catch
        {
            // Ignore transient resize errors during teardown
        }

        return Task.CompletedTask;
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        bool wasConnected = _isConnected;
        await CleanupResourcesAsync().ConfigureAwait(false);
        if (wasConnected)
        {
            RaiseStatus(TerminalTransportStatus.Ended, "Disconnected");
        }
    }

    public async ValueTask DisposeAsync()
    {
        await CleanupResourcesAsync().ConfigureAwait(false);
        _writeLock.Dispose();
    }

    private async Task ReadLoopAsync(CancellationToken ct)
    {
        byte[] buffer = new byte[16 * 1024];
        try
        {
            while (!ct.IsCancellationRequested && _shellStream is { } stream)
            {
                int read = await stream.ReadAsync(buffer.AsMemory(0, buffer.Length), ct).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }

                byte[] chunk = new byte[read];
                Buffer.BlockCopy(buffer, 0, chunk, 0, read);
                DataReceived?.Invoke(this, chunk);
            }
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch (Exception ex)
        {
            if (!ct.IsCancellationRequested)
            {
                _isConnected = false;
                RaiseStatus(TerminalTransportStatus.Failed, ex.Message);
                return;
            }
        }

        if (!ct.IsCancellationRequested)
        {
            _isConnected = false;
            RaiseStatus(TerminalTransportStatus.Ended, "Remote shell closed");
        }
    }

    private async Task RttHeartbeatLoopAsync(CancellationToken ct)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(4));
        try
        {
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                var client = _client;
                if (!_isConnected || client is null || !client.IsConnected)
                {
                    break;
                }

                var sw = Stopwatch.StartNew();
                try
                {
#pragma warning disable CS0618 // Direct probe needed to measure active RTT on SSH.NET 2024.x
                    client.SendKeepAlive();
#pragma warning restore CS0618
                    sw.Stop();
                    RttUpdated?.Invoke(this, Math.Max(1, (int)sw.ElapsedMilliseconds));
                }
                catch
                {
                    // Connection drop will be observed by read loop
                    break;
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private async Task CleanupResourcesAsync()
    {
        _isConnected = false;
        if (_sessionCts is not null)
        {
            try { await _sessionCts.CancelAsync().ConfigureAwait(false); } catch { }
            _sessionCts.Dispose();
            _sessionCts = null;
        }

        try { _shellStream?.Dispose(); } catch { }
        _shellStream = null;

        try { _client?.Disconnect(); } catch { }
        try { _client?.Dispose(); } catch { }
        _client = null;

        try { _jumpForward?.Stop(); } catch { }
        try { _jumpForward?.Dispose(); } catch { }
        _jumpForward = null;

        try { _jumpClient?.Disconnect(); } catch { }
        try { _jumpClient?.Dispose(); } catch { }
        _jumpClient = null;

        if (_directDialBridge is not null)
        {
            await _directDialBridge.DisposeAsync().ConfigureAwait(false);
            _directDialBridge = null;
        }
    }

    private void RaiseStatus(TerminalTransportStatus status, string? message = null)
        => StatusChanged?.Invoke(this, new TerminalTransportStatusChangedEventArgs(status, message));

    private static ConnectionInfo BuildConnectionInfo(SshConnectionOptions opt, string host, int port)
    {
        var authMethods = new List<AuthenticationMethod>();

        if (!string.IsNullOrEmpty(opt.PrivateKeyContent))
        {
            var keyStream = new MemoryStream(Encoding.UTF8.GetBytes(opt.PrivateKeyContent));
            var keyFile = string.IsNullOrEmpty(opt.PrivateKeyPassphrase)
                ? new PrivateKeyFile(keyStream)
                : new PrivateKeyFile(keyStream, opt.PrivateKeyPassphrase);
            authMethods.Add(new PrivateKeyAuthenticationMethod(opt.Username, keyFile));
        }
        else if (!string.IsNullOrEmpty(opt.PrivateKeyPath) && File.Exists(opt.PrivateKeyPath))
        {
            var keyFile = string.IsNullOrEmpty(opt.PrivateKeyPassphrase)
                ? new PrivateKeyFile(opt.PrivateKeyPath)
                : new PrivateKeyFile(opt.PrivateKeyPath, opt.PrivateKeyPassphrase);
            authMethods.Add(new PrivateKeyAuthenticationMethod(opt.Username, keyFile));
        }

        if (!string.IsNullOrEmpty(opt.Password))
        {
            authMethods.Add(new PasswordAuthenticationMethod(opt.Username, opt.Password));

            var kbd = new KeyboardInteractiveAuthenticationMethod(opt.Username);
            kbd.AuthenticationPrompt += (_, args) =>
            {
                foreach (var prompt in args.Prompts)
                {
                    prompt.Response = opt.Password;
                }
            };
            authMethods.Add(kbd);
        }

        if (authMethods.Count == 0)
        {
            authMethods.Add(new NoneAuthenticationMethod(opt.Username));
        }

        return new ConnectionInfo(host, port, opt.Username, authMethods.ToArray())
        {
            Timeout = opt.ConnectTimeout
        };
    }

    private static void SendWindowChange(ShellStream stream, uint cols, uint rows)
    {
        // SSH.NET exposes SendWindowChangeRequest on the internal _channel field (or ChangeWindowSize in newer versions).
        var publicResize = stream.GetType().GetMethod(
            "ChangeWindowSize",
            BindingFlags.Instance | BindingFlags.Public,
            new[] { typeof(uint), typeof(uint), typeof(uint), typeof(uint) });

        if (publicResize is not null)
        {
            publicResize.Invoke(stream, new object[] { cols, rows, 0u, 0u });
            return;
        }

        var channelField = typeof(ShellStream).GetField("_channel", BindingFlags.Instance | BindingFlags.NonPublic);
        object? channel = channelField?.GetValue(stream);
        var sendWinChange = channel?.GetType().GetMethod(
            "SendWindowChangeRequest",
            BindingFlags.Instance | BindingFlags.Public,
            new[] { typeof(uint), typeof(uint), typeof(uint), typeof(uint) });

        sendWinChange?.Invoke(channel, new object[] { cols, rows, 0u, 0u });
    }

    private sealed class DirectDialBridge : IAsyncDisposable
    {
        private readonly string _netdPath;
        private readonly string _targetHost;
        private readonly int _targetPort;
        private readonly int _timeoutSeconds;
        private readonly TcpListener _listener;
        private readonly CancellationTokenSource _cts = new();
        private readonly List<Process> _procs = [];
        private readonly object _lock = new();
        private readonly Task _acceptLoop;

        public int LocalPort => ((IPEndPoint)_listener.LocalEndpoint).Port;

        public DirectDialBridge(string netdPath, string targetHost, int targetPort, int timeoutSeconds)
        {
            _netdPath = netdPath;
            _targetHost = targetHost;
            _targetPort = targetPort;
            _timeoutSeconds = timeoutSeconds;
            _listener = new TcpListener(IPAddress.Loopback, 0);
            _listener.Start();
            _acceptLoop = Task.Run(AcceptAsync);
        }

        private async Task AcceptAsync()
        {
            try
            {
                while (!_cts.IsCancellationRequested)
                {
                    var tcp = await _listener.AcceptTcpClientAsync(_cts.Token).ConfigureAwait(false);
                    _ = Task.Run(() => PumpAsync(tcp), CancellationToken.None);
                }
            }
            catch { }
        }

        private async Task PumpAsync(TcpClient tcp)
        {
            using var client = tcp;
            client.NoDelay = true;
            Process? proc = null;
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = _netdPath,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };
                psi.ArgumentList.Add("direct-dial");
                psi.ArgumentList.Add("--target");
                psi.ArgumentList.Add($"{_targetHost}:{_targetPort}");
                psi.ArgumentList.Add("--timeout");
                psi.ArgumentList.Add(_timeoutSeconds.ToString());

                proc = Process.Start(psi);
                if (proc is null) return;
                lock (_lock) _procs.Add(proc);

                using var ns = client.GetStream();
                var up = CopySafeAsync(ns, proc.StandardInput.BaseStream, _cts.Token);
                var down = CopySafeAsync(proc.StandardOutput.BaseStream, ns, _cts.Token);
                await Task.WhenAny(up, down).ConfigureAwait(false);
                try { proc.StandardInput.Close(); } catch { }
                await Task.WhenAll(Task.WhenAny(up, Task.Delay(200)), Task.WhenAny(down, Task.Delay(200))).ConfigureAwait(false);
            }
            catch { }
            finally
            {
                if (proc is not null)
                {
                    lock (_lock) _procs.Remove(proc);
                    try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                    proc.Dispose();
                }
            }
        }

        private static async Task CopySafeAsync(Stream src, Stream dst, CancellationToken ct)
        {
            byte[] buf = new byte[16 * 1024];
            try
            {
                while (!ct.IsCancellationRequested)
                {
                    int n = await src.ReadAsync(buf, ct).ConfigureAwait(false);
                    if (n <= 0) break;
                    await dst.WriteAsync(buf.AsMemory(0, n), ct).ConfigureAwait(false);
                    await dst.FlushAsync(ct).ConfigureAwait(false);
                }
            }
            catch { }
        }

        public async ValueTask DisposeAsync()
        {
            try { await _cts.CancelAsync().ConfigureAwait(false); } catch { }
            try { _listener.Stop(); } catch { }
            List<Process> snap;
            lock (_lock) { snap = [.. _procs]; _procs.Clear(); }
            foreach (var p in snap)
            {
                try { if (!p.HasExited) p.Kill(entireProcessTree: true); } catch { }
                p.Dispose();
            }
            try { await _acceptLoop.WaitAsync(TimeSpan.FromMilliseconds(200)).ConfigureAwait(false); } catch { }
            _cts.Dispose();
        }
    }
}
