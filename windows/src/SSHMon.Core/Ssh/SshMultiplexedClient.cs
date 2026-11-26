using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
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
    private readonly List<Process> _childProcesses = [];
    private readonly object _lock = new();
    private Task? _acceptLoop;

    public int LocalPort => ((IPEndPoint)_listener.LocalEndpoint).Port;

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
            while (!_cts.IsCancellationRequested)
            {
                TcpClient client = await _listener.AcceptTcpClientAsync(_cts.Token).ConfigureAwait(false);
                _ = Task.Run(() => HandleClientAsync(client), CancellationToken.None);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private async Task HandleClientAsync(TcpClient client)
    {
        using var tcp = client;
        tcp.NoDelay = true;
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
            if (_isDirectDial)
            {
                psi.ArgumentList.Add("direct-dial");
                psi.ArgumentList.Add("--target");
                psi.ArgumentList.Add($"{_targetHost}:{_targetPort}");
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
                psi.ArgumentList.Add($"{_targetHost}:{_targetPort}");
            }

            proc = Process.Start(psi);
            if (proc is null)
            {
                return;
            }

            lock (_lock)
            {
                _childProcesses.Add(proc);
            }

            using var stream = tcp.GetStream();
            var pumpUp = CopyStreamSafeAsync(stream, proc.StandardInput.BaseStream, _cts.Token);
            var pumpDown = CopyStreamSafeAsync(proc.StandardOutput.BaseStream, stream, _cts.Token);
            var drainErr = DrainStreamSafeAsync(proc.StandardError.BaseStream, _cts.Token);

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

                proc.Dispose();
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
        await _cts.CancelAsync().ConfigureAwait(false);
        try { _listener.Stop(); } catch { }

        List<Process> snapshot;
        lock (_lock)
        {
            snapshot = [.. _childProcesses];
            _childProcesses.Clear();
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

            proc.Dispose();
        }

        if (_acceptLoop is not null)
        {
            try { await _acceptLoop.WaitAsync(TimeSpan.FromMilliseconds(300)).ConfigureAwait(false); } catch { }
        }

        _cts.Dispose();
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
    private int _disposed;

    public SshClient TargetClient { get; }
    public ServerDefinition Server { get; }
    public SshSessionProfile Profile { get; }
    public string EffectiveConnectHost { get; }
    public int EffectiveConnectPort { get; }
    public bool CredentialWarning { get; }

    public bool IsConnected => _disposed == 0 && TargetClient.IsConnected && (_jumpClient is null || _jumpClient.IsConnected);

    internal SshMultiplexedClient(
        ServerDefinition server,
        SshSessionProfile profile,
        SshClient targetClient,
        string effectiveConnectHost,
        int effectiveConnectPort,
        bool credentialWarning,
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
        _jumpClient = jumpClient;
        _forwardedPort = forwardedPort;
        _meshBridge = meshBridge;
    }

    /// <summary>
    /// Creates an <see cref="SftpClient"/> using the exact same verified connection info and jump/mesh tunnel.
    /// </summary>
    public async Task<SftpClient> CreateConnectedSftpClientAsync(CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed != 0, this);
        var sftp = new SftpClient(TargetClient.ConnectionInfo)
        {
            KeepAliveInterval = TimeSpan.FromSeconds(20),
            OperationTimeout = TimeSpan.FromSeconds(30)
        };
        sftp.HostKeyReceived += (_, e) => e.CanTrust = true; // Already verified via KnownHostsStore on master connect
        try
        {
            await sftp.ConnectAsync(cancellationToken).ConfigureAwait(false);
            return sftp;
        }
        catch
        {
            sftp.Dispose();
            throw;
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

        if (options.Server.JumpChannelId.HasValue && options.JumpChannel is null)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.JumpAuthentication, "找不到关联的跳板通道配置。");
        }

        string scope = options.JumpChannel is not null
            ? $"jump:{options.JumpChannel.Host}:{options.JumpChannel.Port}"
            : options.Server.PeerNodeId is not null
                ? $"mesh:{options.Server.PeerNodeId}"
                : $"host:{options.Server.Host}:{options.Server.Port}";

        using var handshakeLease = await _handshakeLimiter.AcquireAsync(scope, cancellationToken).ConfigureAwait(false);

        SshClient? jumpClient = null;
        ForwardedPortLocal? forward = null;
        MeshTcpBridge? meshBridge = null;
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

                var jumpCredPrefix = CredentialKeyBuilder.BuildPrefix($"jump:{jump.Id:D}", jump.Host, jump.Port, jump.Username);
                var (jc, jumpWarn) = await ConnectSingleHopAsync(
                    connectHost: jump.Host.Trim(),
                    connectPort: jump.Port,
                    logicalHost: jump.Host.Trim(),
                    logicalPort: jump.Port,
                    hostKeyAlias: null,
                    username: jump.Username.Trim(),
                    authMethod: ConvertJumpAuth(jump.Authentication),
                    privateKeyPath: jump.IdentityFile,
                    timeoutSeconds: options.Server.ConnectionTimeoutSeconds,
                    profile: options.Profile,
                    credentialPrefix: jumpCredPrefix,
                    useSavedCredentials: options.UseSavedCredentials,
                    allowsInteraction: options.AllowsAuthenticationInteraction,
                    isJumpHost: true,
                    stage: SshConnectionStage.JumpAuthentication,
                    interaction: interaction,
                    cancellationToken: cancellationToken).ConfigureAwait(false);

                jumpClient = jc;
                credentialWarning |= jumpWarn;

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
            else if (options.Server.PeerNodeId is { } peerId && !options.Server.IsPeerSelfHost)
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

            var (targetClient, targetWarn) = await ConnectSingleHopAsync(
                connectHost: connectHost,
                connectPort: connectPort,
                logicalHost: options.Server.Host.Trim(),
                logicalPort: options.Server.Port,
                hostKeyAlias: hostKeyAlias,
                username: resolvedUser,
                authMethod: options.Server.Authentication,
                privateKeyPath: options.Server.PrivateKeyPath,
                timeoutSeconds: options.Server.ConnectionTimeoutSeconds,
                profile: options.Profile,
                credentialPrefix: targetCredPrefix,
                useSavedCredentials: options.UseSavedCredentials,
                allowsInteraction: options.AllowsAuthenticationInteraction,
                isJumpHost: false,
                stage: SshConnectionStage.Authentication,
                interaction: interaction,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            credentialWarning |= targetWarn;

            return new SshMultiplexedClient(
                options.Server,
                options.Profile,
                targetClient,
                connectHost,
                connectPort,
                credentialWarning,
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
        var (client, _) = await ConnectSingleHopAsync(
            connectHost: jump.Host.Trim(),
            connectPort: jump.Port,
            logicalHost: jump.Host.Trim(),
            logicalPort: jump.Port,
            hostKeyAlias: null,
            username: jump.Username.Trim(),
            authMethod: ConvertJumpAuth(jump.Authentication),
            privateKeyPath: jump.IdentityFile,
            timeoutSeconds: timeoutSeconds,
            profile: SshSessionProfile.Monitor,
            credentialPrefix: credPrefix,
            useSavedCredentials: true,
            allowsInteraction: true,
            isJumpHost: true,
            stage: SshConnectionStage.JumpAuthentication,
            interaction: interaction,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        try
        {
            return client.IsConnected;
        }
        finally
        {
            try { client.Disconnect(); } catch { }
            client.Dispose();
        }
    }

    private async Task<(SshClient Client, bool CredentialWarning)> ConnectSingleHopAsync(
        string connectHost,
        int connectPort,
        string logicalHost,
        int logicalPort,
        string? hostKeyAlias,
        string username,
        ModelAuthMethod authMethod,
        string privateKeyPath,
        int timeoutSeconds,
        SshSessionProfile profile,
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
        bool credentialWarning = false;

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
                cancellationToken).ConfigureAwait(false);

            if (authMethods.Count == 0)
            {
                throw new SshConnectionException(
                    allowsInteraction ? SshErrorCode.AuthenticationFailed : SshErrorCode.AuthenticationRequired,
                    stage,
                    "未提供可用的 SSH 认证方式或凭据。");
            }

            var connInfo = new ConnectionInfo(connectHost, connectPort, username, authMethods.ToArray())
            {
                Timeout = TimeSpan.FromSeconds(Math.Clamp(timeoutSeconds, 5, 300)),
                RetryAttempts = 1
            };

            var client = new SshClient(connInfo)
            {
                KeepAliveInterval = profile == SshSessionProfile.Monitor
                    ? TimeSpan.FromSeconds(15)
                    : TimeSpan.FromSeconds(20)
            };

            SshConnectionException? hostKeyError = null;
            bool shouldSaveTrustedHostKey = false;
            string? trustedAlg = null;
            byte[]? trustedBlob = null;

            client.HostKeyReceived += (_, e) =>
            {
                var verdict = _knownHostsStore.Verify(logicalHost, logicalPort, e.HostKeyName, e.HostKey, hostKeyAlias);
                if (verdict.Status == HostKeyVerificationStatus.Matched)
                {
                    e.CanTrust = true;
                    return;
                }

                if (verdict.Status == HostKeyVerificationStatus.Changed)
                {
                    e.CanTrust = false;
                    hostKeyError = new SshConnectionException(
                        SshErrorCode.HostKeyChanged,
                        stage,
                        $"主机密钥已变更（目标 {verdict.LookupHost}）。原指纹：{verdict.ExpectedFingerprintSha256}，当前指纹：{verdict.FingerprintSha256}");
                    return;
                }

                // Unknown host key
                if (!allowsInteraction || interaction is null)
                {
                    e.CanTrust = false;
                    hostKeyError = new SshConnectionException(SshErrorCode.AuthenticationRequired, stage, "首次连接需要人工核对主机 SHA256 指纹。");
                    return;
                }

                var req = new SshAuthenticationRequest(
                    Guid.NewGuid(),
                    SshAuthenticationRequestKind.HostTrust,
                    $"首次连接 {targetLabel}，请核对服务器主机指纹（{e.HostKeyName}）：{verdict.FingerprintSha256}",
                    verdict.FingerprintSha256,
                    targetLabel,
                    isJumpHost);

                var resp = interaction(req, cancellationToken).GetAwaiter().GetResult();
                if (resp.Action == SshAuthenticationAction.ApproveHost)
                {
                    e.CanTrust = true;
                    shouldSaveTrustedHostKey = true;
                    trustedAlg = e.HostKeyName;
                    trustedBlob = e.HostKey.ToArray();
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
                await client.ConnectAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                client.Dispose();
                throw new SshConnectionException(SshErrorCode.Cancelled, stage);
            }
            catch (SshAuthenticationException ex)
            {
                client.Dispose();
                if (hostKeyError is not null)
                {
                    throw hostKeyError;
                }

                // Clear stale saved credentials on auth failure to avoid lockouts
                if (useSavedCredentials)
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

            if (hostKeyError is not null)
            {
                client.Dispose();
                throw hostKeyError;
            }

            if (shouldSaveTrustedHostKey && trustedAlg is not null && trustedBlob is not null)
            {
                try
                {
                    _knownHostsStore.TrustHostKey(logicalHost, logicalPort, trustedAlg, trustedBlob, hostKeyAlias);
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

            return (client, credentialWarning);
        }
        finally
        {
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
        CancellationToken cancellationToken)
    {
        var methods = new List<Renci.SshNet.AuthenticationMethod>();

        if (authMethod == ModelAuthMethod.PrivateKey)
        {
            var keyFile = await LoadPrivateKeyAsync(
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
                    discoveredKeys.Add(new PrivateKeyFile(candidate));
                }
                catch (SshPassPhraseNullOrEmptyException)
                {
                    string keyAccount = CredentialKeyBuilder.BuildKey(credentialPrefix, $"passphrase:{candidate}");
                    string? savedPass = useSavedCredentials ? _credentialStore.Read(keyAccount) : null;
                    if (!string.IsNullOrEmpty(savedPass))
                    {
                        redactor.RegisterSecret(savedPass);
                        try
                        {
                            discoveredKeys.Add(new PrivateKeyFile(candidate, savedPass));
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
                    prompt.Response = string.Empty;
                    continue;
                }

                var req = new SshAuthenticationRequest(
                    Guid.NewGuid(),
                    SshAuthenticationRequestKind.Challenge,
                    prompt.Request,
                    Target: targetLabel,
                    IsJumpHost: isJumpHost);
                var resp = interaction(req, cancellationToken).GetAwaiter().GetResult();
                if (resp.Action == SshAuthenticationAction.Provide && resp.Secret is not null)
                {
                    redactor.RegisterSecret(resp.Secret);
                    prompt.Response = resp.Secret;
                }
                else
                {
                    prompt.Response = string.Empty;
                }
            }
        };
        methods.Add(kbInteractive);

        return methods;
    }

    private async Task<PrivateKeyFile> LoadPrivateKeyAsync(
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
            return new PrivateKeyFile(expanded);
        }
        catch (SshPassPhraseNullOrEmptyException)
        {
            string account = CredentialKeyBuilder.BuildKey(credentialPrefix, $"passphrase:{expanded}");
            string? saved = useSavedCredentials ? _credentialStore.Read(account) : null;
            if (!string.IsNullOrEmpty(saved))
            {
                redactor.RegisterSecret(saved);
                try
                {
                    return new PrivateKeyFile(expanded, saved);
                }
                catch
                {
                    _credentialStore.Delete(account);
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
                    pendingSaves.Add((account, resp.Secret));
                }

                return key;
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
