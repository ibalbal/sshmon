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
using SSHMon.Core.Models;
using SSHMon.Core.Security;
using SSHMon.Core.Ssh;
using SSHMon.Terminal.Controls;
using SSHMon.Terminal.Engine;
using SSHMon.Terminal.State;
using SSHMon.Terminal.Transport;
using TermSshOptions = SSHMon.Terminal.Transport.SshConnectionOptions;

namespace SSHMon.App.ViewModels;

/// <summary>
/// Represents a single interactive terminal tab owning a pure-native <see cref="NativeTerminalControl"/>,
/// an auto-selected <see cref="ITerminalTransport"/> (Demo / MeshPeerSelf / SSH+Jump),
/// activity state machine, OSC 7/prompt directory tracker, OSC 9;4 progress bar,
/// background completion checkmark, RTT telemetry, search state, and multiline paste guard.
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
    private MultilinePasteEventArgs? _pendingMultilinePaste;
    private TerminalTransportStatus _transportStatus = TerminalTransportStatus.Disconnected;
    private string _statusMessage = "未连接";
    private string _routeLabel = "准备中";
    private int? _rttMs;
    private int _columns = 80;
    private int _rows = 24;
    private bool _isActive;
    private bool _isSecondaryVisible;
    private bool _isScrolledBack;
    private bool _hasNewOutputWhileScrolledBack;
    private bool _isSearchOpen;
    private string _searchQuery = string.Empty;
    private bool _searchCaseSensitive;
    private string _searchMatchSummary = string.Empty;
    private string _copiedNotice = string.Empty;
    private int _spinnerFrameIndex;
    private bool _disposed;

    public event PropertyChangedEventHandler? PropertyChanged;
    public event Action<TerminalTabViewModel, string>? DirectoryChanged;
    public event Action<TerminalTabViewModel, byte[]>? UserInputBroadcastCandidate;

    public Guid TabId { get; } = Guid.NewGuid();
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
        Func<string>? meshControlEndpointProvider = null)
    {
        Host = host ?? throw new ArgumentNullException(nameof(host));
        IsDemo = isDemo;
        _jumpChannelProvider = jumpChannelProvider;
        _sshOptionsResolver = sshOptionsResolver;
        _meshControlEndpointProvider = meshControlEndpointProvider;
        _dispatcher = Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;

        TerminalControl = new NativeTerminalControl
        {
            Theme = theme,
            CopyOnSelect = copyOnSelect,
            RightClickPaste = rightClickPaste,
            ConfirmMultilinePaste = confirmMultilinePaste,
            AllowOsc52Clipboard = allowOsc52
        };
        TerminalControl.DirectoryTracker.Username = host.Server.Username;

        WireControlEvents();

        _spinnerTimer = new DispatcherTimer(DispatcherPriority.Background, _dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(110)
        };
        _spinnerTimer.Tick += (_, _) =>
        {
            if (IsBusy || IsConnecting)
            {
                _spinnerFrameIndex = (_spinnerFrameIndex + 1) % SpinnerFrames.Length;
                OnPropertyChanged(nameof(SpinnerGlyph));
            }
        };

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
            }
        }
    }

    public string RttText => _rttMs.HasValue ? $"{_rttMs.Value}ms" : (IsDemo ? "6ms" : "--");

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

    public bool IsScrolledBack
    {
        get => _isScrolledBack;
        private set => SetField(ref _isScrolledBack, value);
    }

    public bool HasNewOutputWhileScrolledBack
    {
        get => _hasNewOutputWhileScrolledBack;
        private set => SetField(ref _hasNewOutputWhileScrolledBack, value);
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

            int cols = Math.Max(40, TerminalControl.Buffer.Columns);
            int rows = Math.Max(12, TerminalControl.Buffer.Rows);
            await transport.ConnectAsync(cols, rows, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            Dispatch(() =>
            {
                TransportStatus = TerminalTransportStatus.Ended;
                StatusMessage = "连接已取消";
                ActivityState.SetStatus(TerminalSessionStatus.Ended);
            });
        }
        catch (Exception ex)
        {
            string cleanMsg = SSHMon.Core.Collectors.SshOutputSanitizer.CleanSingleLine(ex.Message);
            Dispatch(() =>
            {
                TransportStatus = TerminalTransportStatus.Failed;
                StatusMessage = cleanMsg;
                ActivityState.SetStatus(TerminalSessionStatus.Failed);
                TerminalControl.Feed($"\r\n\x1b[1;31m[连接失败]\x1b[0m {cleanMsg}\r\n");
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
        bool allowOsc52)
    {
        Dispatch(() =>
        {
            TerminalControl.Theme = theme;
            TerminalControl.CopyOnSelect = copyOnSelect;
            TerminalControl.RightClickPaste = rightClickPaste;
            TerminalControl.ConfirmMultilinePaste = confirmMultilinePaste;
            TerminalControl.AllowOsc52Clipboard = allowOsc52;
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
            _ = SendRawBytesAsync("\x0C"u8.ToArray());
        });
    }

    public void ScrollToBottom() => Dispatch(() => TerminalControl.ScrollToBottom());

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
        TerminalControl.ActivityState.StateChanged += (_, _) => Dispatch(() =>
        {
            OnPropertyChanged(nameof(TabTitle));
            OnPropertyChanged(nameof(IsBusy));
            OnPropertyChanged(nameof(HasUnreadCompletion));
            OnPropertyChanged(nameof(HasUnreadOutput));
            OnPropertyChanged(nameof(BellActive));
            OnPropertyChanged(nameof(StatusTone));
            OnPropertyChanged(nameof(ProgressState));
            OnPropertyChanged(nameof(ProgressPercent));
            OnPropertyChanged(nameof(HasProgressBar));
            OnPropertyChanged(nameof(IsProgressIndeterminate));
            OnPropertyChanged(nameof(ProgressFraction));
            UpdateSpinnerTimer();
        });

        TerminalControl.ProgressReported += (_, _) => Dispatch(() =>
        {
            OnPropertyChanged(nameof(ProgressState));
            OnPropertyChanged(nameof(ProgressPercent));
            OnPropertyChanged(nameof(HasProgressBar));
            OnPropertyChanged(nameof(IsProgressIndeterminate));
            OnPropertyChanged(nameof(ProgressFraction));
        });

        TerminalControl.DirectoryTracker.DirectoryChanged += (_, e) => Dispatch(() =>
        {
            OnPropertyChanged(nameof(CurrentDirectory));
            OnPropertyChanged(nameof(CompactDirectory));
            OnPropertyChanged(nameof(TabSubtitle));
            DirectoryChanged?.Invoke(this, e.Directory);
        });

        TerminalControl.MultilinePasteRequested += (_, e) => Dispatch(() =>
        {
            _pendingMultilinePaste = e;
            NotifyPendingPasteChanged();
        });

        TerminalControl.ScrolledBackChanged += (_, e) => Dispatch(() =>
        {
            IsScrolledBack = e.IsScrolledBack;
            HasNewOutputWhileScrolledBack = e.HasNewOutput;
        });

        TerminalControl.TerminalResized += (_, e) => Dispatch(() =>
        {
            Columns = e.Columns;
            Rows = e.Rows;
        });

        TerminalControl.FontSizeChanged += (_, _) => Dispatch(() =>
        {
            OnPropertyChanged(nameof(FontSizeText));
        });

        TerminalControl.UserInputGenerated += (_, bytes) =>
        {
            UserInputBroadcastCandidate?.Invoke(this, bytes);
        };

        TerminalControl.TextCopied += (_, _) => Dispatch(async () =>
        {
            CopiedNotice = "已复制";
            await Task.Delay(1400);
            if (CopiedNotice == "已复制")
            {
                CopiedNotice = string.Empty;
            }
        });
    }

    private void OnTransportStatusChanged(object? sender, TerminalTransportStatusChangedEventArgs e)
    {
        Dispatch(() =>
        {
            TransportStatus = e.Status;
            if (!string.IsNullOrWhiteSpace(e.Message))
            {
                StatusMessage = e.Message;
            }
            if (_transport is not null)
            {
                RouteLabel = _transport.RouteLabel;
            }
        });
    }

    private void OnTransportRttUpdated(object? sender, int rttMs)
    {
        Dispatch(() =>
        {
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
        bool needSpin = IsBusy || IsConnecting;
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
        Dispatch(() => _spinnerTimer.Stop());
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
