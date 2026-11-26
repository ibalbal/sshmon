using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using Renci.SshNet;
using Renci.SshNet.Common;
using SSHMon.Core.Models;
using SSHMon.Core.Security;
using ModelAuthMethod = SSHMon.Core.Models.AuthenticationMethod;

namespace SSHMon.Core.Ssh;

/// <summary>
/// Loopback TCP bridge over <c>sshmon-netd.exe dial-tcp</c> enabling native SSH.NET connections
/// through a Mesh peer subnet without requiring OpenSSH ProxyCommand.
/// </summary>
internal sealed class MeshTcpBridge : IAsyncDisposable
{
    private readonly string _netdPath;
    private readonly string? _controlSocket;
    private readonly string? _peerNodeId;
    private readonly string _targetHost;
    private readonly int _targetPort;
    private readonly int _directDialTimeoutSeconds;
    private readonly bool _isDirectDial;
    private readonly TcpListener _listener;
    private readonly CancellationTokenSource _cts = new();
    private readonly CancellationToken _token;
    private readonly List<Process> _childProcesses = [];
    private readonly ConcurrentDictionary<Guid, Task> _clientTasks = new();
    private readonly object _lock = new();
    private readonly Task _acceptLoop;
    private int _disposed;

    public int LocalPort => ((IPEndPoint)_listener.LocalEndpoint).Port;

    internal static string FormatHostPort(string host, int port)
    {
        string clean = (host ?? string.Empty).Trim();
        if (clean.StartsWith('[') && clean.EndsWith(']'))
        {
            return $"{clean}:{port}";
        }

        if (clean.Contains(':'))
        {
            return $"[{clean}]:{port}";
        }

        return $"{clean}:{port}";
    }

    public MeshTcpBridge(string netdPath, string controlSocket, string peerNodeId, string targetHost, int targetPort)
    {
        if (!MeshNodeIdValidator.IsValid(peerNodeId))
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Authentication, "组网节点标识无效。");
        }

        if (string.IsNullOrWhiteSpace(netdPath) || !File.Exists(netdPath))
        {
            throw new SshConnectionException(SshErrorCode.LocalPreparationFailed, SshConnectionStage.Authentication, "找不到组网辅助组件 sshmon-netd.exe。");
        }

        if (string.IsNullOrWhiteSpace(controlSocket))
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Authentication, "本地组网控制套接字路径无效。");
        }

        _netdPath = netdPath;
        _controlSocket = controlSocket;
        _peerNodeId = peerNodeId;
        _targetHost = targetHost;
        _targetPort = targetPort;
        _isDirectDial = false;
        _token = _cts.Token;

        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        _acceptLoop = Task.Run(AcceptLoopAsync);
    }

    private MeshTcpBridge(string netdPath, string targetHost, int targetPort, int timeoutSeconds)
    {
        _netdPath = netdPath;
        _targetHost = targetHost;
        _targetPort = targetPort;
        _directDialTimeoutSeconds = Math.Clamp(timeoutSeconds, 5, 300);
        _isDirectDial = true;
        _token = _cts.Token;

        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start();
        _acceptLoop = Task.Run(AcceptLoopAsync);
    }

    public static MeshTcpBridge CreateDirectDial(string netdPath, string targetHost, int targetPort, int timeoutSeconds) =>
        new(netdPath, targetHost, targetPort, timeoutSeconds);

    private async Task AcceptLoopAsync()
    {
        try
        {
            while (!_token.IsCancellationRequested && Volatile.Read(ref _disposed) == 0)
            {
                TcpClient client = await _listener.AcceptTcpClientAsync(_token).ConfigureAwait(false);
                if (Volatile.Read(ref _disposed) != 0)
                {
                    try { client.Dispose(); } catch { }
                    break;
                }

                Guid id = Guid.NewGuid();
                var task = HandleClientTrackedAsync(id, client);
                _clientTasks[id] = task;
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
        catch (SocketException)
        {
        }
    }

    private async Task HandleClientTrackedAsync(Guid id, TcpClient client)
    {
        try
        {
            await HandleClientAsync(client).ConfigureAwait(false);
        }
        finally
        {
            _clientTasks.TryRemove(id, out _);
        }
    }

    private async Task HandleClientAsync(TcpClient client)
    {
        using var tcp = client;
        tcp.NoDelay = true;
        Process? proc = null;

        try
        {
            if (Volatile.Read(ref _disposed) != 0 || _token.IsCancellationRequested)
            {
                return;
            }

            string targetArg = FormatHostPort(_targetHost, _targetPort);
            var psi = new ProcessStartInfo
            {
                FileName = _netdPath,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            if (_isDirectDial)
            {
                psi.ArgumentList.Add("direct-dial");
                psi.ArgumentList.Add("--target");
                psi.ArgumentList.Add(targetArg);
                psi.ArgumentList.Add("--timeout");
                psi.ArgumentList.Add(_directDialTimeoutSeconds.ToString());
            }
            else
            {
                psi.ArgumentList.Add("dial-tcp");
                psi.ArgumentList.Add("--control-socket");
                psi.ArgumentList.Add(_controlSocket!);
                psi.ArgumentList.Add("--peer");
                psi.ArgumentList.Add(_peerNodeId!);
                psi.ArgumentList.Add("--target");
                psi.ArgumentList.Add(targetArg);
            }

            proc = Process.Start(psi);
            if (proc is null)
            {
                return;
            }

            bool alreadyDisposed;
            lock (_lock)
            {
                alreadyDisposed = Volatile.Read(ref _disposed) != 0;
                if (!alreadyDisposed)
                {
                    _childProcesses.Add(proc);
                }
            }

            if (alreadyDisposed)
            {
                return;
            }

            using var stream = tcp.GetStream();
            var pumpUp = CopyStreamSafeAsync(stream, proc.StandardInput.BaseStream, _token);
            var pumpDown = CopyStreamSafeAsync(proc.StandardOutput.BaseStream, stream, _token);
            var drainErr = DrainStreamSafeAsync(proc.StandardError.BaseStream, _token);

            await Task.WhenAny(pumpUp, pumpDown).ConfigureAwait(false);
            try { proc.StandardInput.Close(); } catch { }
            await Task.WhenAll(
                Task.WhenAny(pumpUp, Task.Delay(250)),
                Task.WhenAny(pumpDown, Task.Delay(250)),
                Task.WhenAny(drainErr, Task.Delay(100))).ConfigureAwait(false);
        }
        catch
        {
            // Bridge closed
        }
        finally
        {
            if (proc is not null)
            {
                lock (_lock)
                {
                    _childProcesses.Remove(proc);
                }

                try
                {
                    if (!proc.HasExited)
                    {
                        proc.Kill(entireProcessTree: true);
                    }
                }
                catch
                {
                }

                try { proc.Dispose(); } catch { }
            }
        }
    }

    private static async Task CopyStreamSafeAsync(Stream source, Stream destination, CancellationToken ct)
    {
        byte[] buffer = new byte[16_384];
        try
        {
            while (!ct.IsCancellationRequested)
            {
                int read = await source.ReadAsync(buffer, ct).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }

                await destination.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                await destination.FlushAsync(ct).ConfigureAwait(false);
            }
        }
        catch
        {
            // EOF or cancelled
        }
    }

    private static async Task DrainStreamSafeAsync(Stream stream, CancellationToken ct)
    {
        byte[] buffer = new byte[4_096];
        try
        {
            while (!ct.IsCancellationRequested)
            {
                int read = await stream.ReadAsync(buffer, ct).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }
            }
        }
        catch
        {
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        try { await _cts.CancelAsync().ConfigureAwait(false); } catch { }
        try { _listener.Stop(); } catch { }

        // Kill active child processes without disposing them yet so HandleClientAsync can unwind cleanly
        List<Process> snapshot;
        lock (_lock)
        {
            snapshot = [.. _childProcesses];
        }

        foreach (var proc in snapshot)
        {
            try
            {
                if (!proc.HasExited)
                {
                    proc.Kill(entireProcessTree: true);
                }
            }
            catch
            {
            }
        }

        try { await _acceptLoop.WaitAsync(TimeSpan.FromMilliseconds(300)).ConfigureAwait(false); } catch { }

        Task[] activeClients = _clientTasks.Values.ToArray();
        if (activeClients.Length > 0)
        {
            try { await Task.WhenAll(activeClients).WaitAsync(TimeSpan.FromSeconds(1)).ConfigureAwait(false); } catch { }
        }

        List<Process> leftovers;
        lock (_lock)
        {
            leftovers = [.. _childProcesses];
            _childProcesses.Clear();
        }

        foreach (var proc in leftovers)
        {
            try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
            try { proc.Dispose(); } catch { }
        }

        _cts.Dispose();
    }
}

internal sealed class SshSessionAuthMaterial
{
    public required string ConnectHost { get; init; }
    public required int ConnectPort { get; init; }
    public required string Username { get; init; }
    public required TimeSpan Timeout { get; init; }
    public string? Password { get; init; }
    public List<(string KeyPath, string? Passphrase)> KeySpecs { get; init; } = [];

    public (ConnectionInfo Info, List<IDisposable> Disposables) CreateFreshConnectionInfo()
    {
        var methods = new List<Renci.SshNet.AuthenticationMethod>();
        var disposables = new List<IDisposable>();

        if (KeySpecs.Count > 0)
        {
            var keySources = new List<IPrivateKeySource>(KeySpecs.Count);
            foreach (var (keyPath, passphrase) in KeySpecs)
            {
                try
                {
                    var key = string.IsNullOrEmpty(passphrase)
                        ? new PrivateKeyFile(keyPath)
                        : new PrivateKeyFile(keyPath, passphrase);
                    keySources.Add(key);
                    disposables.Add(key);
                }
                catch
                {
                    // Skip key if removed since initial connect
                }
            }

            if (keySources.Count > 0)
            {
                methods.Add(new PrivateKeyAuthenticationMethod(Username, keySources.ToArray()));
            }
        }

        if (!string.IsNullOrEmpty(Password))
        {
            methods.Add(new PasswordAuthenticationMethod(Username, Password));
        }

        var kb = new KeyboardInteractiveAuthenticationMethod(Username);
        string? pwd = Password;
        kb.AuthenticationPrompt += (_, args) =>
        {
            foreach (var prompt in args.Prompts)
            {
                prompt.Response = !string.IsNullOrEmpty(pwd) && prompt.Request.Contains("password", StringComparison.OrdinalIgnoreCase)
                    ? pwd
                    : string.Empty;
            }
        };
        methods.Add(kb);

        var info = new ConnectionInfo(ConnectHost, ConnectPort, Username, methods.ToArray())
        {
            Timeout = Timeout,
            RetryAttempts = 1
        };

        return (info, disposables);
    }
}

/// <summary>
/// Owns an authenticated native <see cref="SshClient"/> (plus optional Jump host <see cref="SshClient"/> +
/// <see cref="ForwardedPortLocal"/> or <see cref="MeshTcpBridge"/>) supporting in-process channel multiplexing
/// for monitoring, interactive terminals, CWD probing, and SFTP.
/// </summary>
public sealed class SshMultiplexedClient : IAsyncDisposable
{
    private readonly SshClient? _jumpClient;
    private readonly ForwardedPortLocal? _forwardedPort;
    private readonly MeshTcpBridge? _meshBridge;
    private readonly string? _verifiedHostKeyName;
    private readonly byte[]? _verifiedHostKey;
    private readonly SshSessionAuthMaterial? _sftpAuthMaterial;
    private readonly bool _keepAliveEnabled;
    private readonly object _disposablesLock = new();
    private readonly List<IDisposable> _ownedDisposables;
    private int _disposed;

    public SshClient TargetClient { get; }
    public ServerDefinition Server { get; }
    public SshSessionProfile Profile { get; }
    public string EffectiveConnectHost { get; }
    public int EffectiveConnectPort { get; }
    public bool CredentialWarning { get; }

    public bool IsConnected => Volatile.Read(ref _disposed) == 0 && TargetClient.IsConnected && (_jumpClient is null || _jumpClient.IsConnected);

    internal SshMultiplexedClient(
        ServerDefinition server,
        SshSessionProfile profile,
        SshClient targetClient,
        string effectiveConnectHost,
        int effectiveConnectPort,
        bool credentialWarning,
        string? verifiedHostKeyName,
        byte[]? verifiedHostKey,
        SshSessionAuthMaterial? sftpAuthMaterial,
        bool keepAliveEnabled,
        List<IDisposable> ownedDisposables,
        SshClient? jumpClient = null,
        ForwardedPortLocal? forwardedPort = null,
        MeshTcpBridge? meshBridge = null)
    {
        Server = server;
        Profile = profile;
        TargetClient = targetClient;
        EffectiveConnectHost = effectiveConnectHost;
        EffectiveConnectPort = effectiveConnectPort;
        CredentialWarning = credentialWarning;
        _verifiedHostKeyName = verifiedHostKeyName;
        _verifiedHostKey = verifiedHostKey;
        _sftpAuthMaterial = sftpAuthMaterial;
        _keepAliveEnabled = keepAliveEnabled;
        _ownedDisposables = ownedDisposables;
        _jumpClient = jumpClient;
        _forwardedPort = forwardedPort;
        _meshBridge = meshBridge;
    }

    /// <summary>
    /// Creates an <see cref="SftpClient"/> using fresh connection info/authentication methods over the
    /// same jump/mesh tunnel, enforcing exact constant-time host-key pinning against the master session's verified key.
    /// </summary>
    public async Task<SftpClient> CreateConnectedSftpClientAsync(CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (_verifiedHostKey is null || string.IsNullOrEmpty(_verifiedHostKeyName))
        {
            throw new SshConnectionException(
                SshErrorCode.HostTrustFailed,
                SshConnectionStage.Multiplexing,
                "主 SSH 会话缺少已验证的主机密钥指纹，拒绝建立 SFTP 子连接。");
        }

        List<IDisposable> sftpDisposables = [];
        ConnectionInfo connInfo;
        if (_sftpAuthMaterial is not null)
        {
            (connInfo, sftpDisposables) = _sftpAuthMaterial.CreateFreshConnectionInfo();
        }
        else
        {
            connInfo = TargetClient.ConnectionInfo;
        }

        var sftp = new SftpClient(connInfo)
        {
            KeepAliveInterval = _keepAliveEnabled ? TimeSpan.FromSeconds(20) : Timeout.InfiniteTimeSpan,
            OperationTimeout = TimeSpan.FromSeconds(30)
        };

        string pinnedAlg = KnownHostsStore.NormalizeKeyAlgorithm(_verifiedHostKeyName);
        byte[] pinnedKey = _verifiedHostKey;
        sftp.HostKeyReceived += (_, e) =>
        {
            e.CanTrust = e.HostKey is not null
                && string.Equals(KnownHostsStore.NormalizeKeyAlgorithm(e.HostKeyName), pinnedAlg, StringComparison.Ordinal)
                && CryptographicOperations.FixedTimeEquals(e.HostKey, pinnedKey);
        };

        try
        {
            await sftp.ConnectAsync(cancellationToken).ConfigureAwait(false);

            bool disposeNow = false;
            lock (_disposablesLock)
            {
                if (Volatile.Read(ref _disposed) != 0)
                {
                    disposeNow = true;
                }
                else if (sftpDisposables.Count > 0)
                {
                    _ownedDisposables.AddRange(sftpDisposables);
                }
            }

            if (disposeNow)
            {
                try { sftp.Disconnect(); } catch { }
                try { sftp.Dispose(); } catch { }
                DisposeAll(sftpDisposables);
                throw new ObjectDisposedException(nameof(SshMultiplexedClient));
            }

            return sftp;
        }
        catch
        {
            try { sftp.Dispose(); } catch { }
            DisposeAll(sftpDisposables);
            throw;
        }
    }

    internal static void DisposeAll(IEnumerable<IDisposable> disposables)
    {
        foreach (var d in disposables)
        {
            try { d.Dispose(); } catch { }
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        try { TargetClient.Disconnect(); } catch { }
        try { TargetClient.Dispose(); } catch { }

        if (_forwardedPort is not null)
        {
            try { _forwardedPort.Stop(); } catch { }
            try { _forwardedPort.Dispose(); } catch { }
        }

        if (_jumpClient is not null)
        {
            try { _jumpClient.Disconnect(); } catch { }
            try { _jumpClient.Dispose(); } catch { }
        }

        if (_meshBridge is not null)
        {
            await _meshBridge.DisposeAsync().ConfigureAwait(false);
        }

        List<IDisposable> toDispose;
        lock (_disposablesLock)
        {
            toDispose = [.. _ownedDisposables];
            _ownedDisposables.Clear();
        }

        DisposeAll(toDispose);
    }
}

/// <summary>
/// Builds native SSH.NET connections with:
/// - Password, PrivateKey (+ passphrase), KeyboardInteractive, and default OpenSSH key discovery;
/// - Isolated reusable Jump Channel forwarding (Fail-Closed);
/// - Mesh subnet traversal via <c>sshmon-netd.exe dial-tcp</c>;
/// - Strict <see cref="KnownHostsStore"/> verification with <c>HostKeyAlias</c> isolation;
/// - Profile-specific keepalive intervals (Monitor 15s vs Interactive 20s);
/// - <see cref="HandshakeLimiter"/> concurrency protection.
/// </summary>
public sealed class SshConnectionFactory
{
    private readonly ICredentialStore _credentialStore;
    private readonly KnownHostsStore _knownHostsStore;
    private readonly HandshakeLimiter _handshakeLimiter;

    private sealed class HopConnectResult
    {
        public required SshClient Client { get; init; }
        public bool CredentialWarning { get; init; }
        public string? VerifiedHostKeyName { get; init; }
        public byte[]? VerifiedHostKey { get; init; }
        public SshSessionAuthMaterial? AuthMaterial { get; init; }
        public required List<IDisposable> OwnedDisposables { get; init; }
    }

    private sealed class AuthAttemptState
    {
        public bool SavedCredentialAttempted;
        public bool InteractionAborted;
        public SshErrorCode? AbortReason;
        public string? CapturedPassword;
        public List<(string KeyPath, string? Passphrase)> KeySpecs { get; } = [];
        public List<IDisposable> OwnedDisposables { get; } = [];
        public Action? ReleaseHandshakeLease;
    }

    public SshConnectionFactory(
        ICredentialStore? credentialStore = null,
        KnownHostsStore? knownHostsStore = null,
        HandshakeLimiter? handshakeLimiter = null)
    {
        _credentialStore = credentialStore ?? new WindowsCredentialStore(new DpapiCredentialStore());
        _knownHostsStore = knownHostsStore ?? new KnownHostsStore();
        _handshakeLimiter = handshakeLimiter ?? HandshakeLimiter.Shared;
    }

    public async Task<SshMultiplexedClient> ConnectAsync(
        SshConnectionOptions options,
        SshInteractionHandler? interaction = null,
        CancellationToken cancellationToken = default)
    {
        string? validation = options.Server.Validate();
        if (validation is not null)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Authentication, validation);
        }

        if (options.Server.IsPeerSelfHost)
        {
            throw new SshConnectionException(
                SshErrorCode.InvalidConfiguration,
                SshConnectionStage.Authentication,
                "直连组网对端本机模式应通过组网直连通道连接，不通过 SSH 连接工厂建立会话。");
        }

        if (options.Server.JumpChannelId.HasValue && options.JumpChannel is null)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.JumpAuthentication, "找不到关联的跳板通道配置。");
        }

        SshClient? jumpClient = null;
        ForwardedPortLocal? forward = null;
        MeshTcpBridge? meshBridge = null;
        var ownedDisposables = new List<IDisposable>();
        bool credentialWarning = false;

        string connectHost = options.Server.Host.Trim();
        int connectPort = options.Server.Port;

        try
        {
            // 1. Optional Jump Channel (completely isolated credentials & Fail-Closed)
            if (options.JumpChannel is { } jump)
            {
                string? jumpVal = jump.Validate();
                if (jumpVal is not null)
                {
                    throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.JumpAuthentication, jumpVal);
                }

                string jumpScope = $"jump:{jump.Host.Trim()}:{jump.Port}";
                var jumpCredPrefix = CredentialKeyBuilder.BuildPrefix($"jump:{jump.Id:D}", jump.Host, jump.Port, jump.Username);
                var jumpResult = await ConnectSingleHopAsync(
                    connectHost: jump.Host.Trim(),
                    connectPort: jump.Port,
                    logicalHost: jump.Host.Trim(),
                    logicalPort: jump.Port,
                    hostKeyAlias: null,
                    handshakeScope: jumpScope,
                    username: jump.Username.Trim(),
                    authMethod: ConvertJumpAuth(jump.Authentication),
                    privateKeyPath: jump.IdentityFile,
                    timeoutSeconds: options.Server.ConnectionTimeoutSeconds,
                    profile: options.Profile,
                    keepAliveEnabled: options.KeepAliveEnabled,
                    credentialPrefix: jumpCredPrefix,
                    useSavedCredentials: options.UseSavedCredentials,
                    allowsInteraction: options.AllowsAuthenticationInteraction,
                    isJumpHost: true,
                    stage: SshConnectionStage.JumpAuthentication,
                    interaction: interaction,
                    cancellationToken: cancellationToken).ConfigureAwait(false);

                jumpClient = jumpResult.Client;
                ownedDisposables.AddRange(jumpResult.OwnedDisposables);
                credentialWarning |= jumpResult.CredentialWarning;

                forward = new ForwardedPortLocal("127.0.0.1", 0, options.Server.Host.Trim(), (uint)options.Server.Port);
                jumpClient.AddForwardedPort(forward);
                forward.Start();
                if (!forward.IsStarted || forward.BoundPort == 0)
                {
                    throw new SshConnectionException(SshErrorCode.ConnectionFailed, SshConnectionStage.JumpAuthentication, "跳板端口转发启动失败。");
                }

                connectHost = "127.0.0.1";
                connectPort = (int)forward.BoundPort;
            }
            // 2. Optional Mesh Subnet Traversal (via sshmon-netd.exe dial-tcp)
            else if (options.Server.PeerNodeId is { } peerId)
            {
                meshBridge = new MeshTcpBridge(
                    options.NetdExecutablePath ?? string.Empty,
                    options.MeshControlSocketPath ?? string.Empty,
                    peerId,
                    options.Server.Host.Trim(),
                    options.Server.Port);
                connectHost = "127.0.0.1";
                connectPort = meshBridge.LocalPort;
            }
            // 2b. Optional Proxy-TUN Bypass for Direct SSH (via sshmon-netd.exe direct-dial; never overrides user ~/.ssh/config ProxyCommand/ProxyJump)
            else if (options.BypassTun
                     && !string.IsNullOrWhiteSpace(options.NetdExecutablePath)
                     && File.Exists(options.NetdExecutablePath))
            {
                bool userConfigHasProxy = options.Server.UsesSshConfig
                    && await SshUserConfigProxyProbe.DefinesProxyAsync(
                        options.Server.Host,
                        options.Server.Username,
                        cancellationToken).ConfigureAwait(false);
                if (!userConfigHasProxy)
                {
                    meshBridge = MeshTcpBridge.CreateDirectDial(
                        options.NetdExecutablePath,
                        options.Server.Host.Trim(),
                        options.Server.Port,
                        options.Server.ConnectionTimeoutSeconds);
                    connectHost = "127.0.0.1";
                    connectPort = meshBridge.LocalPort;
                }
            }

            // 3. Target SSH Connection (with HostKeyAlias isolation when routed through Jump or Mesh)
            string? hostKeyAlias = (options.JumpChannel is not null || options.Server.PeerNodeId is not null)
                ? KnownHostsStore.ComputeHostKeyAlias(
                    options.Server.Host.Trim(),
                    options.Server.Port,
                    options.Server.JumpChannelId,
                    options.Server.PeerNodeId)
                : null;

            string targetScope = options.JumpChannel is not null
                ? $"jump:{options.JumpChannel.Host.Trim()}:{options.JumpChannel.Port}"
                : options.Server.PeerNodeId is not null
                    ? $"mesh:{options.Server.PeerNodeId}"
                    : $"host:{options.Server.Host.Trim()}:{options.Server.Port}";

            string targetCredPrefix = CredentialKeyBuilder.BuildPrefix(
                options.Server.Id.ToString("D"),
                options.Server.Host.Trim(),
                options.Server.Port,
                options.Server.Username,
                options.Server.JumpChannelId,
                options.Server.PeerNodeId);

            string resolvedUser = string.IsNullOrWhiteSpace(options.Server.Username)
                ? Environment.UserName
                : options.Server.Username.Trim();

            var targetResult = await ConnectSingleHopAsync(
                connectHost: connectHost,
                connectPort: connectPort,
                logicalHost: options.Server.Host.Trim(),
                logicalPort: options.Server.Port,
                hostKeyAlias: hostKeyAlias,
                handshakeScope: targetScope,
                username: resolvedUser,
                authMethod: options.Server.Authentication,
                privateKeyPath: options.Server.PrivateKeyPath,
                timeoutSeconds: options.Server.ConnectionTimeoutSeconds,
                profile: options.Profile,
                keepAliveEnabled: options.KeepAliveEnabled,
                credentialPrefix: targetCredPrefix,
                useSavedCredentials: options.UseSavedCredentials,
                allowsInteraction: options.AllowsAuthenticationInteraction,
                isJumpHost: false,
                stage: SshConnectionStage.Authentication,
                interaction: interaction,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            ownedDisposables.AddRange(targetResult.OwnedDisposables);
            credentialWarning |= targetResult.CredentialWarning;

            return new SshMultiplexedClient(
                options.Server,
                options.Profile,
                targetResult.Client,
                connectHost,
                connectPort,
                credentialWarning,
                targetResult.VerifiedHostKeyName,
                targetResult.VerifiedHostKey,
                targetResult.AuthMaterial,
                options.KeepAliveEnabled,
                ownedDisposables,
                jumpClient,
                forward,
                meshBridge);
        }
        catch
        {
            if (forward is not null)
            {
                try { forward.Stop(); } catch { }
                try { forward.Dispose(); } catch { }
            }

            if (jumpClient is not null)
            {
                try { jumpClient.Disconnect(); } catch { }
                try { jumpClient.Dispose(); } catch { }
            }

            if (meshBridge is not null)
            {
                await meshBridge.DisposeAsync().ConfigureAwait(false);
            }

            SshMultiplexedClient.DisposeAll(ownedDisposables);
            throw;
        }
    }

    /// <summary>
    /// Standalone authentication test for a reusable Jump Channel (does not connect to any target).
    /// </summary>
    public async Task<bool> TestJumpChannelAsync(
        JumpChannel jump,
        SshInteractionHandler? interaction = null,
        int timeoutSeconds = 20,
        CancellationToken cancellationToken = default)
    {
        string? validation = jump.Validate();
        if (validation is not null)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.JumpAuthentication, validation);
        }

        string credPrefix = CredentialKeyBuilder.BuildPrefix($"jump:{jump.Id:D}", jump.Host, jump.Port, jump.Username);
        var result = await ConnectSingleHopAsync(
            connectHost: jump.Host.Trim(),
            connectPort: jump.Port,
            logicalHost: jump.Host.Trim(),
            logicalPort: jump.Port,
            hostKeyAlias: null,
            handshakeScope: $"jump:{jump.Host.Trim()}:{jump.Port}",
            username: jump.Username.Trim(),
            authMethod: ConvertJumpAuth(jump.Authentication),
            privateKeyPath: jump.IdentityFile,
            timeoutSeconds: timeoutSeconds,
            profile: SshSessionProfile.Monitor,
            keepAliveEnabled: true,
            credentialPrefix: credPrefix,
            useSavedCredentials: true,
            allowsInteraction: true,
            isJumpHost: true,
            stage: SshConnectionStage.JumpAuthentication,
            interaction: interaction,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        try
        {
            return result.Client.IsConnected;
        }
        finally
        {
            try { result.Client.Disconnect(); } catch { }
            try { result.Client.Dispose(); } catch { }
            SshMultiplexedClient.DisposeAll(result.OwnedDisposables);
        }
    }

    private async Task<HopConnectResult> ConnectSingleHopAsync(
        string connectHost,
        int connectPort,
        string logicalHost,
        int logicalPort,
        string? hostKeyAlias,
        string handshakeScope,
        string username,
        ModelAuthMethod authMethod,
        string privateKeyPath,
        int timeoutSeconds,
        SshSessionProfile profile,
        bool keepAliveEnabled,
        string credentialPrefix,
        bool useSavedCredentials,
        bool allowsInteraction,
        bool isJumpHost,
        SshConnectionStage stage,
        SshInteractionHandler? interaction,
        CancellationToken cancellationToken)
    {
        var redactor = new CredentialRedactor();
        string targetLabel = $"{username}@{logicalHost}:{logicalPort}";
        var pendingSaves = new List<(string Account, string Secret)>();
        var authState = new AuthAttemptState();
        bool credentialWarning = false;
        bool transferredOwnership = false;

        bool isInteractive = allowsInteraction && interaction is not null;
        var timeoutPolicy = new TimeoutPolicy(timeoutSeconds);
        using var deadlineCts = isInteractive
            ? CancellationTokenSource.CreateLinkedTokenSource(cancellationToken)
            : null;
        deadlineCts?.CancelAfter(timeoutPolicy.AuthenticationDeadline);
        CancellationToken authCt = deadlineCts?.Token ?? cancellationToken;

        try
        {
            var authMethods = await BuildAuthMethodsAsync(
                authMethod,
                username,
                privateKeyPath,
                targetLabel,
                credentialPrefix,
                useSavedCredentials,
                allowsInteraction,
                isJumpHost,
                stage,
                interaction,
                redactor,
                pendingSaves,
                authState,
                authCt).ConfigureAwait(false);

            if (authMethods.Count == 0)
            {
                throw new SshConnectionException(
                    allowsInteraction ? SshErrorCode.AuthenticationFailed : SshErrorCode.AuthenticationRequired,
                    stage,
                    "未提供可用的 SSH 认证方式或凭据。");
            }

            TimeSpan effectiveTimeout = TimeSpan.FromSeconds(timeoutPolicy.Seconds);
            var connInfo = new ConnectionInfo(connectHost, connectPort, username, authMethods.ToArray())
            {
                Timeout = effectiveTimeout,
                RetryAttempts = 1
            };

            TimeSpan keepAlive = !keepAliveEnabled
                ? Timeout.InfiniteTimeSpan
                : profile == SshSessionProfile.Monitor
                    ? TimeSpan.FromSeconds(15)
                    : TimeSpan.FromSeconds(20);

            var client = new SshClient(connInfo)
            {
                KeepAliveInterval = keepAlive
            };

            SshConnectionException? hostKeyError = null;
            bool shouldSaveTrustedHostKey = false;
            string? verifiedAlg = null;
            byte[]? verifiedBlob = null;

            IDisposable? activeLease = null;
            void ReleaseHandshakeLease() => Interlocked.Exchange(ref activeLease, null)?.Dispose();
            authState.ReleaseHandshakeLease = ReleaseHandshakeLease;

            client.HostKeyReceived += (_, e) =>
            {
                var verdict = _knownHostsStore.Verify(logicalHost, logicalPort, e.HostKeyName, e.HostKey, hostKeyAlias);
                if (verdict.Status == HostKeyVerificationStatus.Matched)
                {
                    e.CanTrust = true;
                    verifiedAlg = e.HostKeyName;
                    verifiedBlob = e.HostKey.ToArray();
                    return;
                }

                if (verdict.Status == HostKeyVerificationStatus.Changed)
                {
                    e.CanTrust = false;
                    string reasonText = string.Equals(verdict.ExpectedFingerprintSha256, "REVOKED", StringComparison.Ordinal)
                        ? $"服务器主机密钥已被标记为吊销（目标 {verdict.LookupHost}），当前指纹：{verdict.FingerprintSha256}"
                        : $"主机密钥已变更（目标 {verdict.LookupHost}）。原指纹：{verdict.ExpectedFingerprintSha256}，当前指纹：{verdict.FingerprintSha256}";
                    hostKeyError = new SshConnectionException(SshErrorCode.HostKeyChanged, stage, reasonText);
                    return;
                }

                // Unknown host key
                if (!allowsInteraction || interaction is null)
                {
                    e.CanTrust = false;
                    hostKeyError = new SshConnectionException(SshErrorCode.AuthenticationRequired, stage, "首次连接需要人工核对主机 SHA256 指纹。");
                    return;
                }

                // Release handshake concurrency slot before blocking on interactive user confirmation!
                ReleaseHandshakeLease();

                var req = new SshAuthenticationRequest(
                    Guid.NewGuid(),
                    SshAuthenticationRequestKind.HostTrust,
                    $"首次连接 {targetLabel}，请核对服务器主机指纹（{e.HostKeyName}）：{verdict.FingerprintSha256}",
                    verdict.FingerprintSha256,
                    targetLabel,
                    isJumpHost);

                SshAuthenticationResponse resp;
                try
                {
                    resp = interaction(req, authCt).GetAwaiter().GetResult();
                }
                catch (OperationCanceledException)
                {
                    e.CanTrust = false;
                    bool deadlineHit = deadlineCts is not null && deadlineCts.IsCancellationRequested && !cancellationToken.IsCancellationRequested;
                    hostKeyError = new SshConnectionException(
                        deadlineHit ? SshErrorCode.TimedOut : SshErrorCode.Cancelled,
                        stage);
                    return;
                }

                if (resp.Action == SshAuthenticationAction.ApproveHost)
                {
                    e.CanTrust = true;
                    shouldSaveTrustedHostKey = true;
                    verifiedAlg = e.HostKeyName;
                    verifiedBlob = e.HostKey.ToArray();
                }
                else
                {
                    e.CanTrust = false;
                    hostKeyError = new SshConnectionException(
                        resp.Action == SshAuthenticationAction.Cancel ? SshErrorCode.Cancelled : SshErrorCode.HostTrustFailed,
                        stage);
                }
            };

            try
            {
                activeLease = await _handshakeLimiter.AcquireAsync(handshakeScope, authCt).ConfigureAwait(false);
                await client.ConnectAsync(authCt).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                client.Dispose();
                if (hostKeyError is not null)
                {
                    throw hostKeyError;
                }

                bool deadlineHit = deadlineCts is not null && deadlineCts.IsCancellationRequested && !cancellationToken.IsCancellationRequested;
                throw new SshConnectionException(deadlineHit ? SshErrorCode.TimedOut : SshErrorCode.Cancelled, stage);
            }
            catch (SshAuthenticationException ex)
            {
                client.Dispose();
                if (hostKeyError is not null)
                {
                    throw hostKeyError;
                }

                // Never wipe valid saved credentials when 2FA/keyboard-interactive prompt was cancelled or non-interactive!
                if (authState.InteractionAborted)
                {
                    throw new SshConnectionException(authState.AbortReason ?? SshErrorCode.AuthenticationRequired, stage);
                }

                // Clear stale saved credentials ONLY when a saved credential was actually tried and rejected by server
                if (useSavedCredentials && authState.SavedCredentialAttempted)
                {
                    _credentialStore.DeleteAllWithPrefix(credentialPrefix);
                }

                throw new SshConnectionException(SshErrorCode.AuthenticationFailed, stage, redactor.Redact(ex.Message), innerException: ex);
            }
            catch (SshConnectionException)
            {
                client.Dispose();
                throw;
            }
            catch (Exception ex)
            {
                client.Dispose();
                if (hostKeyError is not null)
                {
                    throw hostKeyError;
                }

                throw ClassifyTransportException(ex, logicalHost, stage, redactor);
            }
            finally
            {
                ReleaseHandshakeLease();
            }

            if (hostKeyError is not null)
            {
                client.Dispose();
                throw hostKeyError;
            }

            if (shouldSaveTrustedHostKey && verifiedAlg is not null && verifiedBlob is not null)
            {
                try
                {
                    _knownHostsStore.TrustHostKey(logicalHost, logicalPort, verifiedAlg, verifiedBlob, hostKeyAlias);
                }
                catch
                {
                    // Non-fatal if known_hosts write fails after trust approval
                }
            }

            foreach (var (account, secret) in pendingSaves)
            {
                if (!_credentialStore.Save(account, secret))
                {
                    credentialWarning = true;
                }
            }

            var authMaterial = new SshSessionAuthMaterial
            {
                ConnectHost = connectHost,
                ConnectPort = connectPort,
                Username = username,
                Timeout = effectiveTimeout,
                Password = authState.CapturedPassword,
                KeySpecs = [.. authState.KeySpecs]
            };

            transferredOwnership = true;
            return new HopConnectResult
            {
                Client = client,
                CredentialWarning = credentialWarning,
                VerifiedHostKeyName = verifiedAlg,
                VerifiedHostKey = verifiedBlob,
                AuthMaterial = authMaterial,
                OwnedDisposables = authState.OwnedDisposables
            };
        }
        catch (OperationCanceledException) when (deadlineCts is not null && deadlineCts.IsCancellationRequested && !cancellationToken.IsCancellationRequested)
        {
            throw new SshConnectionException(SshErrorCode.TimedOut, stage);
        }
        catch (OperationCanceledException)
        {
            throw new SshConnectionException(SshErrorCode.Cancelled, stage);
        }
        finally
        {
            if (!transferredOwnership)
            {
                SshMultiplexedClient.DisposeAll(authState.OwnedDisposables);
            }

            pendingSaves.Clear();
            redactor.Clear();
        }
    }

    private async Task<List<Renci.SshNet.AuthenticationMethod>> BuildAuthMethodsAsync(
        ModelAuthMethod authMethod,
        string username,
        string privateKeyPath,
        string targetLabel,
        string credentialPrefix,
        bool useSavedCredentials,
        bool allowsInteraction,
        bool isJumpHost,
        SshConnectionStage stage,
        SshInteractionHandler? interaction,
        CredentialRedactor redactor,
        List<(string Account, string Secret)> pendingSaves,
        AuthAttemptState authState,
        CancellationToken cancellationToken)
    {
        var methods = new List<Renci.SshNet.AuthenticationMethod>();

        if (authMethod == ModelAuthMethod.PrivateKey)
        {
            var (keyFile, expandedPath, usedPassphrase, usedSavedPassphrase) = await LoadPrivateKeyAsync(
                privateKeyPath,
                targetLabel,
                credentialPrefix,
                useSavedCredentials,
                allowsInteraction,
                isJumpHost,
                stage,
                interaction,
                redactor,
                pendingSaves,
                cancellationToken).ConfigureAwait(false);
            authState.OwnedDisposables.Add(keyFile);
            authState.KeySpecs.Add((expandedPath, usedPassphrase));
            if (usedSavedPassphrase)
            {
                authState.SavedCredentialAttempted = true;
            }

            methods.Add(new PrivateKeyAuthenticationMethod(username, keyFile));
            return methods;
        }

        if (authMethod == ModelAuthMethod.Agent)
        {
            // Try user's default OpenSSH keys (~/.ssh/id_ed25519, id_ecdsa, id_rsa)
            string sshDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh");
            var discoveredKeys = new List<IPrivateKeySource>();
            foreach (string keyName in new[] { "id_ed25519", "id_ecdsa", "id_rsa" })
            {
                string candidate = Path.Combine(sshDir, keyName);
                if (!File.Exists(candidate))
                {
                    continue;
                }

                try
                {
                    var key = new PrivateKeyFile(candidate);
                    discoveredKeys.Add(key);
                    authState.OwnedDisposables.Add(key);
                    authState.KeySpecs.Add((candidate, null));
                }
                catch (SshPassPhraseNullOrEmptyException)
                {
                    if (TryReadSavedPassphrase(credentialPrefix, candidate, useSavedCredentials, out string? savedPass, out _)
                        && !string.IsNullOrEmpty(savedPass))
                    {
                        redactor.RegisterSecret(savedPass);
                        try
                        {
                            var key = new PrivateKeyFile(candidate, savedPass);
                            discoveredKeys.Add(key);
                            authState.OwnedDisposables.Add(key);
                            authState.KeySpecs.Add((candidate, savedPass));
                            authState.SavedCredentialAttempted = true;
                        }
                        catch
                        {
                            // Skip invalid saved passphrase
                        }
                    }
                }
                catch
                {
                    // Skip unreadable key
                }
            }

            if (discoveredKeys.Count > 0)
            {
                methods.Add(new PrivateKeyAuthenticationMethod(username, discoveredKeys.ToArray()));
            }
        }

        // Password + Keyboard-Interactive fallback (or primary for Password mode)
        string passwordAccount = CredentialKeyBuilder.BuildKey(credentialPrefix, "password");
        string? password = useSavedCredentials ? _credentialStore.Read(passwordAccount) : null;
        bool loadedSavedPassword = !string.IsNullOrEmpty(password);

        if (string.IsNullOrEmpty(password) && authMethod == ModelAuthMethod.Password)
        {
            if (!allowsInteraction || interaction is null)
            {
                throw new SshConnectionException(SshErrorCode.AuthenticationRequired, stage);
            }

            var req = new SshAuthenticationRequest(
                Guid.NewGuid(),
                SshAuthenticationRequestKind.Password,
                $"请输入 {targetLabel} 的 SSH 密码：",
                Target: targetLabel,
                IsJumpHost: isJumpHost);
            var resp = await interaction(req, cancellationToken).ConfigureAwait(false);
            if (resp.Action == SshAuthenticationAction.Cancel)
            {
                throw new SshConnectionException(SshErrorCode.Cancelled, stage);
            }

            if (resp.Action != SshAuthenticationAction.Provide || resp.Secret is null)
            {
                throw new SshConnectionException(SshErrorCode.AuthenticationRequired, stage);
            }

            password = resp.Secret;
            if (resp.Remember)
            {
                pendingSaves.Add((passwordAccount, password));
            }
        }

        if (!string.IsNullOrEmpty(password))
        {
            redactor.RegisterSecret(password);
            authState.CapturedPassword = password;
            if (loadedSavedPassword)
            {
                authState.SavedCredentialAttempted = true;
            }

            methods.Add(new PasswordAuthenticationMethod(username, password));
        }

        var kbInteractive = new KeyboardInteractiveAuthenticationMethod(username);
        kbInteractive.AuthenticationPrompt += (_, args) =>
        {
            foreach (var prompt in args.Prompts)
            {
                if (!string.IsNullOrEmpty(password) && prompt.Request.Contains("password", StringComparison.OrdinalIgnoreCase))
                {
                    prompt.Response = password;
                    continue;
                }

                if (!allowsInteraction || interaction is null)
                {
                    authState.InteractionAborted = true;
                    authState.AbortReason ??= SshErrorCode.AuthenticationRequired;
                    prompt.Response = string.Empty;
                    continue;
                }

                // Release handshake concurrency slot before waiting on interactive 2FA/challenge dialog!
                authState.ReleaseHandshakeLease?.Invoke();

                var req = new SshAuthenticationRequest(
                    Guid.NewGuid(),
                    SshAuthenticationRequestKind.Challenge,
                    prompt.Request,
                    Target: targetLabel,
                    IsJumpHost: isJumpHost);
                SshAuthenticationResponse resp;
                try
                {
                    resp = interaction(req, cancellationToken).GetAwaiter().GetResult();
                }
                catch (OperationCanceledException)
                {
                    authState.InteractionAborted = true;
                    authState.AbortReason ??= SshErrorCode.Cancelled;
                    prompt.Response = string.Empty;
                    return;
                }

                if (resp.Action == SshAuthenticationAction.Provide && resp.Secret is not null)
                {
                    redactor.RegisterSecret(resp.Secret);
                    prompt.Response = resp.Secret;
                }
                else
                {
                    authState.InteractionAborted = true;
                    authState.AbortReason ??= resp.Action == SshAuthenticationAction.Cancel
                        ? SshErrorCode.Cancelled
                        : SshErrorCode.AuthenticationRequired;
                    prompt.Response = string.Empty;
                }
            }
        };
        methods.Add(kbInteractive);

        return methods;
    }

    private bool TryReadSavedPassphrase(
        string credentialPrefix,
        string expandedKeyPath,
        bool useSavedCredentials,
        out string? passphrase,
        out string matchedAccount)
    {
        passphrase = null;
        string canonicalAccount = CredentialKeyBuilder.BuildPassphraseKey(credentialPrefix, expandedKeyPath);
        matchedAccount = canonicalAccount;
        if (!useSavedCredentials)
        {
            return false;
        }

        string? primary = _credentialStore.Read(canonicalAccount);
        if (!string.IsNullOrEmpty(primary))
        {
            passphrase = primary;
            matchedAccount = canonicalAccount;
            return true;
        }

        // Legacy fallback for previously saved path-qualified passphrase keys
        string legacyAccount = CredentialKeyBuilder.BuildLegacyPassphraseKey(credentialPrefix, expandedKeyPath);
        string? legacy = _credentialStore.Read(legacyAccount);
        if (!string.IsNullOrEmpty(legacy))
        {
            passphrase = legacy;
            matchedAccount = legacyAccount;
            return true;
        }

        return false;
    }

    private async Task<(PrivateKeyFile KeyFile, string ExpandedPath, string? Passphrase, bool UsedSavedPassphrase)> LoadPrivateKeyAsync(
        string privateKeyPath,
        string targetLabel,
        string credentialPrefix,
        bool useSavedCredentials,
        bool allowsInteraction,
        bool isJumpHost,
        SshConnectionStage stage,
        SshInteractionHandler? interaction,
        CredentialRedactor redactor,
        List<(string Account, string Secret)> pendingSaves,
        CancellationToken cancellationToken)
    {
        string expanded = ExpandHomePath(privateKeyPath);
        if (!File.Exists(expanded))
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, stage, $"找不到私钥文件：{privateKeyPath}");
        }

        try
        {
            return (new PrivateKeyFile(expanded), expanded, null, false);
        }
        catch (SshPassPhraseNullOrEmptyException)
        {
            string canonicalAccount = CredentialKeyBuilder.BuildPassphraseKey(credentialPrefix, expanded);
            if (TryReadSavedPassphrase(credentialPrefix, expanded, useSavedCredentials, out string? saved, out string matchedAccount)
                && !string.IsNullOrEmpty(saved))
            {
                redactor.RegisterSecret(saved);
                try
                {
                    var loadedKey = new PrivateKeyFile(expanded, saved);
                    return (loadedKey, expanded, saved, true);
                }
                catch
                {
                    _credentialStore.Delete(matchedAccount);
                }
            }

            if (!allowsInteraction || interaction is null)
            {
                throw new SshConnectionException(SshErrorCode.AuthenticationRequired, stage, "私钥受口令保护，需要手动输入口令。");
            }

            var req = new SshAuthenticationRequest(
                Guid.NewGuid(),
                SshAuthenticationRequestKind.PrivateKeyPassphrase,
                $"请输入私钥 {Path.GetFileName(expanded)} 的解密口令：",
                Target: targetLabel,
                IsJumpHost: isJumpHost);
            var resp = await interaction(req, cancellationToken).ConfigureAwait(false);
            if (resp.Action == SshAuthenticationAction.Cancel)
            {
                throw new SshConnectionException(SshErrorCode.Cancelled, stage);
            }

            if (resp.Action != SshAuthenticationAction.Provide || string.IsNullOrEmpty(resp.Secret))
            {
                throw new SshConnectionException(SshErrorCode.AuthenticationRequired, stage);
            }

            redactor.RegisterSecret(resp.Secret);
            try
            {
                var key = new PrivateKeyFile(expanded, resp.Secret);
                if (resp.Remember)
                {
                    pendingSaves.Add((canonicalAccount, resp.Secret));
                }

                return (key, expanded, resp.Secret, false);
            }
            catch (Exception ex)
            {
                throw new SshConnectionException(SshErrorCode.AuthenticationFailed, stage, "私钥口令错误或私钥格式不受支持。", innerException: ex);
            }
        }
        catch (Exception ex)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, stage, $"无法读取私钥文件：{redactor.Redact(ex.Message)}", innerException: ex);
        }
    }

    private static ModelAuthMethod ConvertJumpAuth(SshAuthenticationMethod method) => method switch
    {
        SshAuthenticationMethod.Password => ModelAuthMethod.Password,
        SshAuthenticationMethod.PrivateKey => ModelAuthMethod.PrivateKey,
        _ => ModelAuthMethod.Agent
    };

    private static string ExpandHomePath(string path)
    {
        string trimmed = (path ?? string.Empty).Trim();
        if (trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith("~\\", StringComparison.Ordinal))
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, trimmed[2..]);
        }

        return trimmed;
    }

    private static SshConnectionException ClassifyTransportException(
        Exception ex,
        string logicalHost,
        SshConnectionStage stage,
        CredentialRedactor redactor)
    {
        string message = redactor.Redact(ex.Message);
        string? lanHint = LocalNetworkDiagnostics.BuildHintForFailure(logicalHost, ex);
        string combined = string.IsNullOrEmpty(lanHint) ? message : $"{message}\n{lanHint}";

        if (ex is SshOperationTimeoutException || ex is TimeoutException)
        {
            return new SshConnectionException(SshErrorCode.TimedOut, stage, combined, innerException: ex);
        }

        if (ex is SocketException se && se.SocketErrorCode == SocketError.TimedOut)
        {
            return new SshConnectionException(SshErrorCode.TimedOut, stage, combined, innerException: ex);
        }

        return new SshConnectionException(SshErrorCode.ConnectionFailed, stage, combined, innerException: ex);
    }
}
