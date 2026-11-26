using System.Text;
using Renci.SshNet;
using SSHMon.Core.Collectors;
using SSHMon.Core.Security;

namespace SSHMon.Core.Ssh;

/// <summary>
/// Runs agentless Basic (1s) and Slow (5s/30s) <c>SM2</c> collector streams concurrently over a single
/// multiplexed <see cref="SshMultiplexedClient"/>.
/// Automatically hibernates the Slow channel after 12 seconds when no detail view is active,
/// and wakes it immediately upon expansion. Matches macOS <c>SSHMonitorRunner</c>.
/// </summary>
public sealed class SshMonitorRunner : IAsyncDisposable
{
    public static readonly TimeSpan SlowHibernationIdleDelay = TimeSpan.FromSeconds(12);

    private readonly SshConnectionFactory _factory;
    private readonly SshConnectionOptions _options;
    private readonly SshInteractionHandler? _interaction;
    private readonly Action<MetricsSnapshot> _onSnapshot;
    private readonly Action? _onFirstFrame;
    private readonly bool _preferDarwinNetd;

    private readonly object _lock = new();
    private readonly MetricsProcessor _processor = new();
    private readonly CancellationTokenSource _stopCts = new();

    private SshMultiplexedClient? _client;
    private SshCommand? _basicCommand;
    private SshCommand? _slowCommand;
    private CancellationTokenSource? _slowCts;
    private Guid _slowGeneration = Guid.NewGuid();

    private SshErrorCode? _stopReason;
    private int? _stopTimeoutSeconds;
    private bool _startedStreaming;
    private bool _hasBasic;
    private bool _hasBasicVolumes;
    private bool _firedFirstFrame;
    private bool _hasSlowSample;
    private bool _detailActive;
    private bool _slowPaused;
    private bool _credentialWarning;
    private DateTimeOffset _lastBasicAt = DateTimeOffset.UtcNow;
    private DateTimeOffset _lastDetailChangeAt = DateTimeOffset.UtcNow;
    private string? _slowFailureMessage;
    private readonly StringBuilder _basicStderr = new();
    private readonly StringBuilder _slowStderr = new();
    private int _disposed;

    public SshMonitorRunner(
        SshConnectionFactory factory,
        SshConnectionOptions options,
        Action<MetricsSnapshot> onSnapshot,
        Action? onFirstFrame = null,
        SshInteractionHandler? interaction = null,
        bool detailInitiallyActive = true,
        bool preferDarwinNetd = true)
    {
        _factory = factory;
        _options = options with { Profile = SshSessionProfile.Monitor };
        _onSnapshot = onSnapshot;
        _onFirstFrame = onFirstFrame;
        _interaction = interaction;
        _detailActive = detailInitiallyActive;
        _preferDarwinNetd = preferDarwinNetd;
    }

    public void SetDetailActive(bool isActive)
    {
        bool shouldWakeSlow;
        lock (_lock)
        {
            if (_detailActive != isActive)
            {
                _detailActive = isActive;
                _lastDetailChangeAt = DateTimeOffset.UtcNow;
            }

            shouldWakeSlow = isActive && _startedStreaming && _stopReason is null && _slowPaused && _client?.IsConnected == true;
        }

        if (shouldWakeSlow)
        {
            _ = Task.Run(SpawnSlowSessionIfNeeded);
        }
    }

    public void Cancel(SshErrorCode reason = SshErrorCode.Cancelled, int? timeoutSeconds = null)
    {
        bool disposed;
        lock (_lock)
        {
            disposed = _disposed != 0;
            _stopReason ??= reason;
            _stopTimeoutSeconds ??= timeoutSeconds;
        }

        if (!disposed)
        {
            try { _stopCts.Cancel(); } catch (ObjectDisposedException) { }
        }

        StopSlowCommand();
        try { _basicCommand?.CancelAsync(); } catch { }
    }

    public async Task<SshCommandResult> RunAsync(CancellationToken externalCancellation = default)
    {
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_stopCts.Token, externalCancellation);
        CancellationToken ct = linkedCts.Token;

        try
        {
            _client = await _factory.ConnectAsync(_options, _interaction, ct).ConfigureAwait(false);
            lock (_lock)
            {
                _credentialWarning = _client.CredentialWarning;
            }

            string basicScript = RemoteCollectorScripts.GetBasicScript(_preferDarwinNetd);
            _basicCommand = _client.TargetClient.CreateCommand(WrapShellScript(basicScript));

            lock (_lock)
            {
                _startedStreaming = true;
                _lastBasicAt = DateTimeOffset.UtcNow;
                _lastDetailChangeAt = DateTimeOffset.UtcNow;
                _slowPaused = true;
            }

            var basicAsyncResult = _basicCommand.BeginExecute();

            // Separate watchdog CTS from stderr drain CTS so final stderr diagnostics are not truncated on exit
            using var watchdogCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            using var stderrDrainCts = CancellationTokenSource.CreateLinkedTokenSource(externalCancellation);

            var basicOutTask = ReadStreamAsync(_basicCommand.OutputStream, isBasic: true, generation: null, ct);
            var basicErrTask = DrainStderrAsync(_basicCommand.ExtendedOutputStream, _basicStderr, stderrDrainCts.Token);
            var watchdogTask = RunWatchdogAsync(watchdogCts.Token);

            // Always run one initial slow pass so capabilities & initial slow snapshot populate;
            // watchdog hibernates it after 12s if no detail panel is active.
            SpawnSlowSessionIfNeeded();

            await basicOutTask.ConfigureAwait(false);
            StopSlowCommand();
            try { await watchdogCts.CancelAsync().ConfigureAwait(false); } catch { }

            // Allow stderr to drain naturally before cancelling stderrDrainCts
            try { await basicErrTask.WaitAsync(TimeSpan.FromMilliseconds(350)).ConfigureAwait(false); } catch { }
            try { await stderrDrainCts.CancelAsync().ConfigureAwait(false); } catch { }
            try { await watchdogTask.WaitAsync(TimeSpan.FromMilliseconds(300)).ConfigureAwait(false); } catch { }

            int exitCode = 0;
            try
            {
                if (basicAsyncResult.IsCompleted)
                {
                    _basicCommand.EndExecute(basicAsyncResult);
                    exitCode = _basicCommand.ExitStatus ?? 0;
                }
            }
            catch
            {
                exitCode = _basicCommand.ExitStatus ?? -1;
            }

            SshErrorCode? reason;
            int? timeoutSec;
            bool hadBasic;
            lock (_lock)
            {
                reason = _stopReason;
                timeoutSec = _stopTimeoutSeconds;
                hadBasic = _hasBasic;
            }

            if (externalCancellation.IsCancellationRequested || reason == SshErrorCode.Cancelled)
            {
                throw new SshConnectionException(SshErrorCode.Cancelled, SshConnectionStage.Collection);
            }

            if (reason.HasValue)
            {
                throw new SshConnectionException(reason.Value, SshConnectionStage.Collection, BuildDiagnostic(), timeoutSec);
            }

            string diagnostic = BuildDiagnostic();
            if (exitCode != 0)
            {
                throw new SshConnectionException(
                    SshErrorCode.ConnectionFailed,
                    SshConnectionStage.Collection,
                    string.IsNullOrEmpty(diagnostic) ? $"远端采集进程异常退出（exit={exitCode}）。" : diagnostic);
            }

            if (!hadBasic)
            {
                throw new SshConnectionException(SshErrorCode.InvalidMetrics, SshConnectionStage.Collection, diagnostic);
            }

            // Basic stream is an infinite monitoring loop; reaching EOF unexpectedly means the connection dropped!
            throw new SshConnectionException(
                SshErrorCode.ConnectionFailed,
                SshConnectionStage.Collection,
                string.IsNullOrEmpty(diagnostic) ? "远端采集流意外结束（EOF）。" : diagnostic);
        }
        finally
        {
            await DisposeAsync().ConfigureAwait(false);
        }
    }

    private void SpawnSlowSessionIfNeeded()
    {
        SshMultiplexedClient? client;
        Guid generation;
        CancellationTokenSource slowCts;
        CancellationToken slowToken;

        lock (_lock)
        {
            if (Volatile.Read(ref _disposed) != 0
                || _stopReason is not null
                || !_startedStreaming
                || _client?.IsConnected != true)
            {
                return;
            }

            if (_slowCommand is not null && !_slowPaused)
            {
                return;
            }

            client = _client;
            generation = Guid.NewGuid();
            _slowGeneration = generation;
            _slowPaused = false;
            _slowFailureMessage = null;
            lock (_slowStderr)
            {
                _slowStderr.Clear();
            }

            slowCts = CancellationTokenSource.CreateLinkedTokenSource(_stopCts.Token);
            slowToken = slowCts.Token;
            _slowCts = slowCts;
        }

        try
        {
            string slowScript = RemoteCollectorScripts.GetSlowScript(_preferDarwinNetd);
            var cmd = client.TargetClient.CreateCommand(WrapShellScript(slowScript));
            lock (_lock)
            {
                if (Volatile.Read(ref _disposed) != 0 || _slowGeneration != generation || _stopReason is not null)
                {
                    cmd.Dispose();
                    if (ReferenceEquals(_slowCts, slowCts))
                    {
                        _slowCts = null;
                    }

                    slowCts.Dispose();
                    return;
                }

                _slowCommand = cmd;
            }

            _ = cmd.BeginExecute();
            var slowOutTask = Task.Run(() => ReadStreamAsync(cmd.OutputStream, isBasic: false, generation: generation, slowToken));
            var slowErrTask = Task.Run(() => DrainStderrAsync(cmd.ExtendedOutputStream, _slowStderr, slowToken));
            // Dispose slowCts ONLY after both reader tasks finish so neither can observe ObjectDisposedException
            _ = Task.WhenAll(slowOutTask, slowErrTask).ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                slowCts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
        catch
        {
            lock (_lock)
            {
                if (_slowGeneration == generation)
                {
                    _slowCommand = null;
                    _slowPaused = true;
                }

                if (ReferenceEquals(_slowCts, slowCts))
                {
                    _slowCts = null;
                }
            }

            try { slowCts.Cancel(); } catch { }
            slowCts.Dispose();
        }
    }

    private void PauseSlowSessionIfIdle()
    {
        SshCommand? cmdToStop = null;
        CancellationTokenSource? ctsToCancel = null;

        lock (_lock)
        {
            if (_stopReason is not null
                || !_startedStreaming
                || _detailActive
                || !_hasSlowSample
                || _slowPaused
                || (DateTimeOffset.UtcNow - _lastDetailChangeAt) < SlowHibernationIdleDelay
                || _slowCommand is null)
            {
                return;
            }

            _slowPaused = true;
            _slowGeneration = Guid.NewGuid();
            cmdToStop = _slowCommand;
            _slowCommand = null;
            ctsToCancel = _slowCts;
            _slowCts = null;
        }

        // Cancel only; slowCts is disposed by the reader-task continuation once both readers complete
        try { ctsToCancel?.Cancel(); } catch { }
        try { cmdToStop?.CancelAsync(); } catch { }
        try { cmdToStop?.Dispose(); } catch { }
    }

    private async Task ReadStreamAsync(Stream stream, bool isBasic, Guid? generation, CancellationToken ct)
    {
        var decoder = new Sm2FrameDecoder();
        byte[] buffer = new byte[16_384];

        try
        {
            while (!ct.IsCancellationRequested)
            {
                int read = await stream.ReadAsync(buffer, ct).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }

                var frames = decoder.Append(buffer.AsSpan(0, read));
                foreach (var frame in frames)
                {
                    bool validKind = isBasic
                        ? frame.Kind is "basic" or "volumes"
                        : frame.Kind != "basic";
                    if (!validKind)
                    {
                        throw new Sm2FrameException(Sm2FrameErrorKind.InvalidFrame, $"意外的帧类型：{frame.Kind}");
                    }

                    AcceptFrame(frame, fromBasicChannel: isBasic);
                }
            }

            bool intentionallyPaused;
            lock (_lock)
            {
                intentionallyPaused = !isBasic && (_slowPaused || generation != _slowGeneration || _stopReason is not null);
            }

            if (!intentionallyPaused && !ct.IsCancellationRequested)
            {
                decoder.Finish();
                if (!isBasic)
                {
                    StopSlowCommand();
                    ReportSlowFailure("慢指标采集会话已结束；基础指标仍在更新，展开详情将自动尝试恢复。");
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch
        {
            if (isBasic)
            {
                bool alreadyStreamingBasic;
                lock (_lock)
                {
                    alreadyStreamingBasic = _hasBasic;
                }

                Cancel(alreadyStreamingBasic ? SshErrorCode.ConnectionFailed : SshErrorCode.InvalidMetrics);
            }
            else
            {
                bool intentionallyPaused;
                lock (_lock)
                {
                    intentionallyPaused = _slowPaused || generation != _slowGeneration || _stopReason is not null;
                }

                if (!intentionallyPaused)
                {
                    StopSlowCommand();
                    ReportSlowFailure("慢指标采集帧无效或超出大小限制；基础指标仍在更新。");
                }
            }
        }
    }

    private void AcceptFrame(RawMetricsFrame frame, bool fromBasicChannel)
    {
        MetricsSnapshot? snapshot;
        bool shouldFireFirst = false;

        lock (_lock)
        {
            if (_stopReason is not null)
            {
                return;
            }

            if (fromBasicChannel && frame.Kind == "volumes")
            {
                _hasBasicVolumes = true;
            }
            else if (!fromBasicChannel && frame.Kind != "volumes")
            {
                // Slow channel recovered!
                _slowFailureMessage = null;
            }

            snapshot = _processor.Process(frame, DateTimeOffset.UtcNow, _slowPaused);
            if (snapshot is null)
            {
                return;
            }

            if (_credentialWarning)
            {
                snapshot = _processor.AddDiagnostic("本次 SSH 已认证，凭据未能保存到 Windows 凭据管理器。") ?? snapshot;
            }

            if (_slowFailureMessage is not null && frame.Kind == "basic")
            {
                snapshot = _processor.SlowChannelEnded(_slowFailureMessage, includeVolumes: !_hasBasicVolumes) ?? snapshot;
            }

            if (frame.Kind == "basic")
            {
                _hasBasic = true;
                _lastBasicAt = DateTimeOffset.UtcNow;
                if (!_firedFirstFrame)
                {
                    _firedFirstFrame = true;
                    shouldFireFirst = true;
                }
            }
            else if (frame.Kind != "volumes")
            {
                _hasSlowSample = true;
            }
        }

        _onSnapshot(snapshot);
        if (shouldFireFirst)
        {
            _onFirstFrame?.Invoke();
        }
    }

    private void ReportSlowFailure(string message)
    {
        MetricsSnapshot? snapshot;
        lock (_lock)
        {
            if (_stopReason is not null)
            {
                return;
            }

            _slowFailureMessage = message;
            snapshot = _processor.SlowChannelEnded(message, includeVolumes: !_hasBasicVolumes);
        }

        if (snapshot is not null)
        {
            _onSnapshot(snapshot);
        }
    }

    private async Task RunWatchdogAsync(CancellationToken ct)
    {
        var timeoutPolicy = new TimeoutPolicy(_options.Server.ConnectionTimeoutSeconds);
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));

        try
        {
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                PauseSlowSessionIfIdle();

                bool stopped;
                bool disconnected;
                SshErrorCode? timeoutErr;
                int limitSec = 0;

                lock (_lock)
                {
                    stopped = _stopReason is not null;
                    disconnected = _startedStreaming && _client?.IsConnected != true;
                    timeoutErr = _startedStreaming
                        ? timeoutPolicy.EvaluateStreamFailure(_hasBasic, DateTimeOffset.UtcNow - _lastBasicAt, out limitSec)
                        : null;
                }

                if (!stopped)
                {
                    if (disconnected)
                    {
                        Cancel(SshErrorCode.ConnectionFailed);
                    }
                    else if (timeoutErr.HasValue)
                    {
                        Cancel(timeoutErr.Value, limitSec);
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private static async Task DrainStderrAsync(Stream stream, StringBuilder target, CancellationToken ct)
    {
        byte[] buf = new byte[4_096];
        try
        {
            while (!ct.IsCancellationRequested)
            {
                int read = await stream.ReadAsync(buf, ct).ConfigureAwait(false);
                if (read <= 0)
                {
                    break;
                }

                lock (target)
                {
                    if (target.Length < 16_384)
                    {
                        target.Append(Encoding.UTF8.GetString(buf, 0, read));
                    }
                }
            }
        }
        catch
        {
        }
    }

    private void StopSlowCommand()
    {
        SshCommand? cmd;
        CancellationTokenSource? cts;
        lock (_lock)
        {
            _slowPaused = true;
            _slowGeneration = Guid.NewGuid();
            cmd = _slowCommand;
            _slowCommand = null;
            cts = _slowCts;
            _slowCts = null;
        }

        // Cancel only; slowCts is disposed by the reader-task continuation once both readers complete
        try { cts?.Cancel(); } catch { }
        try { cmd?.CancelAsync(); } catch { }
        try { cmd?.Dispose(); } catch { }
    }

    private void CancelSlowAndWatchdog()
    {
        StopSlowCommand();
        try { _stopCts.Cancel(); } catch { }
    }

    private string BuildDiagnostic()
    {
        var parts = new List<string>();
        lock (_basicStderr)
        {
            if (_basicStderr.Length > 0)
            {
                parts.Add(_basicStderr.ToString());
            }
        }

        lock (_slowStderr)
        {
            if (_slowStderr.Length > 0)
            {
                parts.Add(_slowStderr.ToString());
            }
        }

        return string.Join("\n", parts);
    }

    private static string WrapShellScript(string script)
    {
        // Execute via POSIX sh with single-quoted heredoc so no variable expansion occurs
        // and no temporary files are written on the remote host.
        const string marker = "__SSHMON_SM2_SCRIPT_EOF__";
        return $"sh <<'{marker}'\n{script}\n{marker}\n";
    }

    public async ValueTask DisposeAsync()
    {
        lock (_lock)
        {
            if (_disposed != 0)
            {
                return;
            }

            _disposed = 1;
        }

        CancelSlowAndWatchdog();

        if (_basicCommand is not null)
        {
            try { _basicCommand.CancelAsync(); } catch { }
            try { _basicCommand.Dispose(); } catch { }
            _basicCommand = null;
        }

        if (_client is not null)
        {
            await _client.DisposeAsync().ConfigureAwait(false);
            _client = null;
        }

        _stopCts.Dispose();
    }
}
