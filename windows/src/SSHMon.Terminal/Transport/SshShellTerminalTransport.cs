using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Security.Authentication;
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

    /// <summary>
    /// Optional host-key verification callback invoked for both jump and target SSH connections.
    /// Parameters: <c>(logicalHost, logicalPort, algorithm, hostKeyBlob, isJumpHost)</c> -> <c>canTrust</c>.
    /// Always receives the logical host/port even when connecting via loopback tunnels or jump forwarding.
    /// </summary>
    public Func<string, int, string, byte[], bool, bool>? HostKeyVerifier { get; init; }

    /// <summary>
    /// Fail-closed by default. When <c>false</c> and <see cref="HostKeyVerifier"/> is null,
    /// SSH host-key verification rejects the connection to prevent MITM attacks.
    /// </summary>
    public bool AllowUntrustedHostKeyFallback { get; init; } = false;

    /// <summary>
    /// Optional remote Mesh peer node ID for Mesh subnet penetration SSH (<c>sshmon-netd dial-tcp</c>).
    /// </summary>
    public string? MeshPeerNodeId { get; init; }

    /// <summary>
    /// Optional local <c>sshmon-netd</c> control socket path used together with <see cref="MeshPeerNodeId"/>.
    /// </summary>
    public string? MeshControlSocketPath { get; init; }

    /// <summary>
    /// Enables SSH keepalive interval (20s) and active RTT heartbeat probes; disables keepalive when false.
    /// </summary>
    public bool KeepAliveEnabled { get; init; } = true;
}

/// <summary>
/// Native SSH interactive PTY transport built on SSH.NET's SshClient.CreateShellStream.
/// Supports direct connections, single-hop jump hosts (ProxyJump), TUN-bypass direct-dial,
/// Mesh subnet penetration (<c>dial-tcp</c>), fail-closed host-key verification, async PTY resizes,
/// background async read loop, and RTT keepalive probes.
/// </summary>
public sealed class SshShellTerminalTransport : ITerminalTransport
{
    private static readonly MethodInfo? CachedPublicChangeWindowSize = typeof(ShellStream).GetMethod(
        "ChangeWindowSize",
        BindingFlags.Instance | BindingFlags.Public,
        new[] { typeof(uint), typeof(uint), typeof(uint), typeof(uint) });

    private static readonly FieldInfo? CachedChannelField = typeof(ShellStream).GetField(
        "_channel",
        BindingFlags.Instance | BindingFlags.NonPublic);

    private static MethodInfo? _cachedSendWindowChangeRequest;

    private readonly SshConnectionOptions _options;
    private readonly SemaphoreSlim _writeLock = new(1, 1);
    private readonly List<IDisposable> _authDisposables = [];
    private readonly object _authLock = new();

    private SshClient? _jumpClient;
    private ForwardedPortLocal? _jumpForward;
    private NetdTcpTunnelBridge? _tunnelBridge;
    private SshClient? _client;
    private ShellStream? _shellStream;
    private CancellationTokenSource? _sessionCts;
    private Task? _readLoopTask;
    private Task? _rttLoopTask;

    private volatile bool _isConnected;
    private int _disposed;
    private string? _hostKeyRejectionReason;

    public bool IsConnected => _isConnected;

    public string RouteLabel
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(_options.MeshPeerNodeId))
            {
                return "Mesh 穿透 SSH";
            }
            if (_options.JumpHost is not null)
            {
                return "跳板 SSH";
            }
            if (_options.BypassTun)
            {
                return "直连绕过 TUN";
            }
            return "SSH 直连";
        }
    }

    public event EventHandler<ReadOnlyMemory<byte>>? DataReceived;
    public event EventHandler<TerminalTransportStatusChangedEventArgs>? StatusChanged;
    public event EventHandler<int>? RttUpdated;

    public SshShellTerminalTransport(SshConnectionOptions options)
    {
        _options = options ?? throw new ArgumentNullException(nameof(options));
    }

    /// <summary>
    /// Formats a host and port for CLI targets, bracketing IPv6 literals as <c>[host]:port</c>.
    /// </summary>
    public static string FormatHostPort(string host, int port)
    {
        string trimmed = (host ?? string.Empty).Trim();
        if (trimmed.StartsWith('[') && trimmed.EndsWith(']'))
        {
            return $"{trimmed}:{port}";
        }
        if (trimmed.Contains(':'))
        {
            return $"[{trimmed}]:{port}";
        }
        return $"{trimmed}:{port}";
    }

    public async Task ConnectAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

        await DisconnectAsync(cancellationToken).ConfigureAwait(false);
        _hostKeyRejectionReason = null;
        RaiseStatus(TerminalTransportStatus.Connecting, $"Connecting to {_options.Host}:{_options.Port}...");

        try
        {
            string targetHost = _options.Host;
            int targetPort = _options.Port;
            TimeSpan keepAliveInterval = _options.KeepAliveEnabled
                ? TimeSpan.FromSeconds(20)
                : Timeout.InfiniteTimeSpan;

            if (!string.IsNullOrWhiteSpace(_options.MeshPeerNodeId))
            {
                string peerNodeId = _options.MeshPeerNodeId.Trim();
                if (peerNodeId.StartsWith('-'))
                {
                    throw new ArgumentException("Invalid Mesh peer node ID.", nameof(_options.MeshPeerNodeId));
                }

                if (string.IsNullOrWhiteSpace(_options.MeshControlSocketPath) ||
                    string.IsNullOrWhiteSpace(_options.DirectDialNetdPath) ||
                    !File.Exists(_options.DirectDialNetdPath))
                {
                    throw new InvalidOperationException("Mesh 穿透 SSH 需要有效的 sshmon-netd 与控制通道路径。");
                }

                _tunnelBridge = NetdTcpTunnelBridge.CreateMeshDialTcp(
                    _options.DirectDialNetdPath,
                    _options.MeshControlSocketPath,
                    peerNodeId,
                    _options.Host,
                    _options.Port);
                targetHost = "127.0.0.1";
                targetPort = _tunnelBridge.LocalPort;
            }
            else if (_options.JumpHost is not null)
            {
                var jumpOpt = _options.JumpHost;
                var jumpInfo = BuildConnectionInfo(jumpOpt, jumpOpt.Host, jumpOpt.Port);
                _jumpClient = new SshClient(jumpInfo)
                {
                    KeepAliveInterval = keepAliveInterval
                };
                WireHostKeyVerification(
                    _jumpClient,
                    jumpOpt.Host,
                    jumpOpt.Port,
                    isJumpHost: true,
                    jumpOpt.HostKeyVerifier ?? _options.HostKeyVerifier,
                    jumpOpt.AllowUntrustedHostKeyFallback || _options.AllowUntrustedHostKeyFallback);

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
                _tunnelBridge = NetdTcpTunnelBridge.CreateDirectDial(
                    _options.DirectDialNetdPath,
                    _options.Host,
                    _options.Port,
                    timeoutSec);
                targetHost = "127.0.0.1";
                targetPort = _tunnelBridge.LocalPort;
            }

            var targetInfo = BuildConnectionInfo(_options, targetHost, targetPort);
            _client = new SshClient(targetInfo)
            {
                KeepAliveInterval = keepAliveInterval
            };
            WireHostKeyVerification(
                _client,
                _options.Host,
                _options.Port,
                isJumpHost: false,
                _options.HostKeyVerifier,
                _options.AllowUntrustedHostKeyFallback);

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
            if (_options.KeepAliveEnabled)
            {
                _rttLoopTask = Task.Run(() => RttHeartbeatLoopAsync(_sessionCts.Token), CancellationToken.None);
            }
        }
        catch (Exception ex)
        {
            string? rejection = _hostKeyRejectionReason;
            await CleanupResourcesAsync().ConfigureAwait(false);

            if (!string.IsNullOrEmpty(rejection))
            {
                RaiseStatus(TerminalTransportStatus.Failed, rejection);
                throw new AuthenticationException(rejection, ex);
            }

            RaiseStatus(TerminalTransportStatus.Failed, ex.Message);
            throw;
        }
    }

    public async Task SendAsync(ReadOnlyMemory<byte> data, CancellationToken cancellationToken = default)
    {
        if (!_isConnected || _shellStream is null || data.IsEmpty || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        bool acquired = false;
        try
        {
            await _writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            acquired = true;

            var stream = _shellStream;
            if (stream is not null && _isConnected)
            {
                await stream.WriteAsync(data, cancellationToken).ConfigureAwait(false);
                await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (acquired)
            {
                try { _writeLock.Release(); } catch (ObjectDisposedException) { }
            }
        }
    }

    public async Task ResizeAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        if (!_isConnected || _shellStream is null || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        uint safeCols = (uint)Math.Max(2, cols);
        uint safeRows = (uint)Math.Max(1, rows);

        await Task.Run(async () =>
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                return;
            }

            bool acquired = false;
            try
            {
                await _writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
                acquired = true;

                var stream = _shellStream;
                if (!_isConnected || stream is null)
                {
                    return;
                }

                SendWindowChange(stream, safeCols, safeRows);
            }
            catch
            {
                // Ignore transient resize errors during teardown or cancellation
            }
            finally
            {
                if (acquired)
                {
                    try { _writeLock.Release(); } catch (ObjectDisposedException) { }
                }
            }
        }, CancellationToken.None).ConfigureAwait(false);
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
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        await CleanupResourcesAsync().ConfigureAwait(false);
        _writeLock.Dispose();
    }

    private void WireHostKeyVerification(
        SshClient client,
        string logicalHost,
        int logicalPort,
        bool isJumpHost,
        Func<string, int, string, byte[], bool, bool>? verifier,
        bool allowUntrustedFallback)
    {
        client.HostKeyReceived += (_, e) =>
        {
            string algorithm = e.HostKeyName ?? string.Empty;
            byte[] hostKeyBlob = e.HostKey ?? Array.Empty<byte>();
            string role = isJumpHost ? "跳板机" : "目标主机";

            if (verifier is not null)
            {
                bool trusted;
                try
                {
                    trusted = verifier(logicalHost, logicalPort, algorithm, hostKeyBlob, isJumpHost);
                }
                catch (Exception ex)
                {
                    _hostKeyRejectionReason = $"{role} {logicalHost}:{logicalPort} 主机密钥校验失败: {ex.Message}";
                    e.CanTrust = false;
                    return;
                }

                e.CanTrust = trusted;
                if (!trusted)
                {
                    _hostKeyRejectionReason = $"{role} {logicalHost}:{logicalPort} ({algorithm}) 主机密钥未通过校验，已拒绝连接。";
                }
                return;
            }

            if (allowUntrustedFallback)
            {
                e.CanTrust = true;
                return;
            }

            _hostKeyRejectionReason = $"未配置主机密钥校验器，已按安全默认策略拒绝连接 {role} {logicalHost}:{logicalPort} ({algorithm})。";
            e.CanTrust = false;
        };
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
#pragma warning disable CS0618 // Direct probe needed to measure active RTT on SSH.NET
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

        var cts = _sessionCts;
        _sessionCts = null;
        if (cts is not null)
        {
            try { await cts.CancelAsync().ConfigureAwait(false); } catch { }
        }

        // Dispose shell stream first so any blocking ReadAsync unblocks promptly
        var stream = _shellStream;
        _shellStream = null;
        try { stream?.Dispose(); } catch { }

        var readLoop = _readLoopTask;
        _readLoopTask = null;
        if (readLoop is not null)
        {
            try { await readLoop.WaitAsync(TimeSpan.FromMilliseconds(500)).ConfigureAwait(false); } catch { }
        }

        var rttLoop = _rttLoopTask;
        _rttLoopTask = null;
        if (rttLoop is not null)
        {
            try { await rttLoop.WaitAsync(TimeSpan.FromMilliseconds(500)).ConfigureAwait(false); } catch { }
        }

        try { cts?.Dispose(); } catch { }

        var client = _client;
        _client = null;
        try { client?.Disconnect(); } catch { }
        try { client?.Dispose(); } catch { }

        var jumpForward = _jumpForward;
        _jumpForward = null;
        try { jumpForward?.Stop(); } catch { }
        try { jumpForward?.Dispose(); } catch { }

        var jumpClient = _jumpClient;
        _jumpClient = null;
        try { jumpClient?.Disconnect(); } catch { }
        try { jumpClient?.Dispose(); } catch { }

        var tunnel = _tunnelBridge;
        _tunnelBridge = null;
        if (tunnel is not null)
        {
            await tunnel.DisposeAsync().ConfigureAwait(false);
        }

        DisposeAuthResources();
    }

    private void DisposeAuthResources()
    {
        List<IDisposable> snap;
        lock (_authLock)
        {
            if (_authDisposables.Count == 0)
            {
                return;
            }
            snap = [.. _authDisposables];
            _authDisposables.Clear();
        }

        foreach (var item in snap)
        {
            try { item.Dispose(); } catch { }
        }
    }

    private void TrackAuthDisposable(IDisposable resource)
    {
        lock (_authLock)
        {
            _authDisposables.Add(resource);
        }
    }

    private void RaiseStatus(TerminalTransportStatus status, string? message = null)
        => StatusChanged?.Invoke(this, new TerminalTransportStatusChangedEventArgs(status, message));

    private ConnectionInfo BuildConnectionInfo(SshConnectionOptions opt, string host, int port)
    {
        var authMethods = new List<AuthenticationMethod>();

        if (!string.IsNullOrEmpty(opt.PrivateKeyContent))
        {
            using var keyStream = new MemoryStream(Encoding.UTF8.GetBytes(opt.PrivateKeyContent));
            var keyFile = string.IsNullOrEmpty(opt.PrivateKeyPassphrase)
                ? new PrivateKeyFile(keyStream)
                : new PrivateKeyFile(keyStream, opt.PrivateKeyPassphrase);
            TrackAuthDisposable(keyFile);
            authMethods.Add(new PrivateKeyAuthenticationMethod(opt.Username, keyFile));
        }
        else if (!string.IsNullOrEmpty(opt.PrivateKeyPath) && File.Exists(opt.PrivateKeyPath))
        {
            var keyFile = string.IsNullOrEmpty(opt.PrivateKeyPassphrase)
                ? new PrivateKeyFile(opt.PrivateKeyPath)
                : new PrivateKeyFile(opt.PrivateKeyPath, opt.PrivateKeyPassphrase);
            TrackAuthDisposable(keyFile);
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

        foreach (var method in authMethods)
        {
            if (method is IDisposable disposableMethod)
            {
                TrackAuthDisposable(disposableMethod);
            }
        }

        return new ConnectionInfo(host, port, opt.Username, authMethods.ToArray())
        {
            Timeout = opt.ConnectTimeout
        };
    }

    private static void SendWindowChange(ShellStream stream, uint cols, uint rows)
    {
        if (CachedPublicChangeWindowSize is not null)
        {
            CachedPublicChangeWindowSize.Invoke(stream, new object[] { cols, rows, 0u, 0u });
            return;
        }

        object? channel = CachedChannelField?.GetValue(stream);
        if (channel is null)
        {
            return;
        }

        var sendWinChange = Volatile.Read(ref _cachedSendWindowChangeRequest);
        if (sendWinChange is null || sendWinChange.DeclaringType != channel.GetType())
        {
            sendWinChange = channel.GetType().GetMethod(
                "SendWindowChangeRequest",
                BindingFlags.Instance | BindingFlags.Public,
                new[] { typeof(uint), typeof(uint), typeof(uint), typeof(uint) });
            if (sendWinChange is not null)
            {
                Volatile.Write(ref _cachedSendWindowChangeRequest, sendWinChange);
            }
        }

        sendWinChange?.Invoke(channel, new object[] { cols, rows, 0u, 0u });
    }

    /// <summary>
    /// Single-use loopback TCP bridge backed by <c>sshmon-netd</c> supporting both TUN-bypass
    /// <c>direct-dial</c> and Mesh subnet penetration <c>dial-tcp</c>.
    /// Stops listening immediately after accepting the single SSH connection and drains stderr concurrently
    /// to prevent Windows 4 KiB pipe buffer deadlocks.
    /// </summary>
    private sealed class NetdTcpTunnelBridge : IAsyncDisposable
    {
        private readonly string _netdPath;
        private readonly string[] _arguments;
        private readonly TcpListener _listener;
        private readonly CancellationTokenSource _cts = new();
        private readonly List<Process> _procs = [];
        private readonly List<Task> _pumpTasks = [];
        private readonly object _lock = new();
        private readonly Task _acceptLoop;
        private bool _disposed;

        public int LocalPort => ((IPEndPoint)_listener.LocalEndpoint).Port;

        public static NetdTcpTunnelBridge CreateDirectDial(
            string netdPath,
            string targetHost,
            int targetPort,
            int timeoutSeconds)
        {
            string[] args =
            [
                "direct-dial",
                "--target",
                FormatHostPort(targetHost, targetPort),
                "--timeout",
                timeoutSeconds.ToString()
            ];
            return new NetdTcpTunnelBridge(netdPath, args);
        }

        public static NetdTcpTunnelBridge CreateMeshDialTcp(
            string netdPath,
            string controlSocketPath,
            string peerNodeId,
            string targetHost,
            int targetPort)
        {
            string[] args =
            [
                "dial-tcp",
                "--control-socket",
                controlSocketPath,
                "--peer",
                peerNodeId,
                "--target",
                FormatHostPort(targetHost, targetPort)
            ];
            return new NetdTcpTunnelBridge(netdPath, args);
        }

        private NetdTcpTunnelBridge(string netdPath, string[] arguments)
        {
            _netdPath = netdPath;
            _arguments = arguments;
            _listener = new TcpListener(IPAddress.Loopback, 0);
            _listener.Start(1);
            _acceptLoop = Task.Run(AcceptSingleConnectionAsync, CancellationToken.None);
        }

        private async Task AcceptSingleConnectionAsync()
        {
            TcpClient? tcp = null;
            try
            {
                tcp = await _listener.AcceptTcpClientAsync(_cts.Token).ConfigureAwait(false);
            }
            catch
            {
                return;
            }
            finally
            {
                // Close listening port immediately after accepting our single SSH connection
                // so 127.0.0.1:LocalPort is never left exposed to unrelated local processes.
                try { _listener.Stop(); } catch { }
            }

            if (tcp is null)
            {
                return;
            }

            Task pumpTask;
            lock (_lock)
            {
                if (_disposed)
                {
                    tcp.Dispose();
                    return;
                }
                pumpTask = Task.Run(() => PumpAsync(tcp), CancellationToken.None);
                _pumpTasks.Add(pumpTask);
            }

            try
            {
                await pumpTask.ConfigureAwait(false);
            }
            catch
            {
            }
        }

        private async Task PumpAsync(TcpClient tcp)
        {
            using var client = tcp;
            client.NoDelay = true;
            Process? proc = null;
            bool registered = false;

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

                foreach (string arg in _arguments)
                {
                    psi.ArgumentList.Add(arg);
                }

                proc = Process.Start(psi);
                if (proc is null)
                {
                    return;
                }

                lock (_lock)
                {
                    if (_disposed)
                    {
                        try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                        try { proc.Dispose(); } catch { }
                        proc = null;
                        return;
                    }
                    _procs.Add(proc);
                    registered = true;
                }

                using var ns = client.GetStream();
                var up = CopySafeAsync(ns, proc.StandardInput.BaseStream, _cts.Token);
                var down = CopySafeAsync(proc.StandardOutput.BaseStream, ns, _cts.Token);
                var errDrain = DrainStreamAsync(proc.StandardError.BaseStream, _cts.Token);

                await Task.WhenAny(up, down).ConfigureAwait(false);
                try { proc.StandardInput.Close(); } catch { }
                try { client.Client.Shutdown(SocketShutdown.Both); } catch { }

                await Task.WhenAll(
                    WaitBoundedAsync(up, 250),
                    WaitBoundedAsync(down, 250),
                    WaitBoundedAsync(errDrain, 250)).ConfigureAwait(false);
            }
            catch
            {
            }
            finally
            {
                if (proc is not null)
                {
                    bool shouldCleanup;
                    lock (_lock)
                    {
                        shouldCleanup = registered && _procs.Remove(proc);
                    }

                    if (shouldCleanup)
                    {
                        try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                        try { proc.Dispose(); } catch { }
                    }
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
                    if (n <= 0)
                    {
                        break;
                    }
                    await dst.WriteAsync(buf.AsMemory(0, n), ct).ConfigureAwait(false);
                    await dst.FlushAsync(ct).ConfigureAwait(false);
                }
            }
            catch
            {
            }
        }

        private static async Task DrainStreamAsync(Stream src, CancellationToken ct)
        {
            byte[] discard = new byte[4 * 1024];
            try
            {
                while (!ct.IsCancellationRequested)
                {
                    int n = await src.ReadAsync(discard, ct).ConfigureAwait(false);
                    if (n <= 0)
                    {
                        break;
                    }
                }
            }
            catch
            {
            }
        }

        private static async Task WaitBoundedAsync(Task task, int milliseconds)
        {
            try
            {
                await task.WaitAsync(TimeSpan.FromMilliseconds(milliseconds)).ConfigureAwait(false);
            }
            catch
            {
            }
        }

        public async ValueTask DisposeAsync()
        {
            List<Process> procSnap;
            List<Task> pumpSnap;
            lock (_lock)
            {
                if (_disposed)
                {
                    return;
                }
                _disposed = true;
                procSnap = [.. _procs];
                _procs.Clear();
                pumpSnap = [.. _pumpTasks];
                _pumpTasks.Clear();
            }

            try { await _cts.CancelAsync().ConfigureAwait(false); } catch { }
            try { _listener.Stop(); } catch { }

            foreach (var p in procSnap)
            {
                try { if (!p.HasExited) p.Kill(entireProcessTree: true); } catch { }
                try { p.Dispose(); } catch { }
            }

            await WaitBoundedAsync(_acceptLoop, 500).ConfigureAwait(false);
            foreach (var pump in pumpSnap)
            {
                await WaitBoundedAsync(pump, 500).ConfigureAwait(false);
            }

            _cts.Dispose();
        }
    }
}
