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
/// Thread-safe: all state mutations are synchronized under an internal lock and events
/// are always dispatched outside the lock.
/// </summary>
public sealed class TerminalActivityStateMachine
{
    private readonly record struct PendingEvents(bool StateChanged, bool BellTriggered, bool UnreadCompletion);

    public static readonly TimeSpan BusyTitleLeaseDuration = TimeSpan.FromMilliseconds(2200);
    public static readonly TimeSpan ProgressWatchdogDuration = TimeSpan.FromSeconds(15);
    public static readonly TimeSpan MinBackgroundRunDuration = TimeSpan.FromMilliseconds(800);
    public static readonly TimeSpan BurstWindowDuration = TimeSpan.FromMilliseconds(220);
    public static readonly TimeSpan TypingEchoSuppressionWindow = TimeSpan.FromMilliseconds(420);
    public static readonly TimeSpan InteractiveQuietWindow = TimeSpan.FromMilliseconds(450);
    public static readonly TimeSpan DefaultQuietWindow = TimeSpan.FromMilliseconds(1200);
    public static readonly TimeSpan BellFlashDuration = TimeSpan.FromMilliseconds(220);

    private readonly object _lock = new();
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

    private TerminalSessionStatus _status = TerminalSessionStatus.Idle;
    private bool _hasStarted;
    private bool _isPresented = true;

    private ForegroundContextMode _foregroundMode = ForegroundContextMode.ShellPrompt;
    private OscTitleActivityHint _oscTitleHint = OscTitleActivityHint.None;
    private bool _oscProgressBusy;
    private TerminalProgressReport _progressReport = new(ProgressReportState.Remove, 0);
    private bool _isStreamingOutput;
    private bool _inAlternateScreen;
    private string _activeCommand = string.Empty;

    private bool _hasUnreadOutput;
    private bool _hasCompletedUnreadTask;
    private bool _bellActive;

    public TerminalSessionStatus Status { get { lock (_lock) { return _status; } } }
    public bool HasStarted { get { lock (_lock) { return _hasStarted; } } }
    public bool IsPresented { get { lock (_lock) { return _isPresented; } } }

    public ForegroundContextMode ForegroundMode { get { lock (_lock) { return _foregroundMode; } } }
    public OscTitleActivityHint OscTitleHint { get { lock (_lock) { return _oscTitleHint; } } }
    public bool OscProgressBusy { get { lock (_lock) { return _oscProgressBusy; } } }
    public TerminalProgressReport ProgressReport { get { lock (_lock) { return _progressReport; } } }
    public bool IsStreamingOutput { get { lock (_lock) { return _isStreamingOutput; } } }
    public bool InAlternateScreen { get { lock (_lock) { return _inAlternateScreen; } } }
    public string ActiveCommand { get { lock (_lock) { return _activeCommand; } } }

    public bool HasUnreadOutput { get { lock (_lock) { return _hasUnreadOutput; } } }
    public bool HasCompletedUnreadTask { get { lock (_lock) { return _hasCompletedUnreadTask; } } }
    public bool BellActive { get { lock (_lock) { return _bellActive; } } }

    public TerminalTabActivityState ActivityState => ResolveActivityState();

    public TimeSpan QuietWindowDuration
    {
        get
        {
            lock (_lock)
            {
                return QuietWindowDurationLocked;
            }
        }
    }

    private TimeSpan QuietWindowDurationLocked =>
        _foregroundMode == ForegroundContextMode.InteractiveCli ? InteractiveQuietWindow : DefaultQuietWindow;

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
        lock (_lock)
        {
            return ResolveActivityStateLocked();
        }
    }

    private TerminalTabActivityState ResolveActivityStateLocked()
    {
        switch (_status)
        {
            case TerminalSessionStatus.Idle:
                return TerminalTabActivityState.Unstarted;
            case TerminalSessionStatus.Connecting:
                return TerminalTabActivityState.Connecting;
            case TerminalSessionStatus.Failed:
                return TerminalTabActivityState.Abnormal;
            case TerminalSessionStatus.Ended:
                return _hasStarted ? TerminalTabActivityState.Abnormal : TerminalTabActivityState.Unstarted;
            case TerminalSessionStatus.Preview:
            case TerminalSessionStatus.Connected:
                if (_inAlternateScreen || _foregroundMode == ForegroundContextMode.AlternateScreen)
                {
                    return TerminalTabActivityState.InteractiveTui;
                }
                return _foregroundMode switch
                {
                    ForegroundContextMode.AlternateScreen => TerminalTabActivityState.InteractiveTui,
                    ForegroundContextMode.InteractiveCli =>
                        (_oscTitleHint == OscTitleActivityHint.Busy || _oscProgressBusy || _isStreamingOutput)
                            ? TerminalTabActivityState.RunningCommand
                            : TerminalTabActivityState.InteractiveIdle,
                    ForegroundContextMode.BatchCommand => TerminalTabActivityState.RunningCommand,
                    _ => (_oscProgressBusy || _isStreamingOutput)
                        ? TerminalTabActivityState.RunningCommand
                        : TerminalTabActivityState.IdlePrompt
                };
            default:
                return TerminalTabActivityState.Unstarted;
        }
    }

    public void SetStatus(TerminalSessionStatus status, bool? hasStarted = null)
    {
        PendingEvents events;
        lock (_lock)
        {
            _status = status;
            if (hasStarted.HasValue)
            {
                _hasStarted = hasStarted.Value;
            }
            else if (status is TerminalSessionStatus.Connecting or TerminalSessionStatus.Connected or TerminalSessionStatus.Preview)
            {
                _hasStarted = true;
            }
            events = ReconcileTransitionLocked();
        }
        RaiseEvents(events);
    }

    public void SetPresented(bool isPresented)
    {
        bool raiseStateChanged = false;
        lock (_lock)
        {
            _isPresented = isPresented;
            if (isPresented)
            {
                raiseStateChanged = _hasUnreadOutput || _hasCompletedUnreadTask;
                _hasUnreadOutput = false;
                _hasCompletedUnreadTask = false;
            }
        }
        if (raiseStateChanged)
        {
            StateChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public void MarkRead()
    {
        bool changed;
        lock (_lock)
        {
            changed = _hasUnreadOutput || _hasCompletedUnreadTask;
            _hasUnreadOutput = false;
            _hasCompletedUnreadTask = false;
        }
        if (changed)
        {
            StateChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public void ResetForLifecycle()
    {
        PendingEvents events;
        lock (_lock)
        {
            _hasExplicitConversationTitle = false;
            _enteredInteractiveCliSession = false;
            _isStreamingOutput = false;
            _inAlternateScreen = false;
            _foregroundMode = ForegroundContextMode.ShellPrompt;
            _oscTitleHint = OscTitleActivityHint.None;
            _oscProgressBusy = false;
            _progressReport = new(ProgressReportState.Remove, 0);
            _activeCommand = string.Empty;
            _hasUnreadOutput = false;
            _hasCompletedUnreadTask = false;
            _bellActive = false;
            _lastCommandSubmittedAt = null;
            _lastInteractiveSubmitAt = null;
            _lastExplicitIdleTitleAt = null;
            _lastAlternateScreenExitAt = null;
            _runningCommandStartedAt = null;
            _busyTitleLeaseExpiresAt = null;
            _progressWatchdogExpiresAt = null;
            _bellExpiresAt = null;
            _sawExplicitBusySignalDuringRun = false;
            events = ReconcileTransitionLocked();
        }
        RaiseEvents(events);
    }

    public void ResetToShellPrompt()
    {
        PendingEvents events;
        lock (_lock)
        {
            events = ResetToShellPromptLocked();
        }
        RaiseEvents(events);
    }

    private PendingEvents ResetToShellPromptLocked()
    {
        _lastCommandSubmittedAt = null;
        _hasExplicitConversationTitle = false;
        _enteredInteractiveCliSession = false;
        _oscTitleHint = OscTitleActivityHint.None;
        _oscProgressBusy = false;
        _progressReport = new(ProgressReportState.Remove, 0);
        _busyTitleLeaseExpiresAt = null;
        _progressWatchdogExpiresAt = null;
        _foregroundMode = ForegroundContextMode.ShellPrompt;
        _isStreamingOutput = false;
        _activeCommand = string.Empty;
        return ReconcileTransitionLocked();
    }

    public void HandleOsc133(string payload)
    {
        if (string.IsNullOrWhiteSpace(payload))
        {
            return;
        }

        PendingEvents events = default;
        lock (_lock)
        {
            if (_inAlternateScreen)
            {
                return;
            }

            char kind = char.ToUpperInvariant(payload.Trim()[0]);
            switch (kind)
            {
                case 'A':
                case 'B':
                case 'D':
                    events = ResetToShellPromptLocked();
                    break;

                case 'C':
                    if (_foregroundMode == ForegroundContextMode.ShellPrompt)
                    {
                        _foregroundMode = ForegroundContextMode.BatchCommand;
                        events = ReconcileTransitionLocked();
                    }
                    break;
            }
        }
        RaiseEvents(events);
    }

    public void HandleOsc9Progress(TerminalProgressReport report)
    {
        PendingEvents events = default;
        lock (_lock)
        {
            _progressReport = report;
            var now = _clock();

            switch (report.State)
            {
                case ProgressReportState.Set:
                case ProgressReportState.Indeterminate:
                    _oscProgressBusy = true;
                    _sawExplicitBusySignalDuringRun = true;
                    _progressWatchdogExpiresAt = now + ProgressWatchdogDuration;
                    events = ReconcileTransitionLocked();
                    break;

                case ProgressReportState.Remove:
                case ProgressReportState.Pause:
                case ProgressReportState.Error:
                    bool wasBusy = _oscProgressBusy;
                    _oscProgressBusy = false;
                    _progressWatchdogExpiresAt = null;
                    events = ReconcileTransitionLocked(explicitIdleAfterBusy: wasBusy && report.State == ProgressReportState.Remove);
                    break;
            }
        }
        RaiseEvents(events);
    }

    public void HandleOscTitle(int oscCode, string rawTitle, bool hasKittyFlags = false, string? currentDirBasename = null)
    {
        string cleaned = TerminalTitleResolver.SanitizeControlAndAnsi(rawTitle);
        PendingEvents events;
        lock (_lock)
        {
            events = HandleOscTitleLocked(oscCode, cleaned, hasKittyFlags, currentDirBasename);
        }
        RaiseEvents(events);
    }

    private PendingEvents HandleOscTitleLocked(int oscCode, string cleaned, bool hasKittyFlags, string? currentDirBasename)
    {
        if (string.IsNullOrEmpty(cleaned))
        {
            if (oscCode != 1 && !_inAlternateScreen && !hasKittyFlags)
            {
                return ResetToShellPromptLocked();
            }
            return default;
        }

        // Security: Never expose sensitive words (passwords, tokens, API keys, OTP) into tab titles.
        if (TerminalTitleResolver.ContainsSensitiveContent(cleaned))
        {
            return default;
        }

        string body = TerminalTitleResolver.StripUserAtHostPrefix(cleaned);
        if (string.IsNullOrEmpty(body))
        {
            return default;
        }

        if (TerminalTitleResolver.IsIdleShellName(body))
        {
            if (oscCode != 1 && !_inAlternateScreen && !hasKittyFlags)
            {
                return ResetToShellPromptLocked();
            }
            return default;
        }

        var aiHint = TerminalTitleResolver.ClassifyAiOscTitle(body);
        bool isPath = body.StartsWith('~') || body.StartsWith('/') || body.StartsWith("..", StringComparison.Ordinal) ||
                      body.StartsWith('…') || TerminalTitleResolver.IsWindowsDrivePath(body);

        if (oscCode == 1 && isPath)
        {
            return default;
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
                    if (!_inAlternateScreen && !hasKittyFlags)
                    {
                        return ResetToShellPromptLocked();
                    }
                    return default;
                }
            }
            else if (!body.Contains(" -", StringComparison.Ordinal))
            {
                if (!_inAlternateScreen && !hasKittyFlags)
                {
                    return ResetToShellPromptLocked();
                }
                return default;
            }
        }

        var now = _clock();
        switch (aiHint)
        {
            case OscTitleActivityHint.Idle:
            {
                bool hadBusySignal = _oscTitleHint == OscTitleActivityHint.Busy || _oscProgressBusy || _sawExplicitBusySignalDuringRun;
                _busyTitleLeaseExpiresAt = null;
                _isStreamingOutput = false;
                if (!_inAlternateScreen)
                {
                    _foregroundMode = ForegroundContextMode.InteractiveCli;
                }
                _oscTitleHint = OscTitleActivityHint.Idle;
                _lastExplicitIdleTitleAt = now;
                ApplyInteractiveCliTitleCandidateLocked(TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body), currentDirBasename);
                return ReconcileTransitionLocked(explicitIdleAfterBusy: hadBusySignal);
            }

            case OscTitleActivityHint.Busy:
            {
                if (!_inAlternateScreen)
                {
                    _foregroundMode = ForegroundContextMode.InteractiveCli;
                }
                _oscTitleHint = OscTitleActivityHint.Busy;
                _sawExplicitBusySignalDuringRun = true;
                _busyTitleLeaseExpiresAt = now + BusyTitleLeaseDuration;
                ApplyInteractiveCliTitleCandidateLocked(TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body), currentDirBasename);
                return ReconcileTransitionLocked();
            }
        }

        string rawBeforeStrip = body;
        body = TerminalTitleResolver.StripLeadingCliSpinnerPrefix(body);
        if (string.IsNullOrEmpty(body) || TerminalTitleResolver.ContainsSensitiveContent(body))
        {
            return default;
        }

        bool isDirBasename = !string.IsNullOrEmpty(currentDirBasename) &&
                             body.Equals(currentDirBasename, StringComparison.OrdinalIgnoreCase);

        bool isInteractiveContext = _foregroundMode == ForegroundContextMode.InteractiveCli
            || _enteredInteractiveCliSession
            || TerminalTitleResolver.IsInteractiveCliCommand(body)
            || TerminalTitleResolver.IsKnownAiCliTitle(rawBeforeStrip);

        if (isInteractiveContext)
        {
            if (!_inAlternateScreen && _foregroundMode is ForegroundContextMode.ShellPrompt or ForegroundContextMode.BatchCommand)
            {
                _foregroundMode = ForegroundContextMode.InteractiveCli;
            }
            ApplyInteractiveCliTitleCandidateLocked(body, currentDirBasename);
        }
        else
        {
            if (isDirBasename || TerminalTitleResolver.IsRuntimeOrVersionNoise(body))
            {
                return default;
            }
            _activeCommand = TerminalTitleResolver.Truncate(body, TerminalTitleResolver.MaxActiveCommandLength);
        }

        return ReconcileTransitionLocked();
    }

    public void HandleSynchronizedOutputChanged(bool active)
    {
        if (!active)
        {
            return;
        }

        PendingEvents events = default;
        lock (_lock)
        {
            if (_inAlternateScreen)
            {
                return;
            }

            if (_foregroundMode is ForegroundContextMode.BatchCommand or ForegroundContextMode.ShellPrompt)
            {
                _foregroundMode = ForegroundContextMode.InteractiveCli;
                _enteredInteractiveCliSession = true;
                events = ReconcileTransitionLocked();
            }
        }
        RaiseEvents(events);
    }

    public void HandleAlternateScreenChanged(bool inAlternateScreen, bool hasKittyFlags = false)
    {
        PendingEvents events;
        lock (_lock)
        {
            if (_inAlternateScreen == inAlternateScreen)
            {
                return;
            }

            _inAlternateScreen = inAlternateScreen;
            if (inAlternateScreen)
            {
                _foregroundMode = ForegroundContextMode.AlternateScreen;
                _isStreamingOutput = false;
            }
            else
            {
                _lastAlternateScreenExitAt = _clock();
                _lastCommandSubmittedAt = null;
                _busyTitleLeaseExpiresAt = null;
                _oscTitleHint = OscTitleActivityHint.None;
                _hasExplicitConversationTitle = false;
                _enteredInteractiveCliSession = hasKittyFlags;
                _isStreamingOutput = false;
                _activeCommand = string.Empty;
                _foregroundMode = hasKittyFlags ? ForegroundContextMode.InteractiveCli : ForegroundContextMode.ShellPrompt;
            }

            events = ReconcileTransitionLocked();
        }
        RaiseEvents(events);
    }

    public void HandleUserKeystroke()
    {
        lock (_lock)
        {
            _lastUserTypingAt = _clock();
        }
    }

    public void HandleInterrupt()
    {
        PendingEvents events;
        lock (_lock)
        {
            if (_inAlternateScreen)
            {
                return;
            }

            if (_foregroundMode == ForegroundContextMode.InteractiveCli)
            {
                _busyTitleLeaseExpiresAt = null;
                if (_oscTitleHint == OscTitleActivityHint.Busy)
                {
                    _oscTitleHint = OscTitleActivityHint.Idle;
                }
                _oscProgressBusy = false;
                _progressWatchdogExpiresAt = null;
                _isStreamingOutput = false;
                events = ReconcileTransitionLocked();
            }
            else
            {
                events = ResetToShellPromptLocked();
            }
        }
        RaiseEvents(events);
    }

    public void HandleBell()
    {
        lock (_lock)
        {
            if (!_isPresented && _hasStarted)
            {
                _hasUnreadOutput = true;
            }
            _bellActive = true;
            _bellExpiresAt = _clock() + BellFlashDuration;
        }
        RaiseEvents(new PendingEvents(StateChanged: true, BellTriggered: true, UnreadCompletion: false));
    }

    public void HandleCommandSubmitted(string echoedRow)
    {
        PendingEvents events;
        lock (_lock)
        {
            events = HandleCommandSubmittedLocked(echoedRow);
        }
        RaiseEvents(events);
    }

    private PendingEvents HandleCommandSubmittedLocked(string echoedRow)
    {
        var now = _clock();
        bool isInteractive = (_foregroundMode == ForegroundContextMode.InteractiveCli && !_inAlternateScreen)
            || (_inAlternateScreen && (_enteredInteractiveCliSession || _oscTitleHint != OscTitleActivityHint.None));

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
                _activeCommand = string.Empty;
            }
            else if (!_hasExplicitConversationTitle && !string.IsNullOrEmpty(topic))
            {
                bool shouldAdopt = string.IsNullOrEmpty(_activeCommand)
                    || TerminalTitleResolver.IsGenericInteractiveCliTitle(_activeCommand)
                    || (_activeCommand.Length <= 4 && topic.Length > _activeCommand.Length);
                if (shouldAdopt)
                {
                    _activeCommand = topic;
                }
            }

            return ReconcileTransitionLocked();
        }

        string? summary = TerminalTitleResolver.ExtractCommandSummary(echoedRow);
        if (string.IsNullOrEmpty(summary))
        {
            if (!_inAlternateScreen)
            {
                _hasExplicitConversationTitle = false;
                _enteredInteractiveCliSession = false;
                _activeCommand = string.Empty;
                _foregroundMode = ForegroundContextMode.ShellPrompt;
                return ReconcileTransitionLocked();
            }
            return default;
        }

        _lastCommandSubmittedAt = now;
        _hasExplicitConversationTitle = false;
        _activeCommand = summary;

        if (!_inAlternateScreen)
        {
            string rawCmd = TerminalTitleResolver.ExtractCommandAfterPrompt(echoedRow) ?? summary;
            if (TerminalTitleResolver.IsInteractiveCliCommand(rawCmd))
            {
                _enteredInteractiveCliSession = true;
                _foregroundMode = ForegroundContextMode.InteractiveCli;
                _lastInteractiveSubmitAt = now;
            }
            else
            {
                _enteredInteractiveCliSession = false;
                _foregroundMode = ForegroundContextMode.BatchCommand;
            }
            return ReconcileTransitionLocked();
        }

        return default;
    }

    public void HandleOutputBytes(int byteCount, bool hasKittyFlags = false)
    {
        if (byteCount <= 0)
        {
            return;
        }

        PendingEvents events;
        lock (_lock)
        {
            events = HandleOutputBytesLocked(byteCount, hasKittyFlags);
        }
        RaiseEvents(events);
    }

    private PendingEvents HandleOutputBytesLocked(int byteCount, bool hasKittyFlags)
    {
        var now = _clock();
        if (!_isPresented && _hasStarted)
        {
            _hasUnreadOutput = true;
        }

        bool modeChangedBeforeEchoCheck = false;
        if (!_inAlternateScreen && hasKittyFlags)
        {
            _enteredInteractiveCliSession = true;
            if (_foregroundMode != ForegroundContextMode.InteractiveCli)
            {
                _foregroundMode = ForegroundContextMode.InteractiveCli;
                modeChangedBeforeEchoCheck = true;
            }
        }

        // Suppress keystroke echo from falsely marking streaming busy
        if (_lastUserTypingAt.HasValue && now - _lastUserTypingAt.Value <= TypingEchoSuppressionWindow)
        {
            bool justSubmitted = _lastInteractiveSubmitAt.HasValue && now - _lastInteractiveSubmitAt.Value <= TimeSpan.FromMilliseconds(600);
            int echoCap = (_foregroundMode == ForegroundContextMode.InteractiveCli && !justSubmitted) ? 6144 : 2048;
            if (byteCount < echoCap)
            {
                return modeChangedBeforeEchoCheck ? ReconcileTransitionLocked() : default;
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
        if (_inAlternateScreen)
        {
            shouldMarkStreaming = false;
        }
        else
        {
            switch (_foregroundMode)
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
        if (shouldMarkStreaming && !_isStreamingOutput)
        {
            _isStreamingOutput = true;
            streamingActivated = true;
        }

        return (modeChangedBeforeEchoCheck || streamingActivated) ? ReconcileTransitionLocked() : default;
    }

    /// <summary>
    /// Evaluates time-based expirations (2.2s AI busy lease, 15s OSC 9;4 progress watchdog,
    /// output stream quiet window, bell flash timeout). Call periodically (~100ms) or in tests after advancing clock.
    /// </summary>
    public void CheckTimers(bool looksLikeIdlePrompt = false, bool hasActiveTuiModes = false)
    {
        bool bellExpired = false;
        PendingEvents reconcileEvents = default;

        lock (_lock)
        {
            var now = _clock();
            bool needReconcile = false;

            if (_bellActive && _bellExpiresAt.HasValue && now >= _bellExpiresAt.Value)
            {
                _bellActive = false;
                _bellExpiresAt = null;
                bellExpired = true;
            }

            if (_busyTitleLeaseExpiresAt.HasValue && now >= _busyTitleLeaseExpiresAt.Value)
            {
                _busyTitleLeaseExpiresAt = null;
                if (_oscTitleHint == OscTitleActivityHint.Busy)
                {
                    _oscTitleHint = OscTitleActivityHint.None;
                    needReconcile = true;
                }
            }

            if (_progressWatchdogExpiresAt.HasValue && now >= _progressWatchdogExpiresAt.Value)
            {
                _progressWatchdogExpiresAt = null;
                if (_oscProgressBusy)
                {
                    _oscProgressBusy = false;
                    _progressReport = new(ProgressReportState.Remove, 0);
                    needReconcile = true;
                }
            }

            if (_isStreamingOutput && now - _lastOutputActivityAt >= QuietWindowDurationLocked)
            {
                _isStreamingOutput = false;
                if (!_inAlternateScreen && !hasActiveTuiModes && _oscTitleHint == OscTitleActivityHint.None && looksLikeIdlePrompt)
                {
                    if (_foregroundMode != ForegroundContextMode.InteractiveCli)
                    {
                        _foregroundMode = ForegroundContextMode.ShellPrompt;
                        _activeCommand = string.Empty;
                        _hasExplicitConversationTitle = false;
                        _enteredInteractiveCliSession = false;
                    }
                }
                needReconcile = true;
            }

            if (needReconcile)
            {
                reconcileEvents = ReconcileTransitionLocked();
            }
        }

        if (bellExpired || reconcileEvents.StateChanged || reconcileEvents.UnreadCompletion)
        {
            RaiseEvents(new PendingEvents(
                StateChanged: bellExpired || reconcileEvents.StateChanged,
                BellTriggered: false,
                UnreadCompletion: reconcileEvents.UnreadCompletion));
        }
    }

    private void ApplyInteractiveCliTitleCandidateLocked(string stripped, string? currentDirBasename)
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
            _activeCommand = compact;
        }
        else if (!_hasExplicitConversationTitle &&
                 (string.IsNullOrEmpty(_activeCommand) || TerminalTitleResolver.IsGenericInteractiveCliTitle(_activeCommand)))
        {
            _activeCommand = compact;
        }
    }

    private PendingEvents ReconcileTransitionLocked(bool explicitIdleAfterBusy = false)
    {
        var now = _clock();
        var current = ResolveActivityStateLocked();
        bool raisedCompletion = false;

        if (current == TerminalTabActivityState.RunningCommand)
        {
            if (_lastObservedState != TerminalTabActivityState.RunningCommand)
            {
                _runningCommandStartedAt = now;
            }
            if (_oscTitleHint == OscTitleActivityHint.Busy || _oscProgressBusy)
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
                                                  (_sawExplicitBusySignalDuringRun && _oscTitleHint == OscTitleActivityHint.Idle);

                if (!_isPresented && (ranLongEnough || completedAfterExplicitBusy))
                {
                    _hasCompletedUnreadTask = true;
                    raisedCompletion = true;
                }
            }

            _runningCommandStartedAt = null;
            _sawExplicitBusySignalDuringRun = false;
        }

        _lastObservedState = current;
        return new PendingEvents(StateChanged: true, BellTriggered: false, UnreadCompletion: raisedCompletion);
    }

    private void RaiseEvents(PendingEvents events)
    {
        if (events.BellTriggered)
        {
            BellTriggered?.Invoke(this, EventArgs.Empty);
        }
        if (events.StateChanged)
        {
            StateChanged?.Invoke(this, EventArgs.Empty);
        }
        if (events.UnreadCompletion)
        {
            UnreadCompletionRaised?.Invoke(this, EventArgs.Empty);
        }
    }
}
