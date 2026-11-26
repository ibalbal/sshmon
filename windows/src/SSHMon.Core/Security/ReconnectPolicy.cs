using SSHMon.Core.Ssh;

namespace SSHMon.Core.Security;

/// <summary>
/// Per-host timeout policy matching macOS <c>SSHTimeoutPolicy</c>.
/// Handshake and first sample respect configured timeout; running stream keeps at least 20s grace.
/// </summary>
public readonly record struct TimeoutPolicy
{
    public int Seconds { get; }

    public TimeoutPolicy(int seconds)
    {
        Seconds = Math.Clamp(seconds, 5, 300);
    }

    public TimeSpan AuthenticationDeadline => TimeSpan.FromSeconds(Math.Max(120, Seconds * 2));

    public SshErrorCode? EvaluateStreamFailure(bool hasSample, TimeSpan idleFor, out int limitSeconds)
    {
        limitSeconds = hasSample ? Math.Max(20, Seconds) : Seconds;
        if (idleFor.TotalSeconds <= limitSeconds)
        {
            return null;
        }

        return hasSample ? SshErrorCode.SampleStreamTimedOut : SshErrorCode.FirstSampleTimedOut;
    }
}

/// <summary>
/// Exponential backoff reconnect policy capped at 60s with ±20% jitter and 30s stability reset.
/// Authentication, host key, and configuration failures are strictly non-retryable.
/// 100% parity with macOS <c>ReconnectPolicy</c>.
/// </summary>
public sealed class ReconnectPolicy
{
    public const double StabilityResetSeconds = 30.0;

    private readonly Func<double, double, double> _jitterProvider;

    public int Attempts { get; private set; }
    public bool Desired { get; private set; }
    public bool Suspended { get; private set; }
    public bool V2Enabled { get; }
    public DateTimeOffset? ConnectedSince { get; private set; }

    public ReconnectPolicy(
        bool v2Enabled = true,
        Func<double, double, double>? jitterProvider = null)
    {
        V2Enabled = v2Enabled;
        _jitterProvider = jitterProvider ?? ((min, max) => min + Random.Shared.NextDouble() * (max - min));
    }

    public void StartManually()
    {
        Desired = true;
        Suspended = false;
        Attempts = 0;
    }

    public void StopManually()
    {
        Desired = false;
        Suspended = false;
        Attempts = 0;
        ConnectedSince = null;
    }

    public void Suspend() => Suspended = true;

    public void Resume() => Suspended = false;

    public TimeSpan? ResumeAfterNetworkOrWake()
    {
        Suspended = false;
        if (!Desired)
        {
            return null;
        }

        Attempts = 0;
        if (!V2Enabled)
        {
            return TimeSpan.Zero;
        }

        double factor = Math.Clamp(_jitterProvider(0.8, 1.2), 0.8, 1.2);
        return TimeSpan.FromSeconds(Math.Clamp(1.5 * factor, 1.0, 2.0));
    }

    public void MarkConnected(DateTimeOffset? now = null)
    {
        ConnectedSince = now ?? DateTimeOffset.UtcNow;
    }

    public void CheckStabilityReset(DateTimeOffset? now = null)
    {
        if (ConnectedSince.HasValue
            && ((now ?? DateTimeOffset.UtcNow) - ConnectedSince.Value).TotalSeconds >= StabilityResetSeconds)
        {
            Attempts = 0;
        }
    }

    public void ResetBackoff() => Attempts = 0;

    public void StableConnection() => Attempts = 0;

    public static bool IsRetryable(SshErrorCode error, bool v2Enabled = true) => error switch
    {
        SshErrorCode.ConnectionFailed
            or SshErrorCode.TimedOut
            or SshErrorCode.FirstSampleTimedOut
            or SshErrorCode.SampleStreamTimedOut => true,
        SshErrorCode.OutputLimitExceeded
            or SshErrorCode.IpcFailure
            or SshErrorCode.AlreadyRunning => v2Enabled,
        SshErrorCode.AuthenticationFailed
            or SshErrorCode.AuthenticationRequired
            or SshErrorCode.HostKeyChanged
            or SshErrorCode.HostTrustFailed
            or SshErrorCode.InvalidConfiguration
            or SshErrorCode.Cancelled
            or SshErrorCode.InvalidMetrics
            or SshErrorCode.HelperUnavailable
            or SshErrorCode.IpcPermissionDenied
            or SshErrorCode.LocalStorageFull
            or SshErrorCode.LocalPreparationFailed => false,
        _ => false
    };

    public TimeSpan? NextDelay(SshErrorCode error, DateTimeOffset? now = null)
    {
        CheckStabilityReset(now);
        ConnectedSince = null;

        if (!Desired || Suspended)
        {
            return null;
        }

        if (!IsRetryable(error, V2Enabled))
        {
            Desired = false;
            return null;
        }

        if (!V2Enabled)
        {
            if (Attempts >= 5)
            {
                Desired = false;
                return null;
            }

            double legacyDelay = Math.Pow(2.0, Attempts);
            Attempts++;
            return TimeSpan.FromSeconds(legacyDelay);
        }

        int exponent = Math.Min(Attempts, 6);
        double baseDelay = Math.Min(60.0, Math.Pow(2.0, exponent));
        double factor = Math.Clamp(_jitterProvider(0.8, 1.2), 0.8, 1.2);
        Attempts++;
        return TimeSpan.FromSeconds(baseDelay * factor);
    }
}
