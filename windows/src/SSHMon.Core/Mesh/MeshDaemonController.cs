using System.Diagnostics;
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
    private Process? _daemonProcess;
    private CancellationTokenSource? _pollCts;
    private CancellationTokenSource? _syncLoopCts;
    private CancellationTokenSource? _syncSleepCts;
    private CancellationTokenSource? _debounceCts;
    private bool _pendingImmediateResync;
    private bool _isSettingsVisible;
    private bool _isShuttingDown;
    private bool _sleepAssertionHeld;

    public string StateDirectory { get; }
    public string ControlSocketPath { get; }

    public MeshDaemonStatus Status { get; private set; } = new();
    public bool CloudSnapshotSyncEnabled { get; private set; } = true;
    public bool PreventSleepWhenConnector { get; private set; }
    public bool SleepAssertionActive => _sleepAssertionHeld;
    public DateTimeOffset? LastSnapshotSyncAt { get; private set; }
    public int SyncedHostCount { get; private set; }
    public string SnapshotSyncError { get; private set; } = string.Empty;
    public int CurrentSnapshotSyncIntervalSeconds { get; private set; } = MeshSnapshotReportResponse.DefaultIntervalSeconds;
    public bool TotpRequiredForLogin { get; private set; }
    public string BannerMessage { get; private set; } = string.Empty;
    public bool BannerIsError { get; private set; }

    public Func<IReadOnlyList<MeshScalarHostSnapshot>>? SnapshotCollector { get; set; }

    public event Action<MeshDaemonStatus>? StatusChanged;
    public event Action<string, bool>? BannerChanged;

    public bool IsSnapshotSyncActive =>
        !_isShuttingDown && Status.LoggedIn && CloudSnapshotSyncEnabled && SnapshotCollector is not null;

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
        if (_isShuttingDown)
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

            var proc = Process.Start(psi);
            if (proc is null)
            {
                if (!silent) SetBanner("无法启动本地组网守护进程 sshmon-netd.exe。", isError: true);
                return false;
            }

            lock (_stateLock)
            {
                _daemonProcess = proc;
            }
        }
        catch (Exception ex)
        {
            if (!silent) SetBanner($"无法启动本地组网守护进程：{SshOutputSanitizer.CleanSingleLine(ex.Message)}", isError: true);
            return false;
        }

        for (int attempt = 0; attempt < 25; attempt++)
        {
            if (_isShuttingDown || cancellationToken.IsCancellationRequested)
            {
                return false;
            }

            try
            {
                var ready = await _client.GetStatusAsync(TimeSpan.FromSeconds(1), cancellationToken).ConfigureAwait(false);
                ApplyStatus(ready);
                return true;
            }
            catch
            {
                if (_daemonProcess is { HasExited: true })
                {
                    break;
                }

                await Task.Delay(80, cancellationToken).ConfigureAwait(false);
            }
        }

        if (!silent)
        {
            SetBanner("本地组网守护进程启动超时或异常退出。", isError: true);
        }

        return false;
    }

    public async Task RefreshStatusSilentlyAsync(CancellationToken cancellationToken = default)
    {
        if (_isShuttingDown) return;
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
            _debounceCts?.Cancel();
            _debounceCts?.Dispose();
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
        if (Status != next)
        {
            Status = next;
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
            bool shouldPoll = !_isShuttingDown && (Status.LoggedIn || _isSettingsVisible);
            if (shouldPoll && _pollCts is null)
            {
                var cts = new CancellationTokenSource();
                _pollCts = cts;
                _ = Task.Run(async () =>
                {
                    using var timer = new PeriodicTimer(TimeSpan.FromSeconds(3));
                    try
                    {
                        while (await timer.WaitForNextTickAsync(cts.Token).ConfigureAwait(false))
                        {
                            await RefreshStatusSilentlyAsync(cts.Token).ConfigureAwait(false);
                        }
                    }
                    catch (OperationCanceledException)
                    {
                    }
                });
            }
            else if (!shouldPoll && _pollCts is not null)
            {
                _pollCts.Cancel();
                _pollCts.Dispose();
                _pollCts = null;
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
        _syncLoopCts = loopCts;
        _ = Task.Run(() => RunSnapshotSyncLoopAsync(loopCts.Token));
    }

    private void CancelSnapshotSyncLocked()
    {
        _debounceCts?.Cancel();
        _debounceCts?.Dispose();
        _debounceCts = null;

        _syncSleepCts?.Cancel();
        _syncSleepCts?.Dispose();
        _syncSleepCts = null;

        _syncLoopCts?.Cancel();
        _syncLoopCts?.Dispose();
        _syncLoopCts = null;

        _pendingImmediateResync = false;
    }

    private async Task RunSnapshotSyncLoopAsync(CancellationToken ct)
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
                lock (_stateLock)
                {
                    _syncSleepCts = sleepCts;
                }

                try
                {
                    if (_syncSleepOverride is not null)
                    {
                        await _syncSleepOverride(clamped, sleepCts.Token).ConfigureAwait(false);
                    }
                    else
                    {
                        await Task.Delay(TimeSpan.FromSeconds(clamped), sleepCts.Token).ConfigureAwait(false);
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
                        if (_syncSleepCts == sleepCts)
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
                _syncLoopCts = null;
            }
        }
    }

    private async Task<int> PerformSingleSnapshotSyncAsync(CancellationToken ct)
    {
        var collector = SnapshotCollector;
        if (collector is null)
        {
            return MeshSnapshotReportResponse.DefaultIntervalSeconds;
        }

        var hosts = collector().ToList();
        var request = new MeshSnapshotReportRequest(Status.SelfNodeId, hosts);

        try
        {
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
        bool shouldHold = !_isShuttingDown && PreventSleepWhenConnector && Status.LoggedIn && Status.SelfPolicy.ActAsConnector;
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

            proc.Dispose();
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
        if (_isShuttingDown) return;
        _isShuttingDown = true;

        lock (_stateLock)
        {
            _pollCts?.Cancel();
            _pollCts?.Dispose();
            _pollCts = null;
            CancelSnapshotSyncLocked();
        }

        if (_sleepAssertionHeld)
        {
            _sleepInhibitor.Release();
            _sleepAssertionHeld = false;
        }

        await StopExistingDaemonAsync(0).ConfigureAwait(false);
        if (_ownsClient && _client is IDisposable d)
        {
            d.Dispose();
        }
    }
}
