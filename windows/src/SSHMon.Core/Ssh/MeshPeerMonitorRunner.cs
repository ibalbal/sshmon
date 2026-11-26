using System.Diagnostics;
using System.Text;
using SSHMon.Core.Collectors;
using SSHMon.Core.Models;
using SSHMon.Core.Security;

namespace SSHMon.Core.Ssh;

/// <summary>
/// Streams <c>SM2\t{json}</c> metrics directly from a Mesh Peer Node via
/// <c>sshmon-netd.exe stream-metrics --control-socket &lt;sock&gt; --peer &lt;nodeId&gt;</c>
/// reusing the exact same <see cref="Sm2FrameDecoder"/> and <see cref="MetricsProcessor"/>.
/// 100% parity with macOS <c>MeshPeerMonitorRunner</c>.
/// </summary>
public sealed class MeshPeerMonitorRunner : IDisposable
{
    private readonly string _netdPath;
    private readonly string _controlSocket;
    private readonly string _peerNodeId;
    private readonly int _timeoutSeconds;
    private readonly Action<MetricsSnapshot> _onSnapshot;
    private readonly Action? _onFirstFrame;

    private readonly object _lock = new();
    private readonly MetricsProcessor _processor = new();
    private readonly StringBuilder _stderr = new();
    private readonly CancellationTokenSource _stopCts = new();

    private Process? _process;
    private SshErrorCode? _stopReason;
    private int? _stopTimeoutSeconds;
    private bool _hasBasic;
    private bool _firedFirstFrame;
    private DateTimeOffset _lastBasicAt = DateTimeOffset.UtcNow;

    public MeshPeerMonitorRunner(
        string netdPath,
        string controlSocket,
        string peerNodeId,
        Action<MetricsSnapshot> onSnapshot,
        Action? onFirstFrame = null,
        int timeoutSeconds = 30)
    {
        if (!MeshNodeIdValidator.IsValid(peerNodeId))
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Collection, "组网对端节点标识无效。");
        }

        if (string.IsNullOrWhiteSpace(controlSocket) || controlSocket.IndexOfAny(['\0', '\r', '\n']) >= 0)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Collection, "本地组网控制套接字路径无效。");
        }

        if (timeoutSeconds is < 5 or > 300)
        {
            throw new SshConnectionException(SshErrorCode.InvalidConfiguration, SshConnectionStage.Collection, "监控超时应为 5–300 秒。");
        }

        if (string.IsNullOrWhiteSpace(netdPath) || !File.Exists(netdPath))
        {
            throw new SshConnectionException(SshErrorCode.LocalPreparationFailed, SshConnectionStage.Collection, "找不到组网辅助组件 sshmon-netd.exe。");
        }

        _netdPath = netdPath;
        _controlSocket = controlSocket;
        _peerNodeId = peerNodeId;
        _timeoutSeconds = timeoutSeconds;
        _onSnapshot = onSnapshot;
        _onFirstFrame = onFirstFrame;
    }

    public void Cancel(SshErrorCode reason = SshErrorCode.Cancelled, int? timeoutSeconds = null)
    {
        lock (_lock)
        {
            _stopReason ??= reason;
            _stopTimeoutSeconds ??= timeoutSeconds;
        }

        try { _stopCts.Cancel(); } catch { }
        TerminateProcess();
    }

    public async Task<SshCommandResult> RunAsync(CancellationToken externalCancellation = default)
    {
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(_stopCts.Token, externalCancellation);
        CancellationToken ct = linkedCts.Token;

        var psi = new ProcessStartInfo
        {
            FileName = _netdPath,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        psi.ArgumentList.Add("stream-metrics");
        psi.ArgumentList.Add("--control-socket");
        psi.ArgumentList.Add(_controlSocket);
        psi.ArgumentList.Add("--peer");
        psi.ArgumentList.Add(_peerNodeId);
        psi.Environment["LC_ALL"] = "C";

        Process? proc = Process.Start(psi);
        if (proc is null)
        {
            throw new SshConnectionException(SshErrorCode.LocalPreparationFailed, SshConnectionStage.Collection, "无法启动 sshmon-netd.exe stream-metrics。");
        }

        lock (_lock)
        {
            _process = proc;
            _lastBasicAt = DateTimeOffset.UtcNow;
        }

        try
        {
            var stdoutTask = ReadStdoutAsync(proc.StandardOutput.BaseStream, ct);
            var stderrTask = ReadStderrAsync(proc.StandardError.BaseStream, ct);
            var watchdogTask = RunWatchdogAsync(ct);

            await proc.WaitForExitAsync(ct).ConfigureAwait(false);
            try { await _stopCts.CancelAsync().ConfigureAwait(false); } catch { }
            await Task.WhenAll(
                Task.WhenAny(stdoutTask, Task.Delay(500)),
                Task.WhenAny(stderrTask, Task.Delay(500)),
                Task.WhenAny(watchdogTask, Task.Delay(200))).ConfigureAwait(false);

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
                throw new SshConnectionException(reason.Value, SshConnectionStage.Collection, GetStderr(), timeoutSec);
            }

            if (proc.ExitCode != 0)
            {
                string errText = GetStderr();
                throw new SshConnectionException(ClassifyFailure(errText), SshConnectionStage.Collection, errText);
            }

            if (!hadBasic)
            {
                throw new SshConnectionException(SshErrorCode.InvalidMetrics, SshConnectionStage.Collection, GetStderr());
            }

            return new SshCommandResult(string.Empty, SshOutputSanitizer.Clean(GetStderr()), proc.ExitCode);
        }
        catch (OperationCanceledException)
        {
            throw new SshConnectionException(SshErrorCode.Cancelled, SshConnectionStage.Collection);
        }
        finally
        {
            TerminateProcess();
        }
    }

    private async Task ReadStdoutAsync(Stream stream, CancellationToken ct)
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

                foreach (var frame in decoder.Append(buffer.AsSpan(0, read)))
                {
                    AcceptFrame(frame);
                }
            }

            bool stopped;
            lock (_lock)
            {
                stopped = _stopReason is not null;
            }

            if (!stopped && !ct.IsCancellationRequested)
            {
                decoder.Finish();
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch
        {
            bool hadBasic;
            lock (_lock)
            {
                hadBasic = _hasBasic;
            }

            Cancel(hadBasic ? SshErrorCode.ConnectionFailed : SshErrorCode.InvalidMetrics);
        }
    }

    private void AcceptFrame(RawMetricsFrame frame)
    {
        MetricsSnapshot? snapshot;
        bool fireFirst = false;

        lock (_lock)
        {
            if (_stopReason is not null)
            {
                return;
            }

            snapshot = _processor.Process(frame, DateTimeOffset.UtcNow, slowHibernated: false);
            if (snapshot is null)
            {
                return;
            }

            if (frame.Kind == "basic")
            {
                _hasBasic = true;
                _lastBasicAt = DateTimeOffset.UtcNow;
                if (!_firedFirstFrame)
                {
                    _firedFirstFrame = true;
                    fireFirst = true;
                }
            }
        }

        _onSnapshot(snapshot);
        if (fireFirst)
        {
            _onFirstFrame?.Invoke();
        }
    }

    private async Task ReadStderrAsync(Stream stream, CancellationToken ct)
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

                lock (_stderr)
                {
                    if (_stderr.Length < 16_384)
                    {
                        _stderr.Append(Encoding.UTF8.GetString(buf, 0, read));
                    }
                }
            }
        }
        catch
        {
        }
    }

    private async Task RunWatchdogAsync(CancellationToken ct)
    {
        var policy = new TimeoutPolicy(_timeoutSeconds);
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
        try
        {
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                bool stopped;
                SshErrorCode? timeoutErr;
                int limitSec;
                lock (_lock)
                {
                    stopped = _stopReason is not null;
                    timeoutErr = policy.EvaluateStreamFailure(_hasBasic, DateTimeOffset.UtcNow - _lastBasicAt, out limitSec);
                }

                if (!stopped && timeoutErr.HasValue)
                {
                    Cancel(timeoutErr.Value, limitSec);
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private string GetStderr()
    {
        lock (_stderr)
        {
            return _stderr.ToString();
        }
    }

    private void TerminateProcess()
    {
        Process? proc;
        lock (_lock)
        {
            proc = _process;
            _process = null;
        }

        if (proc is null)
        {
            return;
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

    public static SshErrorCode ClassifyFailure(string stderr)
    {
        string lower = (stderr ?? string.Empty).ToLowerInvariant();
        if (lower.Contains("revoked") || lower.Contains("unauthorized") || lower.Contains("forbidden") || lower.Contains("policy"))
        {
            return SshErrorCode.AuthenticationFailed;
        }

        return SshErrorCode.ConnectionFailed;
    }

    public void Dispose()
    {
        Cancel(SshErrorCode.Cancelled);
        _stopCts.Dispose();
    }
}
