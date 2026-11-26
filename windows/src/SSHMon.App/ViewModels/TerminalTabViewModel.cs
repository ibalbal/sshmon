using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
using SSHMon.Core.Collectors;
using SSHMon.Core.Models;
using SSHMon.Terminal.Controls;
using SSHMon.Terminal.Engine;
using SSHMon.Terminal.State;
using SSHMon.Terminal.Transport;
using TermSshOptions = SSHMon.Terminal.Transport.SshConnectionOptions;

namespace SSHMon.App.ViewModels;

/// <summary>
/// Represents a single interactive terminal tab owning a pure-native <see cref="NativeTerminalControl"/>,
/// an auto-selected <see cref="ITerminalTransport"/> (Demo / MeshPeerSelf / SSH+Jump / MeshSubnet),
/// activity state machine, OSC 7/prompt directory tracker, OSC 9;4 progress bar,
/// background completion checkmark, RTT telemetry, search state, scrollback navigation,
/// connection error banner state, and multiline paste guard.
/// </summary>
public sealed class TerminalTabViewModel : INotifyPropertyChanged, IAsyncDisposable
{
    private static readonly string[] SpinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴"];

    private readonly Dispatcher _dispatcher;
    private readonly DispatcherTimer _spinnerTimer;
    private readonly Func<ServerDefinition, JumpChannel?, Task<TermSshOptions?>>? _sshOptionsResolver;
    private readonly Func<string>? _meshControlEndpointProvider;
    private readonly Func<JumpChannel?>? _jumpChannelProvider;

    private ITerminalTransport? _transport;
    private CancellationTokenSource? _connectCts;
    private CancellationTokenSource? _copiedNoticeCts;
    private MultilinePasteEventArgs? _pendingMultilinePaste;
    private TerminalTransportStatus _transportStatus = TerminalTransportStatus.Disconnected;
    private string _statusMessage = "未连接";
    private string _routeLabel = "准备中";
    private int? _rttMs;
    private int _columns = 80;
    private int _rows = 24;
    private int _scrollOffset;
    private int _lastScrollbackCount;
    private int _lastViewportRows = 24;
    private bool _isActive;
    private bool _isSecondaryVisible;
    private bool _isScrolledBack;
    private bool _hasNewOutputWhileScrolledBack;
    private bool _isSearchOpen;
    private string _searchQuery = string.Empty;
    private bool _searchCaseSensitive;
    private string _searchMatchSummary = string.Empty;
    private string _copiedNotice = string.Empty;
    private bool _isKeepAliveEnabled = true;
    private bool _hasConnectionError;
    private string _connectionErrorMessage = string.Empty;
    private string _fontFamilyId = NativeTerminalFontResolver.AutoFontId;
    private string? _initialDirectory;
    private int _spinnerFrameIndex;
    private bool _disposed;

    public event PropertyChangedEventHandler? PropertyChanged;
    public event Action<TerminalTabViewModel, string>? DirectoryChanged;
    public event Action<TerminalTabViewModel, byte[]>? UserInputBroadcastCandidate;

    public Guid TabId { get; } = Guid.NewGuid();
    public Guid OwnerWindowId { get; set; } = Guid.Empty;
    public HostItemViewModel Host { get; }
    public bool IsDemo { get; }
    public NativeTerminalControl TerminalControl { get; }
    public TerminalActivityStateMachine ActivityState => TerminalControl.ActivityState;
    public TerminalDirectoryTracker DirectoryTracker => TerminalControl.DirectoryTracker;
    public ITerminalTransport? Transport => _transport;

    public TerminalTabViewModel(
        HostItemViewModel host,
        bool isDemo,
        TerminalTheme theme,
        bool copyOnSelect,
        bool rightClickPaste,
        bool confirmMultilinePaste,
        bool allowOsc52,
        Func<JumpChannel?>? jumpChannelProvider = null,
        Func<ServerDefinition, JumpChannel?, Task<TermSshOptions?>>? sshOptionsResolver = null,
        Func<string>? meshControlEndpointProvider = null,
        string? fontFamily = null,
        double? fontSize = null,
        bool altAsMetaKey = true,
        bool keepAliveEnabled = true,
        string? initialDirectory = null)
    {
        Host = host ?? throw new ArgumentNullException(nameof(host));
        IsDemo = isDemo;
        _jumpChannelProvider = jumpChannelProvider;
        _sshOptionsResolver = sshOptionsResolver;
        _meshControlEndpointProvider = meshControlEndpointProvider;
        _isKeepAliveEnabled = keepAliveEnabled;
        _initialDirectory = string.IsNullOrWhiteSpace(initialDirectory) ? null : initialDirectory.Trim();
        _fontFamilyId = string.IsNullOrWhiteSpace(fontFamily) ? NativeTerminalFontResolver.AutoFontId : fontFamily.Trim();
        _dispatcher = Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;

        TerminalControl = new NativeTerminalControl
        {
            Theme = theme,
            CopyOnSelect = copyOnSelect,
            RightClickPaste = rightClickPaste,
            ConfirmMultilinePaste = confirmMultilinePaste,
            AllowOsc52Clipboard = allowOsc52,
            AltAsMetaKey = altAsMetaKey
        };

        if (!string.Equals(_fontFamilyId, NativeTerminalFontResolver.AutoFontId, StringComparison.OrdinalIgnoreCase))
        {
            TerminalControl.SetFontFamily(_fontFamilyId);
        }

        if (fontSize.HasValue)
        {
            TerminalControl.TerminalFontSize = NativeTerminalFontResolver.ClampFontSize(fontSize.Value);
        }

        TerminalControl.DirectoryTracker.Username = host.Server.Username;
        _lastViewportRows = TerminalControl.ViewportRows;

        WireControlEvents();

        _spinnerTimer = new DispatcherTimer(DispatcherPriority.Background, _dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(110)
        };
        _spinnerTimer.Tick += OnSpinnerTimerTick;

        Host.PropertyChanged += OnHostPropertyChanged;
    }

    public TerminalTransportStatus TransportStatus
    {
        get => _transportStatus;
        private set
        {
            if (SetField(ref _transportStatus, value))
            {
                OnPropertyChanged(nameof(IsConnected));
                OnPropertyChanged(nameof(IsConnecting));
                OnPropertyChanged(nameof(IsError));
                OnPropertyChanged(nameof(StatusTone));
                OnPropertyChanged(nameof(ActivityBadgeText));
                UpdateSpinnerTimer();
            }
        }
    }

    public bool IsConnected => _transportStatus == TerminalTransportStatus.Connected;
    public bool IsConnecting => _transportStatus is TerminalTransportStatus.Connecting or TerminalTransportStatus.Reconnecting;
    public bool IsError => _transportStatus == TerminalTransportStatus.Failed;

    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetField(ref _statusMessage, value);
    }

    public string RouteLabel
    {
        get => _routeLabel;
        private set => SetField(ref _routeLabel, value);
    }

    public string StatusTone =>
        IsError ? "coral"
        : IsConnecting ? "copper"
        : IsBusy ? "blue"
        : IsConnected ? "mint"
        : "muted";

    public string ActivityBadgeText
    {
        get
        {
            if (IsError) return "连接失败";
            if (IsConnecting) return _transportStatus == TerminalTransportStatus.Reconnecting ? "重连中…" : "连接中…";
            if (_transportStatus is TerminalTransportStatus.Ended or TerminalTransportStatus.Disconnected) return "已断开";

            return ActivityState.ActivityState switch
            {
                TerminalTabActivityState.RunningCommand => string.IsNullOrWhiteSpace(ActivityState.ActiveCommand)
                    ? "运行中"
                    : $"运行中 · {ActivityState.ActiveCommand}",
                TerminalTabActivityState.InteractiveIdle => "✦ 待输入",
                TerminalTabActivityState.InteractiveTui => "全屏交互",
                TerminalTabActivityState.Connecting => "连接中…",
                TerminalTabActivityState.Abnormal => "已断开",
                TerminalTabActivityState.IdlePrompt => "就绪",
                _ => IsConnected ? "就绪" : "未连接"
            };
        }
    }

    public string TabTitle
    {
        get
        {
            string cmd = ActivityState.ActiveCommand;
            if (!string.IsNullOrWhiteSpace(cmd))
            {
                return $"{Host.DisplayName} · {cmd}";
            }
            return Host.DisplayName;
        }
    }

    public string TabSubtitle => string.IsNullOrWhiteSpace(CompactDirectory) ? RouteLabel : CompactDirectory;

    public bool IsBusy => ActivityState.ActivityState == TerminalTabActivityState.RunningCommand;
    public bool HasUnreadCompletion => ActivityState.HasCompletedUnreadTask;
    public bool HasUnreadOutput => ActivityState.HasUnreadOutput;
    public bool BellActive => ActivityState.BellActive;
    public string SpinnerGlyph => SpinnerFrames[_spinnerFrameIndex];

    public ProgressReportState ProgressState => ActivityState.ProgressReport.State;
    public int ProgressPercent => Math.Clamp(ActivityState.ProgressReport.Progress, 0, 100);
    public bool HasProgressBar => ProgressState is ProgressReportState.Set or ProgressReportState.Indeterminate or ProgressReportState.Error;
    public bool IsProgressIndeterminate => ProgressState == ProgressReportState.Indeterminate;
    public double ProgressFraction => ProgressState == ProgressReportState.Indeterminate
        ? 0.35
        : Math.Clamp(ProgressPercent / 100.0, 0.0, 1.0);

    public int? RttMs
    {
        get => _rttMs;
        private set
        {
            if (SetField(ref _rttMs, value))
            {
                OnPropertyChanged(nameof(RttText));
                OnPropertyChanged(nameof(RttTone));
            }
        }
    }

    public string RttText => _rttMs.HasValue ? $"{_rttMs.Value}ms" : (IsDemo ? "6ms" : "--");

    public string RttTone =>
        !_rttMs.HasValue ? (IsDemo ? "mint" : "muted")
        : _rttMs.Value < 50 ? "mint"
        : _rttMs.Value <= 150 ? "copper"
        : "coral";

    public bool IsKeepAliveEnabled
    {
        get => _isKeepAliveEnabled;
        private set => SetField(ref _isKeepAliveEnabled, value);
    }

    public bool HasConnectionError
    {
        get => _hasConnectionError;
        private set => SetField(ref _hasConnectionError, value);
    }

    public string ConnectionErrorMessage
    {
        get => _connectionErrorMessage;
        private set => SetField(ref _connectionErrorMessage, value);
    }

    public string CurrentDirectory => string.IsNullOrWhiteSpace(DirectoryTracker.CurrentDirectory)
        ? "~"
        : DirectoryTracker.CurrentDirectory;

    public string CompactDirectory => string.IsNullOrWhiteSpace(DirectoryTracker.CompactDirectory)
        ? "~"
        : DirectoryTracker.CompactDirectory;

    public int Columns
    {
        get => _columns;
        private set
        {
            if (SetField(ref _columns, value))
            {
                OnPropertyChanged(nameof(DimensionsText));
            }
        }
    }

    public int Rows
    {
        get => _rows;
        private set
        {
            if (SetField(ref _rows, value))
            {
                OnPropertyChanged(nameof(DimensionsText));
            }
        }
    }

    public string DimensionsText => $"{_columns}×{_rows}";
    public string FontSizeText => $"{TerminalControl.TerminalFontSize:0}pt";

    public bool IsActive
    {
        get => _isActive;
        set
        {
            if (SetField(ref _isActive, value))
            {
                ActivityState.SetPresented(_isActive || _isSecondaryVisible);
                OnPropertyChanged(nameof(IsVisibleInWorkspace));
            }
        }
    }

    public bool IsSecondaryVisible
    {
        get => _isSecondaryVisible;
        set
        {
            if (SetField(ref _isSecondaryVisible, value))
            {
                ActivityState.SetPresented(_isActive || _isSecondaryVisible);
                OnPropertyChanged(nameof(IsVisibleInWorkspace));
            }
        }
    }

    public bool IsVisibleInWorkspace => _isActive || _isSecondaryVisible;

    public int ScrollOffset
    {
        get => _scrollOffset;
        private set
        {
            if (SetField(ref _scrollOffset, value))
            {
                OnPropertyChanged(nameof(ScrollToBottomLabel));
            }
        }
    }

    public int ScrollbackCount => TerminalControl.ScrollbackCount;
    public int ViewportRows => TerminalControl.ViewportRows;

    public bool IsScrolledBack
    {
        get => _isScrolledBack;
        private set
        {
            if (SetField(ref _isScrolledBack, value))
            {
                OnPropertyChanged(nameof(ScrollToBottomLabel));
            }
        }
    }

    public bool HasNewOutputWhileScrolledBack
    {
        get => _hasNewOutputWhileScrolledBack;
        private set
        {
            if (SetField(ref _hasNewOutputWhileScrolledBack, value))
            {
                OnPropertyChanged(nameof(ScrollToBottomLabel));
            }
        }
    }

    public string ScrollToBottomLabel
    {
        get
        {
            if (!_isScrolledBack) return "↓ 回到终端底部";
            if (_hasNewOutputWhileScrolledBack)
            {
                return _scrollOffset > 0
                    ? $"↓ 有新输出 · 回到底部 (+{_scrollOffset} 行)"
                    : "↓ 有新输出 · 回到底部";
            }

            return _scrollOffset > 0
                ? $"↓ 回到终端底部 (+{_scrollOffset} 行)"
                : "↓ 回到终端底部";
        }
    }

    public bool HasPendingMultilinePaste => _pendingMultilinePaste is not null;
    public int PendingPasteLineCount => _pendingMultilinePaste?.LineCount ?? 0;
    public string PendingPastePreview => _pendingMultilinePaste?.Preview ?? string.Empty;

    public bool IsSearchOpen
    {
        get => _isSearchOpen;
        set => SetField(ref _isSearchOpen, value);
    }

    public string SearchQuery
    {
        get => _searchQuery;
        set
        {
            if (SetField(ref _searchQuery, value))
            {
                ExecuteSearch();
            }
        }
    }

    public bool SearchCaseSensitive
    {
        get => _searchCaseSensitive;
        set
        {
            if (SetField(ref _searchCaseSensitive, value))
            {
                ExecuteSearch();
            }
        }
    }

    public string SearchMatchSummary
    {
        get => _searchMatchSummary;
        private set => SetField(ref _searchMatchSummary, value);
    }

    public string CopiedNotice
    {
        get => _copiedNotice;
        private set => SetField(ref _copiedNotice, value);
    }

    public async Task ConnectAsync()
    {
        if (_disposed) return;

        await DisconnectTransportAsync().ConfigureAwait(false);
        _connectCts = new CancellationTokenSource();
        var ct = _connectCts.Token;

        Dispatch(() =>
        {
            HasConnectionError = false;
            ConnectionErrorMessage = string.Empty;
            TransportStatus = TerminalTransportStatus.Connecting;
            StatusMessage = $"正在连接 {Host.DisplayName}…";
            ActivityState.SetStatus(TerminalSessionStatus.Connecting);
        });

        try
        {
            ITerminalTransport transport = await CreateTransportAsync(ct).ConfigureAwait(false);
            _transport = transport;
            transport.StatusChanged += OnTransportStatusChanged;
            transport.RttUpdated += OnTransportRttUpdated;

            Dispatch(() =>
            {
                RouteLabel = transport.RouteLabel;
                TerminalControl.AttachTransport(transport);
            });

            int cols;
            int rows;
            lock (TerminalControl.Buffer.SyncRoot)
            {
                cols = Math.Max(40, TerminalControl.Buffer.Columns);
                rows = Math.Max(12, TerminalControl.Buffer.Rows);
            }

            await transport.ConnectAsync(cols, rows, ct).ConfigureAwait(false);

            string? initDir = _initialDirectory;
            _initialDirectory = null;
            if (!string.IsNullOrWhiteSpace(initDir) && transport.IsConnected && !ct.IsCancellationRequested)
            {
                string? cdCmd = TerminalDirectoryTracker.BuildInitialDirectoryCommand(initDir);
                if (!string.IsNullOrWhiteSpace(cdCmd))
                {
                    await SendCommandAsync(cdCmd, execute: true).ConfigureAwait(false);
                }
            }
        }
        catch (OperationCanceledException)
        {
            Dispatch(() =>
            {
                HasConnectionError = false;
                ConnectionErrorMessage = string.Empty;
                TransportStatus = TerminalTransportStatus.Ended;
                StatusMessage = "连接已取消";
                ActivityState.SetStatus(TerminalSessionStatus.Ended);
            });
        }
        catch (Exception ex)
        {
            string cleanMsg = SshOutputSanitizer.CleanSingleLine(ex.Message);
            Dispatch(() =>
            {
                TransportStatus = TerminalTransportStatus.Failed;
                StatusMessage = cleanMsg;
                ConnectionErrorMessage = string.IsNullOrWhiteSpace(cleanMsg) ? "连接失败，请检查网络与认证配置。" : cleanMsg;
                HasConnectionError = true;
                ActivityState.SetStatus(TerminalSessionStatus.Failed);
            });
        }
    }

    private async Task<ITerminalTransport> CreateTransportAsync(CancellationToken ct)
    {
        if (IsDemo)
        {
            string user = string.IsNullOrWhiteSpace(Host.Server.Username) ? "deploy" : Host.Server.Username;
            return new DemoTerminalTransport(Host.DisplayName, user);
        }

        if (Host.Server.IsPeerSelfHost && !string.IsNullOrWhiteSpace(Host.Server.PeerNodeId))
        {
            string controlEndpoint = _meshControlEndpointProvider?.Invoke()
                ?? Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                    "SSHMon", "mesh", "control.sock");
            return new MeshPeerPtyTransport(new MeshPeerPtyOptions
            {
                ControlEndpoint = controlEndpoint,
                PeerNodeId = Host.Server.PeerNodeId,
                EnableAutoResume = true
            });
        }

        var jump = _jumpChannelProvider?.Invoke();
        TermSshOptions? options = null;
        if (_sshOptionsResolver is not null)
        {
            options = await _sshOptionsResolver(Host.Server, jump).ConfigureAwait(false);
        }

        if (options is null)
        {
            throw new OperationCanceledException("用户取消了认证。");
        }

        return new SshShellTerminalTransport(options);
    }

    public Task ReconnectAsync() => ConnectAsync();

    public void DismissConnectionError() => Dispatch(() =>
    {
        HasConnectionError = false;
        ConnectionErrorMessage = string.Empty;
    });

    public async Task SendCommandAsync(string command, bool execute)
    {
        if (string.IsNullOrEmpty(command)) return;
        string payload = execute ? command.TrimEnd('\r', '\n') + "\r" : command;
        await SendRawBytesAsync(Encoding.UTF8.GetBytes(payload)).ConfigureAwait(false);
    }

    public async Task SendRawBytesAsync(byte[] bytes)
    {
        if (bytes.Length == 0 || _transport is null || !_transport.IsConnected)
        {
            return;
        }

        try
        {
            await _transport.SendAsync(bytes).ConfigureAwait(false);
        }
        catch
        {
            // Transport read loop surfaces disconnect status
        }
    }

    public void ApplySettings(
        TerminalTheme theme,
        bool copyOnSelect,
        bool rightClickPaste,
        bool confirmMultilinePaste,
        bool allowOsc52,
        string? fontFamily = null,
        double? fontSize = null,
        bool? altAsMetaKey = null,
        bool? keepAliveEnabled = null)
    {
        Dispatch(() =>
        {
            if (_disposed) return;

            TerminalControl.Theme = theme;
            TerminalControl.CopyOnSelect = copyOnSelect;
            TerminalControl.RightClickPaste = rightClickPaste;
            TerminalControl.ConfirmMultilinePaste = confirmMultilinePaste;
            TerminalControl.AllowOsc52Clipboard = allowOsc52;

            if (altAsMetaKey.HasValue)
            {
                TerminalControl.AltAsMetaKey = altAsMetaKey.Value;
            }

            if (!string.IsNullOrWhiteSpace(fontFamily))
            {
                string trimmedFamily = fontFamily.Trim();
                if (!string.Equals(_fontFamilyId, trimmedFamily, StringComparison.OrdinalIgnoreCase))
                {
                    _fontFamilyId = trimmedFamily;
                    TerminalControl.SetFontFamily(_fontFamilyId);
                }
            }

            if (fontSize.HasValue)
            {
                double clamped = NativeTerminalFontResolver.ClampFontSize(fontSize.Value);
                if (Math.Abs(TerminalControl.TerminalFontSize - clamped) > 0.01)
                {
                    TerminalControl.TerminalFontSize = clamped;
                }
            }

            if (keepAliveEnabled.HasValue)
            {
                IsKeepAliveEnabled = keepAliveEnabled.Value;
            }
        });
    }

    public void ConfirmMultilinePaste()
    {
        var pending = _pendingMultilinePaste;
        _pendingMultilinePaste = null;
        NotifyPendingPasteChanged();
        pending?.Confirm();
    }

    public void CancelMultilinePaste()
    {
        _pendingMultilinePaste = null;
        NotifyPendingPasteChanged();
    }

    public void ClearScreen()
    {
        Dispatch(() =>
        {
            TerminalControl.ClearScrollback();
            RefreshScrollMetricsOnUi();
            _ = SendRawBytesAsync("\x0C"u8.ToArray());
        });
    }

    public void ScrollToBottom() => Dispatch(() => TerminalControl.ScrollToBottom());

    public void ScrollToOffset(int offset) => Dispatch(() => TerminalControl.ScrollToOffset(offset));

    public void OpenSearch()
    {
        IsSearchOpen = true;
        if (!string.IsNullOrEmpty(SearchQuery))
        {
            ExecuteSearch();
        }
    }

    public void CloseSearch()
    {
        IsSearchOpen = false;
        SearchMatchSummary = string.Empty;
        Dispatch(() => TerminalControl.ClearSearch());
    }

    public void NextMatch()
    {
        Dispatch(() =>
        {
            TerminalControl.NextMatch();
            UpdateSearchSummary();
        });
    }

    public void PreviousMatch()
    {
        Dispatch(() =>
        {
            TerminalControl.PreviousMatch();
            UpdateSearchSummary();
        });
    }

    private void ExecuteSearch()
    {
        Dispatch(() =>
        {
            if (string.IsNullOrEmpty(_searchQuery))
            {
                TerminalControl.ClearSearch();
                SearchMatchSummary = string.Empty;
                return;
            }
            TerminalControl.HighlightSearch(_searchQuery, _searchCaseSensitive);
            UpdateSearchSummary();
        });
    }

    private void UpdateSearchSummary()
    {
        int total = TerminalControl.SearchEngine.MatchCount;
        int idx = TerminalControl.SearchEngine.CurrentIndex;
        SearchMatchSummary = total == 0 ? "0/0" : $"{idx + 1}/{total}";
    }

    private void WireControlEvents()
    {
        TerminalControl.ActivityState.StateChanged += OnActivityStateChanged;
        TerminalControl.ProgressReported += OnProgressReported;
        TerminalControl.DirectoryTracker.DirectoryChanged += OnDirectoryTrackerChanged;
        TerminalControl.MultilinePasteRequested += OnMultilinePasteRequested;
        TerminalControl.ScrolledBackChanged += OnScrolledBackChanged;
        TerminalControl.TerminalResized += OnTerminalResized;
        TerminalControl.FontSizeChanged += OnFontSizeChanged;
        TerminalControl.UserInputGenerated += OnUserInputGenerated;
        TerminalControl.TextCopied += OnTextCopied;
    }

    private void UnwireControlEvents()
    {
        TerminalControl.ActivityState.StateChanged -= OnActivityStateChanged;
        TerminalControl.ProgressReported -= OnProgressReported;
        TerminalControl.DirectoryTracker.DirectoryChanged -= OnDirectoryTrackerChanged;
        TerminalControl.MultilinePasteRequested -= OnMultilinePasteRequested;
        TerminalControl.ScrolledBackChanged -= OnScrolledBackChanged;
        TerminalControl.TerminalResized -= OnTerminalResized;
        TerminalControl.FontSizeChanged -= OnFontSizeChanged;
        TerminalControl.UserInputGenerated -= OnUserInputGenerated;
        TerminalControl.TextCopied -= OnTextCopied;
    }

    private void OnSpinnerTimerTick(object? sender, EventArgs e)
    {
        if (IsBusy || IsConnecting)
        {
            _spinnerFrameIndex = (_spinnerFrameIndex + 1) % SpinnerFrames.Length;
            OnPropertyChanged(nameof(SpinnerGlyph));
        }
    }

    private void OnActivityStateChanged(object? sender, EventArgs e) => Dispatch(() =>
    {
        if (_disposed) return;
        OnPropertyChanged(nameof(TabTitle));
        OnPropertyChanged(nameof(IsBusy));
        OnPropertyChanged(nameof(HasUnreadCompletion));
        OnPropertyChanged(nameof(HasUnreadOutput));
        OnPropertyChanged(nameof(BellActive));
        OnPropertyChanged(nameof(StatusTone));
        OnPropertyChanged(nameof(ActivityBadgeText));
        OnPropertyChanged(nameof(ProgressState));
        OnPropertyChanged(nameof(ProgressPercent));
        OnPropertyChanged(nameof(HasProgressBar));
        OnPropertyChanged(nameof(IsProgressIndeterminate));
        OnPropertyChanged(nameof(ProgressFraction));
        RefreshScrollMetricsOnUi();
        UpdateSpinnerTimer();
    });

    private void OnProgressReported(object? sender, TerminalProgressReport e) => Dispatch(() =>
    {
        if (_disposed) return;
        OnPropertyChanged(nameof(ProgressState));
        OnPropertyChanged(nameof(ProgressPercent));
        OnPropertyChanged(nameof(HasProgressBar));
        OnPropertyChanged(nameof(IsProgressIndeterminate));
        OnPropertyChanged(nameof(ProgressFraction));
    });

    private void OnDirectoryTrackerChanged(object? sender, TerminalDirectoryChangedEventArgs e) => Dispatch(() =>
    {
        if (_disposed) return;
        OnPropertyChanged(nameof(CurrentDirectory));
        OnPropertyChanged(nameof(CompactDirectory));
        OnPropertyChanged(nameof(TabSubtitle));
        DirectoryChanged?.Invoke(this, e.Directory);
    });

    private void OnMultilinePasteRequested(object? sender, MultilinePasteEventArgs e) => Dispatch(() =>
    {
        if (_disposed) return;
        _pendingMultilinePaste = e;
        NotifyPendingPasteChanged();
    });

    private void OnScrolledBackChanged(object? sender, ScrolledBackEventArgs e) => Dispatch(() =>
    {
        if (_disposed) return;
        ScrollOffset = e.ScrollOffset;
        IsScrolledBack = e.IsScrolledBack;
        HasNewOutputWhileScrolledBack = e.HasNewOutput;
        RefreshScrollMetricsOnUi();
    });

    private void OnTerminalResized(object? sender, TerminalResizedEventArgs e) => Dispatch(() =>
    {
        if (_disposed) return;
        Columns = e.Columns;
        Rows = e.Rows;
        RefreshScrollMetricsOnUi();
    });

    private void OnFontSizeChanged(object? sender, double size) => Dispatch(() =>
    {
        if (_disposed) return;
        OnPropertyChanged(nameof(FontSizeText));
    });

    private void OnUserInputGenerated(object? sender, byte[] bytes)
    {
        if (!_disposed)
        {
            UserInputBroadcastCandidate?.Invoke(this, bytes);
        }
    }

    private void OnTextCopied(object? sender, string text) => Dispatch(ShowCopiedNotice);

    private void ShowCopiedNotice()
    {
        if (_disposed) return;

        var previous = _copiedNoticeCts;
        var current = new CancellationTokenSource();
        _copiedNoticeCts = current;

        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            previous.Dispose();
        }

        CopiedNotice = "已复制";
        _ = ClearCopiedNoticeAfterDelayAsync(current, current.Token);
    }

    private async Task ClearCopiedNoticeAfterDelayAsync(CancellationTokenSource cts, CancellationToken token)
    {
        try
        {
            await Task.Delay(1400, token).ConfigureAwait(false);
            if (!token.IsCancellationRequested && !_disposed)
            {
                Dispatch(() =>
                {
                    if (!_disposed && ReferenceEquals(_copiedNoticeCts, cts) && !token.IsCancellationRequested)
                    {
                        CopiedNotice = string.Empty;
                    }
                });
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private void RefreshScrollMetricsOnUi()
    {
        int sb = TerminalControl.ScrollbackCount;
        if (_lastScrollbackCount != sb)
        {
            _lastScrollbackCount = sb;
            OnPropertyChanged(nameof(ScrollbackCount));
        }

        int vr = TerminalControl.ViewportRows;
        if (_lastViewportRows != vr)
        {
            _lastViewportRows = vr;
            OnPropertyChanged(nameof(ViewportRows));
        }
    }

    private void OnTransportStatusChanged(object? sender, TerminalTransportStatusChangedEventArgs e)
    {
        Dispatch(() =>
        {
            if (_disposed) return;
            TransportStatus = e.Status;
            if (!string.IsNullOrWhiteSpace(e.Message))
            {
                StatusMessage = e.Message;
            }
            if (_transport is not null)
            {
                RouteLabel = _transport.RouteLabel;
            }

            if (e.Status == TerminalTransportStatus.Connected)
            {
                HasConnectionError = false;
                ConnectionErrorMessage = string.Empty;
            }
            else if (e.Status == TerminalTransportStatus.Failed)
            {
                string cleanMsg = SshOutputSanitizer.CleanSingleLine(e.Message ?? string.Empty);
                ConnectionErrorMessage = string.IsNullOrWhiteSpace(cleanMsg) ? "终端连接已中断。" : cleanMsg;
                HasConnectionError = true;
            }
        });
    }

    private void OnTransportRttUpdated(object? sender, int rttMs)
    {
        Dispatch(() =>
        {
            if (_disposed) return;
            RttMs = rttMs;
            Host.UpdateRtt(rttMs);
        });
    }

    private void OnHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(HostItemViewModel.DisplayName))
        {
            OnPropertyChanged(nameof(TabTitle));
        }
    }

    private void UpdateSpinnerTimer()
    {
        bool needSpin = !_disposed && (IsBusy || IsConnecting);
        if (needSpin && !_spinnerTimer.IsEnabled)
        {
            _spinnerTimer.Start();
        }
        else if (!needSpin && _spinnerTimer.IsEnabled)
        {
            _spinnerTimer.Stop();
        }
    }

    private void NotifyPendingPasteChanged()
    {
        OnPropertyChanged(nameof(HasPendingMultilinePaste));
        OnPropertyChanged(nameof(PendingPasteLineCount));
        OnPropertyChanged(nameof(PendingPastePreview));
    }

    private async Task DisconnectTransportAsync()
    {
        if (_connectCts is not null)
        {
            try { await _connectCts.CancelAsync().ConfigureAwait(false); } catch { }
            _connectCts.Dispose();
            _connectCts = null;
        }

        var old = _transport;
        _transport = null;
        if (old is not null)
        {
            old.StatusChanged -= OnTransportStatusChanged;
            old.RttUpdated -= OnTransportRttUpdated;
            Dispatch(() => TerminalControl.DetachTransport());
            try { await old.DisconnectAsync().ConfigureAwait(false); } catch { }
            try { await old.DisposeAsync().ConfigureAwait(false); } catch { }
        }
    }

    private void Dispatch(Action action)
    {
        if (_dispatcher.CheckAccess())
        {
            action();
        }
        else
        {
            _dispatcher.BeginInvoke(action);
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;

        Host.PropertyChanged -= OnHostPropertyChanged;
        UnwireControlEvents();

        var copiedCts = _copiedNoticeCts;
        _copiedNoticeCts = null;
        if (copiedCts is not null)
        {
            try { await copiedCts.CancelAsync().ConfigureAwait(false); } catch { }
            copiedCts.Dispose();
        }

        Dispatch(() =>
        {
            _spinnerTimer.Stop();
            _spinnerTimer.Tick -= OnSpinnerTimerTick;
        });

        await DisconnectTransportAsync().ConfigureAwait(false);
    }

    private bool SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}
