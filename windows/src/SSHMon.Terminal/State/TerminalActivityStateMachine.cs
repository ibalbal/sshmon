using SSHMon.Terminal.Engine;

namespace SSHMon.Terminal.State;

public enum TerminalSessionStatus
{
    Idle = 0,
    Preview = 1,
    Connecting = 2,
    Connected = 3,
    Ended = 4,
    Failed = 5
}

public enum TerminalTabActivityState
{
    Unstarted = 0,
    Connecting = 1,
    IdlePrompt = 2,
    RunningCommand = 3,
    InteractiveIdle = 4,
    InteractiveTui = 5,
    Abnormal = 6
}

public enum ForegroundContextMode
{
    ShellPrompt = 0,
    BatchCommand = 1,
    InteractiveCli = 2,
    AlternateScreen = 3
}

/// <summary>
/// Full terminal activity state machine modeling OSC 133 semantic prompts,
/// OSC 0/1/2 AI CLI spinner/idle titles (with 2.2s busy lease), OSC 9;4 progress bars
/// (with 15s watchdog timeout), DEC 2026 synchronized output, alternate screen,
/// output burst windows, sensitive-content filtering, BEL bell alerts, and
/// background task unread completion checkmarks (HasCompletedUnreadTask).
/// </summary>
public sealed class TerminalActivityStateMachine
{
    public static readonly TimeSpan BusyTitleLeaseDuration = TimeSpan.FromMilliseconds(2200);
    public static readonly TimeSpan ProgressWatchdogDuration = TimeSpan.FromSeconds(15);
    public static readonly TimeSpan MinBackgroundRunDuration = TimeSpan.FromMilliseconds(800);
    public static readonly TimeSpan BurstWindowDuration = TimeSpan.FromMilliseconds(220);
    public static readonly TimeSpan TypingEchoSuppressionWindow = TimeSpan.FromMilliseconds(420);
    public static readonly TimeSpan InteractiveQuietWindow = TimeSpan.FromMilliseconds(450);
    public static readonly TimeSpan DefaultQuietWindow = TimeSpan.FromMilliseconds(1200);
    public static readonly TimeSpan BellFlashDuration = TimeSpan.FromMilliseconds(220);

    private readonly Func<DateTimeOffset> _clock;

    private DateTimeOffset _lastOutputActivityAt;
    private DateTimeOffset _burstWindowStartAt;
    private int _burstAccumulatedBytes;
    private DateTimeOffset? _lastUserTypingAt;
    private DateTimeOffset? _lastCommandSubmittedAt;
    private DateTimeOffset? _lastInteractiveSubmitAt;
    private DateTimeOffset? _lastExplicitIdleTitleAt;
    private DateTimeOffset? _lastAlternateScreenExitAt;
    private DateTimeOffset? _runningCommandStartedAt;
    private DateTimeOffset? _busyTitleLeaseExpiresAt;
    private DateTimeOffset? _progressWatchdogExpiresAt;
    private DateTimeOffset? _bellExpiresAt;

    private bool _hasExplicitConversationTitle;
    private bool _enteredInteractiveCliSession;
    private bool _sawExplicitBusySignalDuringRun;
    private TerminalTabActivityState _lastObservedState = TerminalTabActivityState.Unstarted;

    public TerminalSessionStatus Status { get; private set; } = TerminalSessionStatus.Idle;
    public bool HasStarted { get; private set; }
    public bool IsPresented { get; private set; } = true;

    public ForegroundContextMode ForegroundMode { get; private set; } = ForegroundContextMode.ShellPrompt;
    public OscTitleActivityHint OscTitleHint { get; private set; } = OscTitleActivityHint.None;
    public bool OscProgressBusy { get; private set; }
    public TerminalProgressReport ProgressReport { get; private set; } = new(ProgressReportState.Remove, 0);
    public bool IsStreamingOutput { get; private set; }
    public bool InAlternateScreen { get; private set; }
    public string ActiveCommand { get; private set; } = string.Empty;

    public bool HasUnreadOutput { get; private set; }
    public bool HasCompletedUnreadTask { get; private set; }
    public bool BellActive { get; private set; }

    public TerminalTabActivityState ActivityState => ResolveActivityState();

    public TimeSpan QuietWindowDuration =>
        ForegroundMode == ForegroundContextMode.InteractiveCli ? InteractiveQuietWindow : DefaultQuietWindow;

    public event EventHandler? StateChanged;
    public event EventHandler? BellTriggered;
    public event EventHandler? UnreadCompletionRaised;

    public TerminalActivityStateMachine(Func<DateTimeOffset>? clock = null)
    {
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        var now = _clock();
        _lastOutputActivityAt = now;
        _burstWindowStartAt = now;
    }

    public TerminalTabActivityState ResolveActivityState()
    {
        switch (Status)
        {
            case TerminalSessionStatus.Idle:
                return TerminalTabActivityState.Unstarted;
            case TerminalSessionStatus.Connecting:
                return TerminalTabActivityState.Connecting;
            case TerminalSessionStatus.Failed:
                return TerminalTabActivityState.Abnormal;
            case TerminalSessionStatus.Ended:
                return HasStarted ? TerminalTabActivityState.Abnormal : TerminalTabActivityState.Unstarted;
            case TerminalSessionStatus.Preview:
            case TerminalSessionStatus.Connected:
                if (InAlternateScreen || ForegroundMode == ForegroundContextMode.AlternateScreen)
                {
                    return TerminalTabActivityState.InteractiveTui;
                }
                return ForegroundMode switch
                {
                    ForegroundContextMode.AlternateScreen => TerminalTabActivityState.InteractiveTui,
                    ForegroundContextMode.InteractiveCli =>
                        (OscTitleHint == OscTitleActivityHint.Busy || OscProgressBusy || IsStreamingOutput)
                            ? TerminalTabActivityState.RunningCommand
                            : TerminalTabActivityState.InteractiveIdle,
                    ForegroundContextMode.BatchCommand => TerminalTabActivityState.RunningCommand,
                    _ => (OscProgressBusy || IsStreamingOutput)
                        ? TerminalTabActivityState.RunningCommand
                        : TerminalTabActivityState.IdlePrompt
                };
            default:
                return TerminalTabActivityState.Unstarted;
        }
    }

    public void SetStatus(TerminalSessionStatus status, bool? hasStarted = null)
    {
        Status = status;
        if (hasStarted.HasValue)
        {
            HasStarted = hasStarted.Value;
        }
        else if (status is TerminalSessionStatus.Connecting or TerminalSessionStatus.Connected or TerminalSessionStatus.Preview)
        {
            HasStarted = true;
        }
        ReconcileTransition();
    }

    public void SetPresented(bool isPresented)
    {
        IsPresented = isPresented;
        if (isPresented)
        {
            MarkRead();
        }
    }

    public void MarkRead()
    {
        bool changed = HasUnreadOutput || HasCompletedUnreadTask;
        HasUnreadOutput = false;
        HasCompletedUnreadTask = false;
        if (changed)
        {
            StateChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public void ResetForLifecycle()
    {
        _hasExplicitConversationTitle = false;
        _enteredInteractiveCliSession = false;
        IsStreamingOutput = false;
        InAlternateScreen = false;
        ForegroundMode = ForegroundContextMode.ShellPrompt;
        OscTitleHint = OscTitleActivityHint.None;
        OscProgressBusy = false;
        ProgressReport = new(ProgressReportState.Remove, 0);
        ActiveCommand = string.Empty;
        HasUnreadOutput = false;
        HasCompletedUnreadTask = false;
        BellActive = false;
        _lastCommandSubmittedAt = null;
        _lastInteractiveSubmitAt = null;
        _lastExplicitIdleTitleAt = null;
        _lastAlternateScreenExitAt = null;
        _runningCommandStartedAt = null;
        _busyTitleLeaseExpiresAt = null;
        _progressWatchdogExpiresAt = null;
        _bellExpiresAt = null;
        _sawExplicitBusySignalDuringRun = false;
        ReconcileTransition();
    }

    public void ResetToShellPrompt()
    {
        _lastCommandSubmittedAt = null;
        _hasExplicitConversationTitle = false;
        _enteredInteractiveCliSession = false;
        OscTitleHint = OscTitleActivityHint.None;
        OscProgressBusy = false;
        ProgressReport = new(ProgressReportState.Remove, 0);
        _busyTitleLeaseExpiresAt = null;
        _progressWatchdogExpiresAt = null;
        ForegroundMode = ForegroundContextMode.ShellPrompt;
        IsStreamingOutput = false;
        ActiveCommand = string.Empty;
        ReconcileTransition();
    }

    public void HandleOsc133(string payload)
    {
        if (string.IsNullOrWhiteSpace(payload) || InAlternateScreen)
        {
            return;
        }

        char kind = char.ToUpperInvariant(payload.Trim()[0]);
        switch (kind)
        {
            case 'A':
            case 'B':
            case 'D':
                ResetToShellPrompt();
                break;

            case 'C':
                if (ForegroundMode == ForegroundContextMode.ShellPrompt)
                {
                    ForegroundMode = ForegroundContextMode.BatchCommand;
                    ReconcileTransition();
                }
                break;
        }
    }

    public void HandleOsc9Progress(TerminalProgressReport report)
    {
        ProgressReport = report;
        var now = _clock();

        switch (report.State)
        {
            case ProgressReportState.Set:
            case ProgressReportState.Indeterminate:
                OscProgressBusy = true;
                _sawExplicitBusySignalDuringRun = true;
                _progressWatchdogExpiresAt = now + ProgressWatchdogDuration;
                ReconcileTransition();
                break;

            case ProgressReportState.Remove:
            case ProgressReportState.Pause:
            case ProgressReportState.Error:
                bool wasBusy = OscProgressBusy;
                OscProgressBusy = false;
                _progressWatchdogExpiresAt = null;
                ReconcileTransition(explicitIdleAfterBusy: wasBusy && report.State == ProgressReportState.Remove);
                break;
        }
    }

    public void HandleOscTitle(int oscCode, string rawTitle, bool hasKittyFlags = false, string? currentDirBasename = null)
    {
        string cleaned = TerminalTitleResolver.SanitizeControlAndAnsi(rawTitle);
        if (string.IsNullOrEmpty(cleaned))
        {
            if (oscCode != 1 && !InAlternateScreen && !hasKittyFlags)
            {
                ResetToShellPrompt();
            }
            return;
        }

        // Security: Never expose sensitive words (passwords, tokens, API keys, OTP) into tab titles.
        if (TerminalTitleResolver.ContainsSensitiveContent(cleaned))
        {
            return;
        }

        string body = TerminalTitleResolver.StripUserAtHostPrefix(cleaned);
        if (string.IsNullOrEmpty(body))
        {
            return;
        }

        if (TerminalTitleResolver.IsIdleShellName(body))
        {
            if (oscCode != 1 && !InAlternateScreen && !hasKittyFlags)
            {
                ResetToShellPrompt();
            }
            return;
        }

        var aiHint = TerminalTitleResolver.ClassifyAiOscTitle(body);
        bool isPath = body.StartsWith('~') || body.StartsWith('/') || body.StartsWith("..", StringComparison.Ordinal) ||
                      body.StartsWith('…') || TerminalTitleResolver.IsWindowsDrivePath(body);

        if (oscCode == 1 && isPath)
        {
            return;
        }

        if (aiHint == OscTitleActivityHint.None && isPath)
        {
            var split = TerminalTitleResolver.SplitCompositePathAndCommand(body);
            if (split.HasValue && !string.IsNullOrEmpty(split.Value.CmdPart))
            {
                string cmdPart = split.Value.CmdPart;
                bool cmdIsPath = cmdPart.StartsWith('~') || cmdPart.StartsWith('/') || cmdPart.StartsWith("..", StringComparison.Ordinal);
                if (!TerminalTitleResolver.IsIdleShellName(cmdPart) && !cmdIsPath)
                {
                    body = cmdPart;
                    aiHint = TerminalTitleResolver.ClassifyAiOscTitle(body);
                }
                else
                {
                    if (!InAlternateScreen && !hasKittyFlags)
                    {
                        ResetToShellPrompt();
                    }
                    return;
                }
            }
            else if (!body.Contains(" -", StringComparison.Ordinal))
            {
                if (!InAlternateScreen && !hasKittyFlags)
                {
                    ResetToShellPrompt();
                }
                return;
            }
        }

        var now = _clock();
        switch (aiHint)
        {
            case OscTitleActivityHint.Idle:
            {
                bool hadBusySignal = OscTitleHint == OscTitleActivityHint.Busy || OscProgressBusy || _sawExplicitBusySignalDuringRun;
                _busyTitleLeaseExpiresAt = null;
                IsStreamingOutput = false;
                if (!InAlternateScreen)
                {
                    ForegroundMode = ForegroundContextMode.InteractiveCli;
                }
                OscTitleHint = OscTitleActivityHint.Idle;
                _lastExplicitIdleTitleAt = now;
                ApplyInteractiveCliTitleCandidate(TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body), currentDirBasename);
                ReconcileTransition(explicitIdleAfterBusy: hadBusySignal);
                return;
            }

            case OscTitleActivityHint.Busy:
            {
                if (!InAlternateScreen)
                {
                    ForegroundMode = ForegroundContextMode.InteractiveCli;
                }
                OscTitleHint = OscTitleActivityHint.Busy;
                _sawExplicitBusySignalDuringRun = true;
                _busyTitleLeaseExpiresAt = now + BusyTitleLeaseDuration;
                ApplyInteractiveCliTitleCandidate(TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body), currentDirBasename);
                ReconcileTransition();
                return;
            }
        }

        string rawBeforeStrip = body;
        body = TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body);
        if (string.IsNullOrEmpty(body) || TerminalTitleResolver.ContainsSensitiveContent(body))
        {
            return;
        }

        bool isDirBasename = !string.IsNullOrEmpty(currentDirBasename) &&
                             body.Equals(currentDirBasename, StringComparison.OrdinalIgnoreCase);

        bool isInteractiveContext = ForegroundMode == ForegroundContextMode.InteractiveCli
            || _enteredInteractiveCliSession
            || TerminalTitleResolver.IsInteractiveCliCommand(body)
            || TerminalTitleResolver.IsKnownAiCliTitle(rawBeforeStrip);

        if (isInteractiveContext)
        {
            if (!InAlternateScreen && ForegroundMode is ForegroundContextMode.ShellPrompt or ForegroundContextMode.BatchCommand)
            {
                ForegroundMode = ForegroundContextMode.InteractiveCli;
            }
            ApplyInteractiveCliTitleCandidate(body, currentDirBasename);
        }
        else
        {
            if (isDirBasename || TerminalTitleResolver.IsRuntimeOrVersionNoise(body))
            {
                return;
            }
            ActiveCommand = TerminalTitleResolver.Truncate(body, TerminalTitleResolver.MaxActiveCommandLength);
        }

        ReconcileTransition();
    }

    public void HandleSynchronizedOutputChanged(bool active)
    {
        if (!active || InAlternateScreen)
        {
            return;
        }

        if (ForegroundMode is ForegroundContextMode.BatchCommand or ForegroundContextMode.ShellPrompt)
        {
            ForegroundMode = ForegroundContextMode.InteractiveCli;
            _enteredInteractiveCliSession = true;
            ReconcileTransition();
        }
    }

    public void HandleAlternateScreenChanged(bool inAlternateScreen, bool hasKittyFlags = false)
    {
        if (InAlternateScreen == inAlternateScreen)
        {
            return;
        }

        InAlternateScreen = inAlternateScreen;
        if (inAlternateScreen)
        {
            ForegroundMode = ForegroundContextMode.AlternateScreen;
            IsStreamingOutput = false;
        }
        else
        {
            _lastAlternateScreenExitAt = _clock();
            _lastCommandSubmittedAt = null;
            _busyTitleLeaseExpiresAt = null;
            OscTitleHint = OscTitleActivityHint.None;
            _hasExplicitConversationTitle = false;
            _enteredInteractiveCliSession = hasKittyFlags;
            IsStreamingOutput = false;
            ActiveCommand = string.Empty;
            ForegroundMode = hasKittyFlags ? ForegroundContextMode.InteractiveCli : ForegroundContextMode.ShellPrompt;
        }

        ReconcileTransition();
    }

    public void HandleUserKeystroke()
    {
        _lastUserTypingAt = _clock();
    }

    public void HandleInterrupt()
    {
        if (InAlternateScreen)
        {
            return;
        }

        if (ForegroundMode == ForegroundContextMode.InteractiveCli)
        {
            _busyTitleLeaseExpiresAt = null;
            if (OscTitleHint == OscTitleActivityHint.Busy)
            {
                OscTitleHint = OscTitleActivityHint.Idle;
            }
            OscProgressBusy = false;
            _progressWatchdogExpiresAt = null;
            IsStreamingOutput = false;
            ReconcileTransition();
        }
        else
        {
            ResetToShellPrompt();
        }
    }

    public void HandleBell()
    {
        if (!IsPresented && HasStarted)
        {
            HasUnreadOutput = true;
        }
        BellActive = true;
        _bellExpiresAt = _clock() + BellFlashDuration;
        BellTriggered?.Invoke(this, EventArgs.Empty);
        StateChanged?.Invoke(this, EventArgs.Empty);
    }

    public void HandleCommandSubmitted(string echoedRow)
    {
        var now = _clock();
        bool isInteractive = (ForegroundMode == ForegroundContextMode.InteractiveCli && !InAlternateScreen)
            || (InAlternateScreen && (_enteredInteractiveCliSession || OscTitleHint != OscTitleActivityHint.None));

        if (isInteractive)
        {
            _lastInteractiveSubmitAt = now;
            _lastCommandSubmittedAt = now;
            _lastExplicitIdleTitleAt = null;

            var (topic, isReset) = TerminalTitleResolver.ExtractInteractiveCliPromptTopic(echoedRow);
            if (isReset)
            {
                _enteredInteractiveCliSession = true;
                _hasExplicitConversationTitle = false;
                ActiveCommand = string.Empty;
            }
            else if (!_hasExplicitConversationTitle && !string.IsNullOrEmpty(topic))
            {
                bool shouldAdopt = string.IsNullOrEmpty(ActiveCommand)
                    || TerminalTitleResolver.IsGenericInteractiveCliTitle(ActiveCommand)
                    || (ActiveCommand.Length <= 4 && topic.Length > ActiveCommand.Length);
                if (shouldAdopt)
                {
                    ActiveCommand = topic;
                }
            }

            ReconcileTransition();
            return;
        }

        string? summary = TerminalTitleResolver.ExtractCommandSummary(echoedRow);
        if (string.IsNullOrEmpty(summary))
        {
            if (!InAlternateScreen)
            {
                _hasExplicitConversationTitle = false;
                _enteredInteractiveCliSession = false;
                ActiveCommand = string.Empty;
                ForegroundMode = ForegroundContextMode.ShellPrompt;
                ReconcileTransition();
            }
            return;
        }

        _lastCommandSubmittedAt = now;
        _hasExplicitConversationTitle = false;
        ActiveCommand = summary;

        if (!InAlternateScreen)
        {
            string rawCmd = TerminalTitleResolver.ExtractCommandAfterPrompt(echoedRow) ?? summary;
            if (TerminalTitleResolver.IsInteractiveCliCommand(rawCmd))
            {
                _enteredInteractiveCliSession = true;
                ForegroundMode = ForegroundContextMode.InteractiveCli;
                _lastInteractiveSubmitAt = now;
            }
            else
            {
                _enteredInteractiveCliSession = false;
                ForegroundMode = ForegroundContextMode.BatchCommand;
            }
            ReconcileTransition();
        }
    }

    public void HandleOutputBytes(int byteCount, bool hasKittyFlags = false)
    {
        if (byteCount <= 0)
        {
            return;
        }

        var now = _clock();
        if (!IsPresented && HasStarted)
        {
            HasUnreadOutput = true;
        }

        bool modeChangedBeforeEchoCheck = false;
        if (!InAlternateScreen && hasKittyFlags)
        {
            _enteredInteractiveCliSession = true;
            if (ForegroundMode != ForegroundContextMode.InteractiveCli)
            {
                ForegroundMode = ForegroundContextMode.InteractiveCli;
                modeChangedBeforeEchoCheck = true;
            }
        }

        // Suppress keystroke echo from falsely marking streaming busy
        if (_lastUserTypingAt.HasValue && now - _lastUserTypingAt.Value <= TypingEchoSuppressionWindow)
        {
            bool justSubmitted = _lastInteractiveSubmitAt.HasValue && now - _lastInteractiveSubmitAt.Value <= TimeSpan.FromMilliseconds(600);
            int echoCap = (ForegroundMode == ForegroundContextMode.InteractiveCli && !justSubmitted) ? 6144 : 2048;
            if (byteCount < echoCap)
            {
                if (modeChangedBeforeEchoCheck)
                {
                    ReconcileTransition();
                }
                return;
            }
        }

        if (now - _burstWindowStartAt > BurstWindowDuration)
        {
            _burstWindowStartAt = now;
            _burstAccumulatedBytes = byteCount;
        }
        else
        {
            _burstAccumulatedBytes += byteCount;
        }

        _lastOutputActivityAt = now;

        bool shouldMarkStreaming;
        if (InAlternateScreen)
        {
            shouldMarkStreaming = false;
        }
        else
        {
            switch (ForegroundMode)
            {
                case ForegroundContextMode.AlternateScreen:
                    shouldMarkStreaming = false;
                    break;
                case ForegroundContextMode.BatchCommand:
                    shouldMarkStreaming = true;
                    break;
                case ForegroundContextMode.InteractiveCli:
                {
                    bool justSetExplicitIdle = _lastExplicitIdleTitleAt.HasValue && now - _lastExplicitIdleTitleAt.Value < TimeSpan.FromMilliseconds(25);
                    if (justSetExplicitIdle)
                    {
                        shouldMarkStreaming = false;
                    }
                    else
                    {
                        bool submittedRecently = _lastInteractiveSubmitAt.HasValue && now - _lastInteractiveSubmitAt.Value <= TimeSpan.FromSeconds(2);
                        shouldMarkStreaming = _burstAccumulatedBytes >= 512 || (submittedRecently && _burstAccumulatedBytes >= 64);
                    }
                    break;
                }
                default: // ShellPrompt
                {
                    bool justExitedAlt = _lastAlternateScreenExitAt.HasValue && now - _lastAlternateScreenExitAt.Value < TimeSpan.FromMilliseconds(80);
                    shouldMarkStreaming = !justExitedAlt && _burstAccumulatedBytes >= 512;
                    break;
                }
            }
        }

        bool streamingActivated = false;
        if (shouldMarkStreaming && !IsStreamingOutput)
        {
            IsStreamingOutput = true;
            streamingActivated = true;
        }

        if (modeChangedBeforeEchoCheck || streamingActivated)
        {
            ReconcileTransition();
        }
    }

    /// <summary>
    /// Evaluates time-based expirations (2.2s AI busy lease, 15s OSC 9;4 progress watchdog,
    /// output stream quiet window, bell flash timeout). Call periodically (~100ms) or in tests after advancing clock.
    /// </summary>
    public void CheckTimers(bool looksLikeIdlePrompt = false, bool hasActiveTuiModes = false)
    {
        var now = _clock();
        bool needReconcile = false;

        if (BellActive && _bellExpiresAt.HasValue && now >= _bellExpiresAt.Value)
        {
            BellActive = false;
            _bellExpiresAt = null;
            StateChanged?.Invoke(this, EventArgs.Empty);
        }

        if (_busyTitleLeaseExpiresAt.HasValue && now >= _busyTitleLeaseExpiresAt.Value)
        {
            _busyTitleLeaseExpiresAt = null;
            if (OscTitleHint == OscTitleActivityHint.Busy)
            {
                OscTitleHint = OscTitleActivityHint.None;
                needReconcile = true;
            }
        }

        if (_progressWatchdogExpiresAt.HasValue && now >= _progressWatchdogExpiresAt.Value)
        {
            _progressWatchdogExpiresAt = null;
            if (OscProgressBusy)
            {
                OscProgressBusy = false;
                ProgressReport = new(ProgressReportState.Remove, 0);
                needReconcile = true;
            }
        }

        if (IsStreamingOutput && now - _lastOutputActivityAt >= QuietWindowDuration)
        {
            IsStreamingOutput = false;
            if (!InAlternateScreen && !hasActiveTuiModes && OscTitleHint == OscTitleActivityHint.None && looksLikeIdlePrompt)
            {
                if (ForegroundMode != ForegroundContextMode.InteractiveCli)
                {
                    ForegroundMode = ForegroundContextMode.ShellPrompt;
                    ActiveCommand = string.Empty;
                    _hasExplicitConversationTitle = false;
                    _enteredInteractiveCliSession = false;
                }
            }
            needReconcile = true;
        }

        if (needReconcile)
        {
            ReconcileTransition();
        }
    }

    private void ApplyInteractiveCliTitleCandidate(string stripped, string? currentDirBasename)
    {
        string trimmed = stripped.Trim();
        if (string.IsNullOrEmpty(trimmed) || TerminalTitleResolver.ContainsSensitiveContent(trimmed))
        {
            return;
        }

        _enteredInteractiveCliSession = true;
        if (!string.IsNullOrEmpty(currentDirBasename) && trimmed.Equals(currentDirBasename, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        if (TerminalTitleResolver.IsRuntimeOrVersionNoise(trimmed))
        {
            return;
        }

        string compact = TerminalTitleResolver.Truncate(trimmed, TerminalTitleResolver.MaxActiveCommandLength);
        if (!TerminalTitleResolver.IsGenericInteractiveCliTitle(trimmed))
        {
            _hasExplicitConversationTitle = true;
            ActiveCommand = compact;
        }
        else if (!_hasExplicitConversationTitle &&
                 (string.IsNullOrEmpty(ActiveCommand) || TerminalTitleResolver.IsGenericInteractiveCliTitle(ActiveCommand)))
        {
            ActiveCommand = compact;
        }
    }

    private void ReconcileTransition(bool explicitIdleAfterBusy = false)
    {
        var now = _clock();
        var current = ResolveActivityState();
        bool raisedCompletion = false;

        if (current == TerminalTabActivityState.RunningCommand)
        {
            if (_lastObservedState != TerminalTabActivityState.RunningCommand)
            {
                _runningCommandStartedAt = now;
            }
            if (OscTitleHint == OscTitleActivityHint.Busy || OscProgressBusy)
            {
                _sawExplicitBusySignalDuringRun = true;
            }
        }
        else
        {
            if (_lastObservedState == TerminalTabActivityState.RunningCommand &&
                (current is TerminalTabActivityState.InteractiveIdle or TerminalTabActivityState.IdlePrompt))
            {
                bool ranLongEnough = _runningCommandStartedAt.HasValue &&
                                     (now - _runningCommandStartedAt.Value >= MinBackgroundRunDuration);
                bool completedAfterExplicitBusy = explicitIdleAfterBusy ||
                                                  (_sawExplicitBusySignalDuringRun && OscTitleHint == OscTitleActivityHint.Idle);

                if (!IsPresented && (ranLongEnough || completedAfterExplicitBusy))
                {
                    HasCompletedUnreadTask = true;
                    raisedCompletion = true;
                }
            }

            _runningCommandStartedAt = null;
            _sawExplicitBusySignalDuringRun = false;
        }

        _lastObservedState = current;
        StateChanged?.Invoke(this, EventArgs.Empty);
        if (raisedCompletion)
        {
            UnreadCompletionRaised?.Invoke(this, EventArgs.Empty);
        }
    }
}
