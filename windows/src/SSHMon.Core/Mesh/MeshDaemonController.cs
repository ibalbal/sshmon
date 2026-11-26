using System.Diagnostics;
using System.Text;
using SSHMon.Core.Collectors;
using SSHMon.Core.Security;

namespace SSHMon.Core.Mesh;

/// <summary>
/// Manages the local <c>sshmon-netd.exe</c> daemon lifecycle (<c>daemon --state-dir ... --control-socket ... --watch-ppid &lt;pid&gt;</c>),
/// peer status polling, Windows Hello owner verification for sensitive self-policy changes,
/// <see cref="SleepInhibitor"/> when acting as a LAN connector, and Plan A adaptive cloud scalar snapshot sync (3s/15s).
/// Mirrors macOS <c>MeshDaemonController</c>.
/// </summary>
public sealed class MeshDaemonController : IAsyncDisposable
{
    public const string DefaultServerUrl = "https://mesh.sshmon.app";
    public const string LocalDevServerUrl = "http://127.0.0.1:8090";

    private readonly IMeshIpcClient _client;
    private readonly bool _ownsClient;
    private readonly IOwnerVerifier _ownerVerifier;
    private readonly SleepInhibitor _sleepInhibitor;
    private readonly Func<string?> _netdPathProvider;
    private readonly bool _autoLaunchDaemon;
    private readonly TimeSpan _snapshotDebounceDelay;
    private readonly Func<int, CancellationToken, Task>? _syncSleepOverride;

    private readonly object _stateLock = new();
    private readonly SemaphoreSlim _ensureDaemonLock = new(1, 1);
    private Process? _daemonProcess;
    private StderrRingBuffer? _daemonStderr;
    private CancellationTokenSource? _pollCts;
    private CancellationTokenSource? _syncLoopCts;
    private CancellationTokenSource? _syncSleepCts;
    private CancellationTokenSource? _debounceCts;
    private bool _pendingImmediateResync;
    private bool _isSettingsVisible;
    private int _isShuttingDown;
    private bool _sleepAssertionHeld;

    private bool IsShuttingDown => Volatile.Read(ref _isShuttingDown) != 0;

    public string StateDirectory { get; }
    public string ControlSocketPath { get; }

    public MeshDaemonStatus Status { get; private set; } = new();
    public bool CloudSnapshotSyncEnabled { get; private set; } = true;
    public bool PreventSleepWhenConnector { get; private set; }
    public bool SleepAssertionActive
    {
        get
        {
            lock (_stateLock)
            {
                return _sleepAssertionHeld;
            }
        }
    }
    public DateTimeOffset? LastSnapshotSyncAt { get; private set; }
    public int SyncedHostCount { get; private set; }
    public string SnapshotSyncError { get; private set; } = string.Empty;
    public int CurrentSnapshotSyncIntervalSeconds { get; private set; } = MeshSnapshotReportResponse.DefaultIntervalSeconds;
    public bool TotpRequiredForLogin { get; private set; }
    public string BannerMessage { get; private set; } = string.Empty;
    public bool BannerIsError { get; private set; }

    public string RecentDaemonStderr
    {
        get
        {
            StderrRingBuffer? ring;
            lock (_stateLock)
            {
                ring = _daemonStderr;
            }

            return ring is null ? string.Empty : SshOutputSanitizer.Clean(ring.GetTailText(2_048));
        }
    }

    public Func<IReadOnlyList<MeshScalarHostSnapshot>>? SnapshotCollector { get; set; }

    public event Action<MeshDaemonStatus>? StatusChanged;
    public event Action<string, bool>? BannerChanged;

    public bool IsSnapshotSyncActive =>
        !IsShuttingDown && Status.LoggedIn && CloudSnapshotSyncEnabled && SnapshotCollector is not null;

    public MeshDaemonController(
        string? stateDirectory = null,
        string? controlSocketPath = null,
        IMeshIpcClient? ipcClient = null,
        IOwnerVerifier? ownerVerifier = null,
        SleepInhibitor? sleepInhibitor = null,
        Func<string?>? netdPathProvider = null,
        bool autoLaunchDaemon = true,
        TimeSpan? snapshotDebounceDelay = null,
        Func<int, CancellationToken, Task>? syncSleepOverride = null)
    {
        string appData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "SSHMon");
        StateDirectory = stateDirectory ?? Path.Combine(appData, "mesh");
        ControlSocketPath = controlSocketPath ?? Path.Combine(StateDirectory, "control.sock");

        if (ipcClient is not null)
        {
            _client = ipcClient;
            _ownsClient = false;
        }
        else
        {
            _client = new MeshIpcClient(ControlSocketPath, StateDirectory);
            _ownsClient = true;
        }

        _ownerVerifier = ownerVerifier ?? new WindowsHelloVerifier();
        _sleepInhibitor = sleepInhibitor ?? new SleepInhibitor();
        _netdPathProvider = netdPathProvider ?? ResolveDefaultNetdPath;
        _autoLaunchDaemon = autoLaunchDaemon;
        _snapshotDebounceDelay = snapshotDebounceDelay ?? TimeSpan.FromMilliseconds(350);
        _syncSleepOverride = syncSleepOverride;
    }

    public static string? ResolveDefaultNetdPath()
    {
        string baseDir = AppContext.BaseDirectory;
        string[] candidates =
        [
            Path.Combine(baseDir, "sshmon-netd.exe"),
            Path.Combine(baseDir, "Helpers", "sshmon-netd.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SSHMon", "sshmon-netd.exe")
        ];

        return candidates.FirstOrDefault(File.Exists);
    }

    public static string FormatLinkBadge(MeshPeerRuntimeStatus peer)
    {
        if (peer.KeyConflict) return "🔴 公钥变更已阻断";
        if (peer.Node.PendingApproval) return "🟠 待审批隔离";
        if (!peer.Node.Online) return "离线";

        return peer.LinkType switch
        {
            MeshLinkType.Direct => $"🟢 P2P 直连 · {Math.Max(1, peer.RttMillis)}ms",
            MeshLinkType.Relay => $"🟡 加密中继 · {Math.Max(1, peer.RttMillis)}ms",
            _ => "未激活"
        };
    }

    public async Task<bool> EnsureDaemonRunningAsync(bool silent = false, CancellationToken cancellationToken = default)
    {
        if (IsShuttingDown)
        {
            return false;
        }

        await _ensureDaemonLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (IsShuttingDown)
            {
                return false;
            }

            try
            {
                var reachable = await _client.GetStatusAsync(TimeSpan.FromMilliseconds(1200), cancellationToken).ConfigureAwait(false);
                if (MeshDaemonStatus.IsVersionCompatible(reachable.Version))
                {
                    ApplyStatus(reachable);
                    return true;
                }

                await StopExistingDaemonAsync(reachable.Pid).ConfigureAwait(false);
            }
            catch
            {
                // Not running yet
            }

            if (!_autoLaunchDaemon)
            {
                if (!silent)
                {
                    SetBanner("本地组网守护进程（sshmon-netd.exe）尚未就绪。", isError: true);
                }

                return false;
            }

            string? netdPath = _netdPathProvider();
            if (string.IsNullOrWhiteSpace(netdPath) || !File.Exists(netdPath))
            {
                if (!silent)
                {
                    SetBanner("未找到组网组件 sshmon-netd.exe。", isError: true);
                }

                return false;
            }

            Process? spawnedProc = null;
            StderrRingBuffer? stderrRing = null;
            try
            {
                Directory.CreateDirectory(StateDirectory);
                string? sockDir = Path.GetDirectoryName(ControlSocketPath);
                if (!string.IsNullOrEmpty(sockDir))
                {
                    Directory.CreateDirectory(sockDir);
                }

                if (File.Exists(ControlSocketPath))
                {
                    try { File.Delete(ControlSocketPath); } catch { }
                }

                var psi = new ProcessStartInfo
                {
                    FileName = netdPath,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = false,
                    RedirectStandardOutput = false,
                    RedirectStandardError = true
                };
                psi.ArgumentList.Add("daemon");
                psi.ArgumentList.Add("--state-dir");
                psi.ArgumentList.Add(StateDirectory);
                psi.ArgumentList.Add("--control-socket");
                psi.ArgumentList.Add(ControlSocketPath);
                psi.ArgumentList.Add("--watch-ppid");
                psi.ArgumentList.Add(Environment.ProcessId.ToString());

                spawnedProc = Process.Start(psi);
                if (spawnedProc is null)
                {
                    if (!silent) SetBanner("无法启动本地组网守护进程 sshmon-netd.exe。", isError: true);
                    return false;
                }

                stderrRing = new StderrRingBuffer(8_192);
                // Continuously drain stderr into bounded ring buffer to prevent 4 KiB Windows pipe deadlock
                _ = Task.Run(() => DrainDaemonStderrAsync(spawnedProc.StandardError.BaseStream, stderrRing));

                lock (_stateLock)
                {
                    _daemonProcess = spawnedProc;
                    _daemonStderr = stderrRing;
                }
            }
            catch (Exception ex)
            {
                CleanupSpawnedDaemonProcess(spawnedProc);
                if (!silent) SetBanner($"无法启动本地组网守护进程：{SshOutputSanitizer.CleanSingleLine(ex.Message)}", isError: true);
                return false;
            }

            bool readyOk = false;
            try
            {
                for (int attempt = 0; attempt < 25; attempt++)
                {
                    if (IsShuttingDown || cancellationToken.IsCancellationRequested)
                    {
                        break;
                    }

                    try
                    {
                        var ready = await _client.GetStatusAsync(TimeSpan.FromSeconds(1), cancellationToken).ConfigureAwait(false);
                        ApplyStatus(ready);
                        readyOk = true;
                        return true;
                    }
                    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                    {
                        break;
                    }
                    catch
                    {
                        bool exited = false;
                        try { exited = spawnedProc.HasExited; } catch { exited = true; }
                        if (exited)
                        {
                            break;
                        }

                        try
                        {
                            await Task.Delay(80, cancellationToken).ConfigureAwait(false);
                        }
                        catch (OperationCanceledException)
                        {
                            break;
                        }
                    }
                }
            }
            finally
            {
                if (!readyOk)
                {
                    CleanupSpawnedDaemonProcess(spawnedProc);
                }
            }

            if (!silent && !IsShuttingDown && !cancellationToken.IsCancellationRequested)
            {
                string diag = SshOutputSanitizer.CleanSingleLine(stderrRing?.GetTailText(256) ?? string.Empty).Trim();
                SetBanner(
                    string.IsNullOrEmpty(diag)
                        ? "本地组网守护进程启动超时或异常退出。"
                        : $"本地组网守护进程启动超时或异常退出：{diag}",
                    isError: true);
            }

            return false;
        }
        finally
        {
            try { _ensureDaemonLock.Release(); } catch (ObjectDisposedException) { }
        }
    }

    private void CleanupSpawnedDaemonProcess(Process? proc)
    {
        if (proc is null)
        {
            return;
        }

        lock (_stateLock)
        {
            if (ReferenceEquals(_daemonProcess, proc))
            {
                _daemonProcess = null;
            }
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

    private static async Task DrainDaemonStderrAsync(Stream stderrStream, StderrRingBuffer ringBuffer)
    {
        byte[] buffer = new byte[2_048];
        try
        {
            while (true)
            {
                int read = await stderrStream.ReadAsync(buffer).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }

                ringBuffer.Append(buffer.AsSpan(0, read));
            }
        }
        catch
        {
            // Pipe closed or process terminated
        }
    }

    public async Task RefreshStatusSilentlyAsync(CancellationToken cancellationToken = default)
    {
        if (IsShuttingDown) return;
        try
        {
            var latest = await _client.GetStatusAsync(TimeSpan.FromSeconds(3), cancellationToken).ConfigureAwait(false);
            ApplyStatus(latest);
        }
        catch
        {
            if (Status.Running)
            {
                ApplyStatus(Status with { Running = false });
            }
        }
    }

    public void SetSettingsVisible(bool visible)
    {
        _isSettingsVisible = visible;
        UpdatePollingLoop();
    }

    public void SetCloudSnapshotSyncEnabled(bool enabled)
    {
        if (CloudSnapshotSyncEnabled == enabled) return;
        CloudSnapshotSyncEnabled = enabled;
        UpdateSnapshotSyncLoop();
    }

    public void SetPreventSleepWhenConnector(bool enabled)
    {
        PreventSleepWhenConnector = enabled;
        UpdateSleepAssertion();
    }

    public async Task<bool> AuthenticateAsync(
        bool isRegister,
        string serverUrl,
        string username,
        string password,
        string? totpCode = null,
        string? deviceName = null,
        CancellationToken cancellationToken = default)
    {
        string? validServer = MeshShareLinkParser.ValidateServerUrl(serverUrl);
        if (validServer is null)
        {
            string trimmed = (serverUrl ?? string.Empty).Trim().ToLowerInvariant();
            SetBanner(
                trimmed.StartsWith("http://", StringComparison.Ordinal)
                    ? "安全拦截：公网协调服务器必须使用 https:// 加密协议（仅本机 127.0.0.1 调试允许 http://）。"
                    : "协调服务器地址无效，请输入完整的 https:// 服务器地址。",
                isError: true);
            return false;
        }

        string cleanUser = (username ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(cleanUser))
        {
            SetBanner("请输入组网账号用户名。", isError: true);
            return false;
        }

        if (string.IsNullOrEmpty(password))
        {
            SetBanner("请输入登录密码。", isError: true);
            return false;
        }

        if (isRegister && password.Length < 8)
        {
            SetBanner("安全策略要求：新账号密码长度至少为 8 位字符。", isError: true);
            return false;
        }

        string resolvedDevice = string.IsNullOrWhiteSpace(deviceName) ? Environment.MachineName : deviceName.Trim();
        if (!await EnsureDaemonRunningAsync(silent: false, cancellationToken).ConfigureAwait(false))
        {
            return false;
        }

        try
        {
            var next = isRegister
                ? await _client.RegisterAsync(validServer, cleanUser, password, resolvedDevice, cancellationToken: cancellationToken).ConfigureAwait(false)
                : await _client.LoginAsync(validServer, cleanUser, password, totpCode, resolvedDevice, cancellationToken: cancellationToken).ConfigureAwait(false);
            TotpRequiredForLogin = false;
            ApplyStatus(next);
            SetBanner(isRegister ? "注册成功并已接入组网协调服务器。" : "登录成功，本机组网节点已上线。", isError: false);
            return true;
        }
        catch (Exception ex)
        {
            string msg = SshOutputSanitizer.CleanSingleLine(ex.Message);
            if (!isRegister && (msg.Contains("两步验证") || msg.Contains("2FA") || msg.Contains("totp", StringComparison.OrdinalIgnoreCase)))
            {
                TotpRequiredForLogin = true;
            }

            SetBanner(msg, isError: true);
            return false;
        }
    }

    public async Task LogoutAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            var next = await _client.LogoutAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
            ApplyStatus(next);
            SetBanner("已退出组网账号并断开所有对端隧道。", isError: false);
        }
        catch (Exception ex)
        {
            SetBanner(SshOutputSanitizer.CleanSingleLine(ex.Message), isError: true);
        }
    }

    public async Task<bool> UpdateSelfPolicyAsync(MeshNodeSelfPolicy nextPolicy, CancellationToken cancellationToken = default)
    {
        bool enablingPty = nextPolicy.AllowHostPty && !Status.SelfPolicy.AllowHostPty;
        bool enablingConnector = nextPolicy.ActAsConnector && !Status.SelfPolicy.ActAsConnector;

        if (enablingPty || enablingConnector)
        {
            string reason = enablingPty
                ? "开启本机直连终端授信需要验证你的 Windows 登录身份"
                : "开启本机作为局域网穿透入口需要验证你的 Windows 登录身份";
            bool approved = await _ownerVerifier.VerifyOwnerAsync(reason, cancellationToken).ConfigureAwait(false);
            if (!approved)
            {
                SetBanner(
                    enablingPty ? "未通过身份验证，本机直连终端授信保持关闭。" : "未通过身份验证，内网穿透入口保持关闭。",
                    isError: true);
                return false;
            }
        }

        if (!await EnsureDaemonRunningAsync(silent: false, cancellationToken).ConfigureAwait(false))
        {
            return false;
        }

        try
        {
            var next = await _client.UpdateSelfPolicyAsync(nextPolicy, cancellationToken: cancellationToken).ConfigureAwait(false);
            ApplyStatus(next);
            SetBanner("本机授信与内网入口策略已更新并实时同步。", isError: false);
            return true;
        }
        catch (Exception ex)
        {
            SetBanner(SshOutputSanitizer.CleanSingleLine(ex.Message), isError: true);
            return false;
        }
    }

    public Task<MeshShareCodeInfo> CreateShareAsync(MeshCreateShareRequest request, CancellationToken cancellationToken = default) =>
        _client.CreateShareAsync(request, cancellationToken: cancellationToken);

    public Task RevokeShareAsync(string shareId, CancellationToken cancellationToken = default) =>
        _client.RevokeShareAsync(shareId, cancellationToken: cancellationToken);

    public Task RevokeGrantAsync(string grantId, CancellationToken cancellationToken = default) =>
        _client.RevokeGrantAsync(grantId, cancellationToken: cancellationToken);

    public Task<MeshShareGrantInfo> RedeemShareAsync(string serverUrl, string code, CancellationToken cancellationToken = default) =>
        _client.RedeemShareAsync(serverUrl, code, cancellationToken: cancellationToken);

    public Task<MeshPeerRuntimeStatus> PingPeerAsync(string nodeId, CancellationToken cancellationToken = default) =>
        _client.PingPeerAsync(nodeId, cancellationToken: cancellationToken);

    public async Task<MeshPeerRuntimeStatus> UpgradePeerDirectAsync(string nodeId, CancellationToken cancellationToken = default)
    {
        var peer = await _client.UpgradePeerDirectAsync(nodeId, cancellationToken: cancellationToken).ConfigureAwait(false);
        try
        {
            var refreshed = await _client.GetStatusAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
            ApplyStatus(refreshed);
        }
        catch { }
        return peer;
    }

    public async Task<MeshDaemonStatus> UpdateNetPreferencesAsync(MeshNetPreferences prefs, CancellationToken cancellationToken = default)
    {
        var next = await _client.UpdateNetPreferencesAsync(prefs, cancellationToken: cancellationToken).ConfigureAwait(false);
        ApplyStatus(next);
        return next;
    }

    public async Task NotifyNetworkChangedAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            await _client.NotifyNetworkChangedAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch { }
    }

    public async Task<MeshDaemonStatus> RefreshPeersAsync(CancellationToken cancellationToken = default)
    {
        var next = await _client.RefreshPeersAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
        ApplyStatus(next);
        return next;
    }

    public async Task<MeshDaemonStatus> ApproveNodeAsync(string nodeId, bool approved, CancellationToken cancellationToken = default)
    {
        var next = await _client.ApproveNodeAsync(nodeId, approved, cancellationToken: cancellationToken).ConfigureAwait(false);
        ApplyStatus(next);
        return next;
    }

    public async Task<MeshDaemonStatus> TrustPeerKeyAsync(string nodeId, CancellationToken cancellationToken = default)
    {
        bool approved = await _ownerVerifier.VerifyOwnerAsync("重新信任变更后的对端设备公钥需要验证你的 Windows 身份", cancellationToken).ConfigureAwait(false);
        if (!approved)
        {
            throw new UnauthorizedAccessException("身份验证未通过，已保持阻断状态。");
        }

        var next = await _client.TrustPeerKeyAsync(nodeId, cancellationToken: cancellationToken).ConfigureAwait(false);
        ApplyStatus(next);
        return next;
    }

    public Task<MeshWatchTokenResponse> CreateWatchTokenAsync(CancellationToken cancellationToken = default) =>
        _client.CreateWatchTokenAsync(cancellationToken: cancellationToken);

    // MARK: - Plan A Adaptive Cloud Scalar Sync (3s / 15s)

    public void NotifyServerStateChanged()
    {
        if (!IsSnapshotSyncActive)
        {
            return;
        }

        CancellationTokenSource nextDebounce;
        CancellationToken token;
        lock (_stateLock)
        {
            if (IsShuttingDown)
            {
                return;
            }

            try { _debounceCts?.Cancel(); } catch { }
            nextDebounce = new CancellationTokenSource();
            token = nextDebounce.Token;
            _debounceCts = nextDebounce;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(_snapshotDebounceDelay, token).ConfigureAwait(false);
                if (!token.IsCancellationRequested && IsSnapshotSyncActive)
                {
                    TriggerImmediateSnapshotSync();
                }
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
            finally
            {
                lock (_stateLock)
                {
                    if (ReferenceEquals(_debounceCts, nextDebounce))
                    {
                        _debounceCts = null;
                    }
                }

                nextDebounce.Dispose();
            }
        });
    }

    public void TriggerImmediateSnapshotSync()
    {
        if (!IsSnapshotSyncActive)
        {
            return;
        }

        lock (_stateLock)
        {
            if (_syncLoopCts is null)
            {
                UpdateSnapshotSyncLoopLocked();
            }
            else if (_syncSleepCts is not null)
            {
                try { _syncSleepCts.Cancel(); } catch { }
            }
            else
            {
                _pendingImmediateResync = true;
            }
        }
    }

    private void ApplyStatus(MeshDaemonStatus next)
    {
        bool changed;
        lock (_stateLock)
        {
            changed = !AreStatusesEqual(Status, next);
            if (changed)
            {
                Status = next;
            }
        }

        if (changed)
        {
            StatusChanged?.Invoke(next);
        }

        UpdateSleepAssertion();
        UpdatePollingLoop();
        UpdateSnapshotSyncLoop();
    }

    private void UpdatePollingLoop()
    {
        lock (_stateLock)
        {
            bool shouldPoll = !IsShuttingDown && (Status.LoggedIn || _isSettingsVisible);
            if (shouldPoll && _pollCts is null)
            {
                var cts = new CancellationTokenSource();
                var token = cts.Token;
                _pollCts = cts;
                _ = Task.Run(async () =>
                {
                    using var timer = new PeriodicTimer(TimeSpan.FromSeconds(3));
                    try
                    {
                        while (await timer.WaitForNextTickAsync(token).ConfigureAwait(false))
                        {
                            await RefreshStatusSilentlyAsync(token).ConfigureAwait(false);
                        }
                    }
                    catch (OperationCanceledException)
                    {
                    }
                    finally
                    {
                        lock (_stateLock)
                        {
                            if (ReferenceEquals(_pollCts, cts))
                            {
                                _pollCts = null;
                            }
                        }

                        cts.Dispose();
                    }
                });
            }
            else if (!shouldPoll && _pollCts is not null)
            {
                var toCancel = _pollCts;
                _pollCts = null;
                try { toCancel.Cancel(); } catch { }
            }
        }
    }

    private void UpdateSnapshotSyncLoop()
    {
        lock (_stateLock)
        {
            UpdateSnapshotSyncLoopLocked();
        }
    }

    private void UpdateSnapshotSyncLoopLocked()
    {
        if (!IsSnapshotSyncActive)
        {
            CancelSnapshotSyncLocked();
            if (!Status.LoggedIn || !CloudSnapshotSyncEnabled)
            {
                SnapshotSyncError = string.Empty;
                CurrentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.DefaultIntervalSeconds;
            }

            return;
        }

        if (_syncLoopCts is not null)
        {
            return;
        }

        var loopCts = new CancellationTokenSource();
        var token = loopCts.Token;
        _syncLoopCts = loopCts;
        _ = Task.Run(() => RunSnapshotSyncLoopAsync(loopCts, token));
    }

    private void CancelSnapshotSyncLocked()
    {
        var debounce = _debounceCts;
        _debounceCts = null;
        try { debounce?.Cancel(); } catch { }

        var sleep = _syncSleepCts;
        try { sleep?.Cancel(); } catch { }

        var loop = _syncLoopCts;
        _syncLoopCts = null;
        try { loop?.Cancel(); } catch { }

        _pendingImmediateResync = false;
    }

    private async Task RunSnapshotSyncLoopAsync(CancellationTokenSource loopCts, CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested && IsSnapshotSyncActive)
            {
                int nextInterval = await PerformSingleSnapshotSyncAsync(ct).ConfigureAwait(false);
                if (ct.IsCancellationRequested || !IsSnapshotSyncActive)
                {
                    break;
                }

                bool immediate;
                lock (_stateLock)
                {
                    immediate = _pendingImmediateResync;
                    _pendingImmediateResync = false;
                }

                if (immediate)
                {
                    continue;
                }

                int clamped = MeshSnapshotReportResponse.ClampIntervalSeconds(nextInterval);
                var sleepCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var sleepToken = sleepCts.Token;
                lock (_stateLock)
                {
                    _syncSleepCts = sleepCts;
                }

                try
                {
                    if (_syncSleepOverride is not null)
                    {
                        await _syncSleepOverride(clamped, sleepToken).ConfigureAwait(false);
                    }
                    else
                    {
                        await Task.Delay(TimeSpan.FromSeconds(clamped), sleepToken).ConfigureAwait(false);
                    }
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                {
                    // Woken early by TriggerImmediateSnapshotSync
                }
                finally
                {
                    lock (_stateLock)
                    {
                        if (ReferenceEquals(_syncSleepCts, sleepCts))
                        {
                            _syncSleepCts = null;
                        }
                    }

                    sleepCts.Dispose();
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        finally
        {
            lock (_stateLock)
            {
                if (ReferenceEquals(_syncLoopCts, loopCts))
                {
                    _syncLoopCts = null;
                }
            }

            loopCts.Dispose();
        }
    }

    private async Task<int> PerformSingleSnapshotSyncAsync(CancellationToken ct)
    {
        var collector = SnapshotCollector;
        if (collector is null)
        {
            return MeshSnapshotReportResponse.DefaultIntervalSeconds;
        }

        try
        {
            var hosts = collector().ToList();
            var request = new MeshSnapshotReportRequest(Status.SelfNodeId, hosts);
            var resp = await _client.ReportSnapshotsAsync(request, TimeSpan.FromSeconds(10), ct).ConfigureAwait(false);
            int clamped = resp.ClampedNextIntervalSeconds;
            SyncedHostCount = hosts.Count;
            LastSnapshotSyncAt = DateTimeOffset.UtcNow;
            SnapshotSyncError = string.Empty;
            CurrentSnapshotSyncIntervalSeconds = clamped;
            return clamped;
        }
        catch (OperationCanceledException)
        {
            return CurrentSnapshotSyncIntervalSeconds;
        }
        catch (Exception ex)
        {
            SnapshotSyncError = SshOutputSanitizer.CleanSingleLine(ex.Message);
            CurrentSnapshotSyncIntervalSeconds = MeshSnapshotReportResponse.DefaultIntervalSeconds;
            return MeshSnapshotReportResponse.DefaultIntervalSeconds;
        }
    }

    private void UpdateSleepAssertion()
    {
        lock (_stateLock)
        {
            bool shouldHold = !IsShuttingDown && PreventSleepWhenConnector && Status.LoggedIn && Status.SelfPolicy.ActAsConnector;
            if (shouldHold && !_sleepAssertionHeld)
            {
                _sleepAssertionHeld = _sleepInhibitor.Acquire();
            }
            else if (!shouldHold && _sleepAssertionHeld)
            {
                _sleepInhibitor.Release();
                _sleepAssertionHeld = false;
            }
        }
    }

    private void SetBanner(string message, bool isError)
    {
        BannerMessage = message;
        BannerIsError = isError;
        BannerChanged?.Invoke(message, isError);
    }

    private async Task StopExistingDaemonAsync(int reportedPid)
    {
        try { await _client.ShutdownAsync(TimeSpan.FromMilliseconds(600)).ConfigureAwait(false); } catch { }

        Process? proc;
        lock (_stateLock)
        {
            proc = _daemonProcess;
            _daemonProcess = null;
        }

        if (proc is not null)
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

            try { proc.Dispose(); } catch { }
        }
        else if (reportedPid > 1 && reportedPid != Environment.ProcessId)
        {
            try
            {
                using var existing = Process.GetProcessById(reportedPid);
                if (existing.ProcessName.StartsWith("sshmon-netd", StringComparison.OrdinalIgnoreCase))
                {
                    existing.Kill(entireProcessTree: true);
                }
            }
            catch
            {
            }
        }

        try { if (File.Exists(ControlSocketPath)) File.Delete(ControlSocketPath); } catch { }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _isShuttingDown, 1) != 0)
        {
            return;
        }

        lock (_stateLock)
        {
            var poll = _pollCts;
            _pollCts = null;
            try { poll?.Cancel(); } catch { }
            CancelSnapshotSyncLocked();

            if (_sleepAssertionHeld)
            {
                _sleepInhibitor.Release();
                _sleepAssertionHeld = false;
            }
        }

        bool lockAcquired = false;
        try
        {
            lockAcquired = await _ensureDaemonLock.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);
        }
        catch
        {
        }

        try
        {
            await StopExistingDaemonAsync(0).ConfigureAwait(false);
        }
        finally
        {
            if (lockAcquired)
            {
                try { _ensureDaemonLock.Release(); } catch { }
            }
        }

        if (_ownsClient && _client is IDisposable d)
        {
            d.Dispose();
        }
    }

    internal static bool AreStatusesEqual(MeshDaemonStatus? a, MeshDaemonStatus? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;

        return a.Running == b.Running
            && string.Equals(a.Version, b.Version, StringComparison.Ordinal)
            && a.Pid == b.Pid
            && a.LoggedIn == b.LoggedIn
            && string.Equals(a.ServerUrl, b.ServerUrl, StringComparison.Ordinal)
            && a.SignalConnected == b.SignalConnected
            && string.Equals(a.SelfNodeId, b.SelfNodeId, StringComparison.Ordinal)
            && string.Equals(a.SelfPublicKey, b.SelfPublicKey, StringComparison.Ordinal)
            && a.SelfNatType == b.SelfNatType
            && string.Equals(a.PortMapStatus, b.PortMapStatus, StringComparison.Ordinal)
            && a.UdpRelayActive == b.UdpRelayActive
            && Equals(a.User, b.User)
            && AreSelfPoliciesEqual(a.SelfPolicy, b.SelfPolicy)
            && AreNetPrefsEqual(a.NetPrefs, b.NetPrefs)
            && AreListsEqual(a.Peers, b.Peers, ArePeersEqual)
            && AreListsEqual(a.MyShares, b.MyShares, AreSharesEqual)
            && AreListsEqual(a.ReceivedGrants, b.ReceivedGrants, AreGrantsEqual);
    }

    private static bool AreSelfPoliciesEqual(MeshNodeSelfPolicy? a, MeshNodeSelfPolicy? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return a.AllowHostMetrics == b.AllowHostMetrics
            && a.AllowHostPty == b.AllowHostPty
            && a.ActAsConnector == b.ActAsConnector
            && AreSubnetPoliciesEqual(a.SubnetPolicy, b.SubnetPolicy);
    }

    private static bool AreSubnetPoliciesEqual(MeshSubnetPolicy? a, MeshSubnetPolicy? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return a.Mode == b.Mode && AreStringListsEqual(a.AllowedRules, b.AllowedRules);
    }

    private static bool AreNetPrefsEqual(MeshNetPreferences? a, MeshNetPreferences? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return a.EnablePortMap == b.EnablePortMap
            && a.EnablePublicStun == b.EnablePublicStun
            && a.DirectOnly == b.DirectOnly
            && a.BypassTun == b.BypassTun
            && AreStringListsEqual(a.PublicStunServers, b.PublicStunServers);
    }

    private static bool ArePeersEqual(MeshPeerRuntimeStatus? a, MeshPeerRuntimeStatus? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return a.LinkType == b.LinkType
            && a.RttMillis == b.RttMillis
            && string.Equals(a.RemoteAddr, b.RemoteAddr, StringComparison.Ordinal)
            && string.Equals(a.LastError, b.LastError, StringComparison.Ordinal)
            && a.KeyConflict == b.KeyConflict
            && AreNodesEqual(a.Node, b.Node);
    }

    private static bool AreNodesEqual(MeshNodeInfo? a, MeshNodeInfo? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return string.Equals(a.Id, b.Id, StringComparison.Ordinal)
            && string.Equals(a.OwnerUserId, b.OwnerUserId, StringComparison.Ordinal)
            && string.Equals(a.OwnerUsername, b.OwnerUsername, StringComparison.Ordinal)
            && string.Equals(a.Name, b.Name, StringComparison.Ordinal)
            && string.Equals(a.Hostname, b.Hostname, StringComparison.Ordinal)
            && string.Equals(a.OsType, b.OsType, StringComparison.Ordinal)
            && string.Equals(a.Version, b.Version, StringComparison.Ordinal)
            && string.Equals(a.PublicKey, b.PublicKey, StringComparison.Ordinal)
            && string.Equals(a.KeyFingerprint, b.KeyFingerprint, StringComparison.Ordinal)
            && a.KeyVerified == b.KeyVerified
            && a.PendingApproval == b.PendingApproval
            && a.NatType == b.NatType
            && a.Online == b.Online
            && a.AllowHostMetrics == b.AllowHostMetrics
            && a.AllowHostPty == b.AllowHostPty
            && a.ActAsConnector == b.ActAsConnector
            && a.IsSharedWithMe == b.IsSharedWithMe
            && string.Equals(a.GrantId, b.GrantId, StringComparison.Ordinal)
            && string.Equals(a.GrantTicket, b.GrantTicket, StringComparison.Ordinal)
            && a.LastSeenAt == b.LastSeenAt
            && a.CreatedAt == b.CreatedAt
            && AreSubnetPoliciesEqual(a.SubnetPolicy, b.SubnetPolicy)
            && AreStringListsEqual(a.LanSubnets, b.LanSubnets)
            && AreListsEqual(a.Endpoints, b.Endpoints, static (x, y) => Equals(x, y));
    }

    private static bool AreSharesEqual(MeshShareCodeInfo? a, MeshShareCodeInfo? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return string.Equals(a.Id, b.Id, StringComparison.Ordinal)
            && string.Equals(a.Code, b.Code, StringComparison.Ordinal)
            && string.Equals(a.ShareUrl, b.ShareUrl, StringComparison.Ordinal)
            && string.Equals(a.NodeId, b.NodeId, StringComparison.Ordinal)
            && string.Equals(a.NodeName, b.NodeName, StringComparison.Ordinal)
            && string.Equals(a.OwnerUserId, b.OwnerUserId, StringComparison.Ordinal)
            && string.Equals(a.OwnerUsername, b.OwnerUsername, StringComparison.Ordinal)
            && string.Equals(a.Note, b.Note, StringComparison.Ordinal)
            && a.AllowHostMetrics == b.AllowHostMetrics
            && a.AllowHostPty == b.AllowHostPty
            && a.MaxUses == b.MaxUses
            && a.UsedCount == b.UsedCount
            && a.MaxSessions == b.MaxSessions
            && a.ExpiresAt == b.ExpiresAt
            && a.RevokedAt == b.RevokedAt
            && a.CreatedAt == b.CreatedAt
            && AreSubnetPoliciesEqual(a.SubnetPolicy, b.SubnetPolicy);
    }

    private static bool AreGrantsEqual(MeshShareGrantInfo? a, MeshShareGrantInfo? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return string.Equals(a.Id, b.Id, StringComparison.Ordinal)
            && string.Equals(a.ShareCodeId, b.ShareCodeId, StringComparison.Ordinal)
            && string.Equals(a.Code, b.Code, StringComparison.Ordinal)
            && string.Equals(a.NodeId, b.NodeId, StringComparison.Ordinal)
            && string.Equals(a.NodeName, b.NodeName, StringComparison.Ordinal)
            && string.Equals(a.OwnerUserId, b.OwnerUserId, StringComparison.Ordinal)
            && string.Equals(a.OwnerUsername, b.OwnerUsername, StringComparison.Ordinal)
            && string.Equals(a.GranteeUserId, b.GranteeUserId, StringComparison.Ordinal)
            && string.Equals(a.GranteeUsername, b.GranteeUsername, StringComparison.Ordinal)
            && a.AllowHostMetrics == b.AllowHostMetrics
            && a.AllowHostPty == b.AllowHostPty
            && a.MaxSessions == b.MaxSessions
            && a.UsedSessions == b.UsedSessions
            && a.ExpiresAt == b.ExpiresAt
            && a.RevokedAt == b.RevokedAt
            && string.Equals(a.GrantTicket, b.GrantTicket, StringComparison.Ordinal)
            && a.CreatedAt == b.CreatedAt
            && AreSubnetPoliciesEqual(a.SubnetPolicy, b.SubnetPolicy);
    }

    private static bool AreStringListsEqual(IReadOnlyList<string>? a, IReadOnlyList<string>? b) =>
        AreListsEqual(a, b, static (x, y) => string.Equals(x, y, StringComparison.Ordinal));

    private static bool AreListsEqual<T>(IReadOnlyList<T>? a, IReadOnlyList<T>? b, Func<T, T, bool> itemEquals)
    {
        if (ReferenceEquals(a, b)) return true;
        int countA = a?.Count ?? 0;
        int countB = b?.Count ?? 0;
        if (countA != countB) return false;
        if (countA == 0) return true;

        for (int i = 0; i < countA; i++)
        {
            if (!itemEquals(a![i], b![i]))
            {
                return false;
            }
        }

        return true;
    }

    private sealed class StderrRingBuffer
    {
        private readonly object _lock = new();
        private readonly byte[] _buffer;
        private int _writePos;
        private int _count;

        public StderrRingBuffer(int capacity)
        {
            _buffer = new byte[Math.Max(256, capacity)];
        }

        public void Append(ReadOnlySpan<byte> data)
        {
            if (data.IsEmpty)
            {
                return;
            }

            lock (_lock)
            {
                if (data.Length >= _buffer.Length)
                {
                    data[^_buffer.Length..].CopyTo(_buffer);
                    _writePos = 0;
                    _count = _buffer.Length;
                    return;
                }

                int firstChunk = Math.Min(data.Length, _buffer.Length - _writePos);
                data[..firstChunk].CopyTo(_buffer.AsSpan(_writePos, firstChunk));
                int remaining = data.Length - firstChunk;
                if (remaining > 0)
                {
                    data[firstChunk..].CopyTo(_buffer.AsSpan(0, remaining));
                }

                _writePos = (_writePos + data.Length) % _buffer.Length;
                _count = Math.Min(_buffer.Length, _count + data.Length);
            }
        }

        public string GetTailText(int maxChars)
        {
            byte[] snapshot;
            lock (_lock)
            {
                if (_count == 0)
                {
                    return string.Empty;
                }

                snapshot = new byte[_count];
                int start = (_writePos - _count + _buffer.Length) % _buffer.Length;
                int first = Math.Min(_count, _buffer.Length - start);
                Array.Copy(_buffer, start, snapshot, 0, first);
                if (first < _count)
                {
                    Array.Copy(_buffer, 0, snapshot, first, _count - first);
                }
            }

            string text = Encoding.UTF8.GetString(snapshot).Trim();
            return text.Length > maxChars ? text[^maxChars..] : text;
        }
    }
}
