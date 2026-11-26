using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.Core.Alerts;
using SSHMon.Core.Collectors;
using SSHMon.Core.Demo;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;
using SSHMon.Core.Persistence;
using SSHMon.Core.Security;
using SSHMon.Core.Ssh;
using SSHMon.Terminal.Controls;
using SSHMon.Terminal.State;
using CoreSshOptions = SSHMon.Core.Ssh.SshConnectionOptions;
using TermSshOptions = SSHMon.Terminal.Transport.SshConnectionOptions;

namespace SSHMon.App.ViewModels;

/// <summary>
/// Central application state hub implementing <see cref="IAppShellBridge"/> for the main
/// <c>WorkspaceWindow</c>, all Desktop Residency windows, and Win11 SettingsCard Admin views.
/// </summary>
public sealed class AppViewModel : IAppShellBridge, IAsyncDisposable
{
    private sealed class MonitorSlot
    {
        public CancellationTokenSource Cts { get; } = new();
        public ReconnectPolicy Policy { get; } = new();
        public SshMonitorRunner? SshRunner { get; set; }
        public MeshPeerMonitorRunner? MeshRunner { get; set; }
    }

    private readonly Dispatcher _dispatcher;
    private readonly AppSettingsStore _settingsStore;
    private readonly HistoryStore _historyStore;
    private readonly AlertEvaluator _alertEvaluator;
    private readonly WindowsCredentialStore _credentialStore;
    private readonly KnownHostsStore _knownHostsStore;
    private readonly HandshakeLimiter _handshakeLimiter;
    private readonly SshConnectionFactory _sshFactory;
    private readonly MeshDaemonController _meshController;
    private readonly DemoFleetService _demoFleet;
    private readonly PowerAndNetworkWatcher _powerWatcher;
    private readonly ConcurrentDictionary<Guid, MonitorSlot> _monitorSlots = new();
    private readonly ConcurrentDictionary<Guid, string> _ephemeralPasswords = new();
    private readonly SemaphoreSlim _interactionLock = new(1, 1);
    private readonly object _hostSnapshotLock = new();
    private readonly object _tabSnapshotLock = new();

    private List<HostItemViewModel> _hostSnapshot = [];
    private List<TerminalTabViewModel> _tabSnapshot = [];

    private AppSettings _settings;
    private bool _isDemoMode;
    private bool _isDarkTheme = true;
    private AppThemeMode _themeMode = AppThemeMode.Dark;
    private string _selectedTerminalThemeId = TerminalThemes.AdaptiveThemeId;
    private string _terminalFontFamily = NativeTerminalFontResolver.AutoFontId;
    private double _terminalFontSize = NativeTerminalFontResolver.DefaultFontSize;
    private bool _copyOnSelect = true;
    private bool _rightClickPaste = true;
    private bool _confirmMultilinePaste = true;
    private bool _allowOsc52Clipboard = true;
    private bool _altAsMetaKey = true;
    private bool _autoReconnect = true;
    private bool _antiIdleEnabled = true;
    private bool _launchAtStartup;
    private bool _globalHotKeyEnabled = true;
    private bool _taskbarCompanionEnabled = true;
    private bool _edgeDrawerEnabled = true;
    private string _edgeDrawerDockMode = "OuterRight";
    private bool _carouselEnabled = true;
    private int _carouselIntervalSeconds = 5;
    private IReadOnlyList<WorkspaceColumn> _workspaceColumnOrderList = WorkspaceColumnOrder.DefaultOrder;
    private bool _clickThroughEnabled;
    private bool _preventSleepEnabled;
    private bool _cloudSyncEnabled = true;
    private bool _sshDirectBypassTun = true;
    private bool _isSftpVisible;
    private bool _saveFailureToastSent;
    private bool _systemThemeHooked;

    private MeshDaemonStatus? _meshStatus;
    private string _backupStatusMessage = string.Empty;
    private int _detachedCount;
    private HostItemViewModel? _selectedHost;
    private TerminalTabViewModel? _activeTab;
    private TerminalTabViewModel? _secondaryTab;
    private bool _isSplitView;
    private bool _isBroadcastMode;
    private bool _disposed;

    public event PropertyChangedEventHandler? PropertyChanged;

    // Shell / Desktop Residency bridge events wired by App.xaml.cs
    public event Action? OnShowFlyoutCenter;
    public event Action? OnToggleDesktopResidency;
    public event Action<Guid>? OnShowDetachedWidget;
    public event Action? OnCollectDetached;
    public event Action? OnRestoreClickThrough;
    public event Action? OnResetPositions;
    public event Action<string, string>? OnSendToast;
    public event Action? OnExitRequested;
    public event Action<Guid?, bool, bool>? OnOpenWorkspace;
    public event Action<string>? OnOpenAdminSection;
    public event Action<AppThemeMode, bool>? OnThemeApplied;
    public event Action<bool>? OnGlobalHotKeyChanged;
    public event Action<bool>? OnTaskbarCompanionChanged;
    public event Action<bool>? OnEdgeDrawerChanged;
    public event Action<string>? OnEdgeDrawerDockModeChanged;
    public event Action<bool>? OnClickThroughChanged;

    // Dialog hooks set by App.xaml.cs (owner-resolving) or WorkspaceWindow
    public Func<SshAuthenticationRequest, Task<SshAuthenticationResponse>>? InteractiveAuthPromptHandler { get; set; }
    public Func<ServerDefinition?, string?, Task<(ServerDefinition Server, string? Password, bool Remember, bool ConnectNow, bool CompactWidget)?>>? ServerEditorHandler { get; set; }

    public AppViewModel()
    {
        _dispatcher = Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
        _settingsStore = new AppSettingsStore();
        _settings = _settingsStore.Load();
        if (_settingsStore.LastLoadFailed)
        {
            _backupStatusMessage = $"配置文件读取异常，已保留原文件与备份：{_settingsStore.LastLoadError ?? "请检查 settings.json"}";
        }

        _historyStore = new HistoryStore();
        _alertEvaluator = new AlertEvaluator(AlertRule.FromConfig(_settings.AlertRules));
        _credentialStore = new WindowsCredentialStore(new DpapiCredentialStore());
        _knownHostsStore = new KnownHostsStore();
        _knownHostsStore.EnsurePrepared();
        _handshakeLimiter = HandshakeLimiter.Shared;
        _sshFactory = new SshConnectionFactory(_credentialStore, _knownHostsStore, _handshakeLimiter);
        _meshController = new MeshDaemonController();
        _demoFleet = new DemoFleetService();
        _powerWatcher = new PowerAndNetworkWatcher();

        SftpPane = new SftpPaneViewModel();

        // Hydrate all persisted preferences BEFORE any window is constructed (eliminates theme flash!)
        _themeMode = _settings.DefaultPanelPreferences.Appearance;
        _isDarkTheme = ResolveIsDarkTheme(_themeMode);
        _selectedTerminalThemeId = TerminalThemes.GetById(_settings.TerminalThemeId).Id;
        _terminalFontFamily = string.IsNullOrWhiteSpace(_settings.TerminalFontFamily)
            ? NativeTerminalFontResolver.AutoFontId
            : _settings.TerminalFontFamily.Trim();
        _terminalFontSize = NativeTerminalFontResolver.ClampFontSize(_settings.TerminalFontSize);
        _copyOnSelect = _settings.CopyOnSelect;
        _rightClickPaste = _settings.RightClickPaste;
        _confirmMultilinePaste = _settings.ConfirmMultilinePaste;
        _allowOsc52Clipboard = _settings.AllowOsc52Clipboard;
        _altAsMetaKey = _settings.AltAsMetaKey;
        _autoReconnect = _settings.AutoReconnect;
        _antiIdleEnabled = _settings.AntiIdleEnabled;
        _globalHotKeyEnabled = _settings.GlobalHotKeyEnabled;
        _taskbarCompanionEnabled = _settings.TaskbarCompanionEnabled;
        _edgeDrawerEnabled = _settings.EdgeDrawerEnabled;
        _edgeDrawerDockMode = NormalizeEdgeDockMode(_settings.EdgeDrawerDockMode);
        _carouselEnabled = _settings.DockPreferences.CarouselEnabled;
        _carouselIntervalSeconds = Math.Clamp((int)Math.Round(_settings.DockPreferences.CarouselInterval), 2, 60);
        _workspaceColumnOrderList = WorkspaceColumnOrder.Normalize(_settings.DefaultPanelPreferences.WorkspaceColumnOrderList);
        _cloudSyncEnabled = _settings.CloudSnapshotSyncEnabled;
        _preventSleepEnabled = _settings.PreventSleepWhenConnector;
        _sshDirectBypassTun = _settings.SshDirectBypassTun;

        if (OperatingSystem.IsWindows())
        {
            _launchAtStartup = new StartupRegistryService().IsEnabled();
            SystemEvents.UserPreferenceChanged += OnSystemUserPreferenceChanged;
            _systemThemeHooked = true;
        }

        HostItems.CollectionChanged += (_, _) => UpdateHostSnapshot();
        Tabs.CollectionChanged += (_, _) => UpdateTabSnapshot();

        WireCoreEvents();
    }

    // -------------------------------------------------------------------------
    // Collections & Workspace State
    // -------------------------------------------------------------------------

    public ObservableCollection<IHostCardState> Hosts { get; } = [];
    public ObservableCollection<HostItemViewModel> HostItems { get; } = [];
    public ObservableCollection<JumpChannel> JumpChannels { get; } = [];
    public ObservableCollection<AlertTimelineItem> AlertEvents { get; } = [];
    public ObservableCollection<TerminalTabViewModel> Tabs { get; } = [];
    public SftpPaneViewModel SftpPane { get; }

    public bool IsSftpVisible
    {
        get => _isSftpVisible;
        set => SetSftpVisible(value);
    }

    public void SetSftpVisible(bool visible)
    {
        bool changed = SetField(ref _isSftpVisible, visible, nameof(IsSftpVisible));
        if (visible && SelectedHost is { } h)
        {
            if (changed || SftpPane.ActiveHost?.Id != h.Id || !SftpPane.IsConnected)
            {
                _ = SyncSftpToHostAsync(h, ActiveTab?.Host.Id == h.Id ? ActiveTab.CurrentDirectory : null);
            }
        }
    }

    public HostItemViewModel? SelectedHost
    {
        get => _selectedHost;
        set
        {
            if (SetField(ref _selectedHost, value) && value is not null && _isSftpVisible)
            {
                _ = SyncSftpToHostAsync(value, ActiveTab?.Host.Id == value.Id ? ActiveTab.CurrentDirectory : null);
            }
        }
    }

    public TerminalTabViewModel? ActiveTab
    {
        get => _activeTab;
        set
        {
            if (ReferenceEquals(_activeTab, value)) return;
            if (_activeTab is not null)
            {
                _activeTab.IsActive = false;
            }
            _activeTab = value;
            if (_activeTab is not null)
            {
                _activeTab.IsActive = true;
                if (ReferenceEquals(_secondaryTab, _activeTab))
                {
                    SecondaryTab = Tabs.FirstOrDefault(t => t.OwnerWindowId == Guid.Empty && !ReferenceEquals(t, _activeTab));
                }
                SelectedHost = _activeTab.Host;
            }
            OnPropertyChanged();
            OnPropertyChanged(nameof(HasTabs));
            OnPropertyChanged(nameof(HasActiveNonDemoTerminals));
        }
    }

    public TerminalTabViewModel? SecondaryTab
    {
        get => _secondaryTab;
        set
        {
            if (ReferenceEquals(_secondaryTab, value)) return;
            if (_secondaryTab is not null)
            {
                _secondaryTab.IsSecondaryVisible = false;
            }
            _secondaryTab = value;
            if (_secondaryTab is not null)
            {
                _secondaryTab.IsSecondaryVisible = _isSplitView;
            }
            OnPropertyChanged();
        }
    }

    public bool IsSplitView
    {
        get => _isSplitView;
        set
        {
            if (SetField(ref _isSplitView, value))
            {
                if (_isSplitView && _secondaryTab is null)
                {
                    SecondaryTab = Tabs.FirstOrDefault(t => t.OwnerWindowId == Guid.Empty && !ReferenceEquals(t, _activeTab));
                }
                if (_secondaryTab is not null)
                {
                    _secondaryTab.IsSecondaryVisible = _isSplitView;
                }
            }
        }
    }

    public bool IsBroadcastMode
    {
        get => _isBroadcastMode;
        set => SetField(ref _isBroadcastMode, value);
    }

    public bool HasTabs => Tabs.Count > 0;
    public bool HasActiveNonDemoTerminals => GetTabSnapshot().Any(t => !t.IsDemo && (t.IsConnected || t.IsConnecting));

    public bool HasActiveNonDemoTerminalsForWindow(Guid ownerWindowId) =>
        GetTabSnapshot().Any(t => t.OwnerWindowId == ownerWindowId && !t.IsDemo && (t.IsConnected || t.IsConnecting));

    // -------------------------------------------------------------------------
    // IAppShellBridge Properties
    // -------------------------------------------------------------------------

    public bool IsDemoMode
    {
        get => _isDemoMode;
        private set
        {
            if (SetField(ref _isDemoMode, value))
            {
                OnPropertyChanged(nameof(IsEmptyRealFleet));
                NotifyAccountProperties();
            }
        }
    }

    public bool IsDarkTheme
    {
        get => _isDarkTheme;
        private set => SetField(ref _isDarkTheme, value);
    }

    public AppThemeMode ThemeMode
    {
        get => _themeMode;
        set
        {
            if (_themeMode != value)
            {
                ApplyTheme(value);
            }
        }
    }

    public string SelectedTerminalThemeId
    {
        get => _selectedTerminalThemeId;
        set
        {
            string normalized = TerminalThemes.GetById(value).Id;
            if (SetField(ref _selectedTerminalThemeId, normalized))
            {
                PersistSettings(s => s with { TerminalThemeId = normalized });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public string TerminalFontFamily
    {
        get => _terminalFontFamily;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value)
                ? NativeTerminalFontResolver.AutoFontId
                : value.Trim();
            if (SetField(ref _terminalFontFamily, normalized))
            {
                PersistSettings(s => s with { TerminalFontFamily = normalized });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public double TerminalFontSize
    {
        get => _terminalFontSize;
        set
        {
            double clamped = NativeTerminalFontResolver.ClampFontSize(value);
            if (Math.Abs(_terminalFontSize - clamped) > 0.01)
            {
                _terminalFontSize = clamped;
                OnPropertyChanged();
                PersistSettings(s => s with { TerminalFontSize = clamped });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool CopyOnSelect
    {
        get => _copyOnSelect;
        set
        {
            if (SetField(ref _copyOnSelect, value))
            {
                PersistSettings(s => s with { CopyOnSelect = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool RightClickPaste
    {
        get => _rightClickPaste;
        set
        {
            if (SetField(ref _rightClickPaste, value))
            {
                PersistSettings(s => s with { RightClickPaste = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool ConfirmMultilinePaste
    {
        get => _confirmMultilinePaste;
        set
        {
            if (SetField(ref _confirmMultilinePaste, value))
            {
                PersistSettings(s => s with { ConfirmMultilinePaste = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool AllowOsc52Clipboard
    {
        get => _allowOsc52Clipboard;
        set
        {
            if (SetField(ref _allowOsc52Clipboard, value))
            {
                PersistSettings(s => s with { AllowOsc52Clipboard = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool AltAsMetaKey
    {
        get => _altAsMetaKey;
        set
        {
            if (SetField(ref _altAsMetaKey, value))
            {
                PersistSettings(s => s with { AltAsMetaKey = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool AutoReconnect
    {
        get => _autoReconnect;
        set
        {
            if (SetField(ref _autoReconnect, value))
            {
                PersistSettings(s => s with { AutoReconnect = value });
            }
        }
    }

    public bool AntiIdleEnabled
    {
        get => _antiIdleEnabled;
        set
        {
            if (SetField(ref _antiIdleEnabled, value))
            {
                PersistSettings(s => s with { AntiIdleEnabled = value });
                PushTerminalSettingsToAllTabs();
            }
        }
    }

    public bool LaunchAtStartup
    {
        get => _launchAtStartup;
        set
        {
            if (_launchAtStartup == value) return;
            if (OperatingSystem.IsWindows())
            {
                new StartupRegistryService().SetEnabled(value);
            }
            SetField(ref _launchAtStartup, value);
        }
    }

    public bool GlobalHotKeyEnabled
    {
        get => _globalHotKeyEnabled;
        set
        {
            if (SetField(ref _globalHotKeyEnabled, value))
            {
                PersistSettings(s => s with { GlobalHotKeyEnabled = value });
                OnGlobalHotKeyChanged?.Invoke(value);
            }
        }
    }

    public bool TaskbarCompanionEnabled
    {
        get => _taskbarCompanionEnabled;
        set
        {
            if (SetField(ref _taskbarCompanionEnabled, value))
            {
                PersistSettings(s => s with { TaskbarCompanionEnabled = value });
                OnTaskbarCompanionChanged?.Invoke(value);
            }
        }
    }

    public bool EdgeDrawerEnabled
    {
        get => _edgeDrawerEnabled;
        set
        {
            if (SetField(ref _edgeDrawerEnabled, value))
            {
                PersistSettings(s => s with { EdgeDrawerEnabled = value });
                OnEdgeDrawerChanged?.Invoke(value);
            }
        }
    }

    public string EdgeDrawerDockMode
    {
        get => _edgeDrawerDockMode;
        set
        {
            string normalized = NormalizeEdgeDockMode(value);
            if (SetField(ref _edgeDrawerDockMode, normalized))
            {
                PersistSettings(s => s with { EdgeDrawerDockMode = normalized });
                OnEdgeDrawerDockModeChanged?.Invoke(normalized);
            }
        }
    }

    public bool CarouselEnabled
    {
        get => _carouselEnabled;
        set
        {
            if (SetField(ref _carouselEnabled, value))
            {
                PersistSettings(s => s with { DockPreferences = s.DockPreferences with { CarouselEnabled = value } });
            }
        }
    }

    public int CarouselIntervalSeconds
    {
        get => _carouselIntervalSeconds;
        set
        {
            int clamped = Math.Clamp(value, 2, 60);
            if (SetField(ref _carouselIntervalSeconds, clamped))
            {
                PersistSettings(s => s with { DockPreferences = s.DockPreferences with { CarouselInterval = clamped } });
            }
        }
    }

    public IReadOnlyList<WorkspaceColumn> WorkspaceColumnOrderList
    {
        get => _workspaceColumnOrderList;
        set
        {
            var normalized = WorkspaceColumnOrder.Normalize(value);
            if (_workspaceColumnOrderList.SequenceEqual(normalized)) return;
            _workspaceColumnOrderList = normalized;
            OnPropertyChanged();
            PersistSettings(s => s with
            {
                DefaultPanelPreferences = s.DefaultPanelPreferences with { WorkspaceColumnOrderList = normalized }
            });
        }
    }

    public bool ClickThroughEnabled
    {
        get => _clickThroughEnabled;
        set
        {
            if (SetField(ref _clickThroughEnabled, value))
            {
                OnClickThroughChanged?.Invoke(value);
            }
        }
    }

    public bool PreventSleepEnabled
    {
        get => _preventSleepEnabled;
        set
        {
            if (SetField(ref _preventSleepEnabled, value))
            {
                _meshController.SetPreventSleepWhenConnector(value);
                PersistSettings(s => s with { PreventSleepWhenConnector = value });
            }
        }
    }

    public bool CloudSyncEnabled
    {
        get => _cloudSyncEnabled;
        set
        {
            if (SetField(ref _cloudSyncEnabled, value))
            {
                _meshController.SetCloudSnapshotSyncEnabled(value);
                PersistSettings(s => s with { CloudSnapshotSyncEnabled = value });
            }
        }
    }

    public bool SshDirectBypassTun
    {
        get => _sshDirectBypassTun;
        set
        {
            if (SetField(ref _sshDirectBypassTun, value))
            {
                PersistSettings(s => s with { SshDirectBypassTun = value });
            }
        }
    }

    public AlertRulesConfig AlertRules => _settings.AlertRules;

    public MeshDaemonStatus? MeshStatus
    {
        get => _meshStatus ?? (IsDemoMode ? _demoFleet.DemoMeshStatus : _meshController.Status);
        private set
        {
            if (SetField(ref _meshStatus, value))
            {
                NotifyAccountProperties();
            }
        }
    }

    public bool IsAccountLoggedIn => MeshStatus is { LoggedIn: true };

    public bool IsAccountSignalOnline => MeshStatus is { LoggedIn: true, SignalConnected: true };

    public string AccountDisplayName
    {
        get
        {
            var status = MeshStatus;
            if (status is not { LoggedIn: true })
            {
                return "登录 / 注册账号";
            }
            string raw = string.IsNullOrWhiteSpace(status.User?.Username) ? "已登录用户" : status.User!.Username.Trim();
            return raw.StartsWith('@') ? raw : "@" + raw;
        }
    }

    public string AccountSubtitle
    {
        get
        {
            var status = MeshStatus;
            if (status is not { LoggedIn: true })
            {
                return "Mesh 组网 · 跨端同步";
            }
            if (!status.SignalConnected)
            {
                return "信令重连中…";
            }
            int onlinePeers = status.Peers.Count(p => p.Node.Online);
            return $"组网在线 · {onlinePeers}/{status.Peers.Count} 节点";
        }
    }

    public string AccountInitial
    {
        get
        {
            var status = MeshStatus;
            if (status is not { LoggedIn: true }) return string.Empty;
            string raw = (status.User?.Username ?? "U").Trim().TrimStart('@');
            return string.IsNullOrEmpty(raw) ? "U" : raw[..1].ToUpperInvariant();
        }
    }

    public bool IsEmptyRealFleet => !IsDemoMode && HostItems.Count == 0;

    private void NotifyAccountProperties()
    {
        OnPropertyChanged(nameof(IsAccountLoggedIn));
        OnPropertyChanged(nameof(IsAccountSignalOnline));
        OnPropertyChanged(nameof(AccountDisplayName));
        OnPropertyChanged(nameof(AccountSubtitle));
        OnPropertyChanged(nameof(AccountInitial));
    }

    public string HistoryDatabasePath => _historyStore.DatabasePath;

    public string HistoryStatusSummary
    {
        get
        {
            try
            {
                if (File.Exists(_historyStore.DatabasePath))
                {
                    long bytes = new FileInfo(_historyStore.DatabasePath).Length;
                    return $"SQLite WAL 就绪 · 原始 24h / 汇总 7d · 体积 {HostItemViewModel.FormatBytes((ulong)Math.Max(0, bytes))}";
                }
            }
            catch { }
            return "SQLite WAL 就绪 · 原始 24h / 汇总 7d";
        }
    }

    public string BackupStatusMessage
    {
        get => _backupStatusMessage;
        private set => SetField(ref _backupStatusMessage, value);
    }

    public int OnlineCount => HostItems.Count(h => h.IsOnline);
    public int AlertCount => HostItems.Count(h => h.HasAlert || h.HostKeyChanged);
    public int DetachedCount
    {
        get => _detachedCount;
        private set => SetField(ref _detachedCount, value);
    }

    public void SetDetachedCount(int count) => Dispatch(() => DetachedCount = Math.Max(0, count));

    // -------------------------------------------------------------------------
    // Workspace & Floating Persistence Helpers
    // -------------------------------------------------------------------------

    public AppSettings GetSettingsSnapshot() => _settings;

    public void SaveWorkspaceLayout(
        double? left,
        double? top,
        double? width,
        double? height,
        bool maximized,
        double leftSidebarWidth,
        double rightMonitorWidth,
        double sftpPaneWidth,
        bool leftCollapsed,
        bool rightCollapsed,
        bool sftpOpen)
    {
        PersistSettings(s => s with
        {
            WorkspaceLeft = left,
            WorkspaceTop = top,
            WorkspaceWidth = width,
            WorkspaceHeight = height,
            WorkspaceMaximized = maximized,
            LeftSidebarWidth = leftSidebarWidth,
            RightMonitorWidth = rightMonitorWidth,
            SftpPaneWidth = sftpPaneWidth,
            LeftSidebarCollapsed = leftCollapsed,
            RightMonitorCollapsed = rightCollapsed,
            SftpPaneOpen = sftpOpen
        });
    }

    public void SaveTaskbarCompanionPosition(double? left, double? top)
    {
        PersistSettings(s => s with
        {
            TaskbarCompanionLeft = left,
            TaskbarCompanionTop = top
        });
    }

    public void SaveDetachedWidgetPlacement(Guid hostId, DetachedWidgetPlacement placement)
    {
        var clean = placement.Sanitize();
        PersistSettings(s =>
        {
            var dict = new Dictionary<Guid, DetachedWidgetPlacement>(s.DetachedWidgetStates)
            {
                [hostId] = clean
            };
            return s with { DetachedWidgetStates = dict };
        });
    }

    public DetachedWidgetPlacement? GetDetachedWidgetPlacement(Guid hostId) =>
        _settings.DetachedWidgetStates.TryGetValue(hostId, out var placement) ? placement : null;

    public void SetDetachedHostIds(IEnumerable<Guid> hostIds)
    {
        if (IsDemoMode) return;
        var list = hostIds.Distinct().ToList();
        PersistSettings(s => s with { DetachedHostIds = list });
    }

    // -------------------------------------------------------------------------
    // Lifecycle & Initialization
    // -------------------------------------------------------------------------

    public async Task InitializeAsync(bool forceDemo = false, string? deepLinkUri = null)
    {
        if (OperatingSystem.IsWindows())
        {
            try
            {
                var registrar = new UriProtocolRegistrar();
                if (!registrar.IsRegistered())
                {
                    registrar.Register();
                }
            }
            catch { }
        }

        _powerWatcher.Start();

        _meshController.SetCloudSnapshotSyncEnabled(_cloudSyncEnabled);
        _meshController.SetPreventSleepWhenConnector(_preventSleepEnabled);
        _meshController.SnapshotCollector = CollectMeshScalarSnapshots;

        if (_settingsStore.LastLoadFailed && !string.IsNullOrWhiteSpace(_backupStatusMessage))
        {
            OnSendToast?.Invoke("配置文件异常保护", _backupStatusMessage);
        }

        if (forceDemo)
        {
            await EnterDemoModeAsync().ConfigureAwait(false);
        }
        else
        {
            await EnterRealModeAsync().ConfigureAwait(false);
        }

        // Kick off non-blocking Mesh daemon status probe
        _ = Task.Run(async () =>
        {
            try
            {
                await _meshController.EnsureDaemonRunningAsync(silent: true).ConfigureAwait(false);
            }
            catch { }
        });

        if (!string.IsNullOrWhiteSpace(deepLinkUri))
        {
            await HandleDeepLinkAsync(deepLinkUri).ConfigureAwait(false);
        }
    }

    public async Task ToggleDemoModeAsync()
    {
        if (IsDemoMode)
        {
            await EnterRealModeAsync().ConfigureAwait(false);
        }
        else
        {
            await EnterDemoModeAsync().ConfigureAwait(false);
        }
    }

    private async Task EnterDemoModeAsync()
    {
        await StopAllRealMonitorsAsync().ConfigureAwait(false);
        await CloseAllTabsAsync().ConfigureAwait(false);

        HostItemViewModel? firstHost = null;
        await InvokeOnUiAsync(() =>
        {
            IsDemoMode = true;
            Hosts.Clear();
            HostItems.Clear();
            JumpChannels.Clear();

            foreach (var jc in _demoFleet.JumpChannels)
            {
                JumpChannels.Add(jc);
            }

            foreach (var srv in _demoFleet.Servers)
            {
                bool starred = srv.Name is "production-01" or "mysql-01";
                var vm = new HostItemViewModel(srv, BuildRouteSummary(srv, _demoFleet.JumpChannels), isStarred: starred);
                var snap = _demoFleet.GetLatestSnapshot(srv.Id);
                if (snap is not null)
                {
                    vm.ApplySnapshot(snap);
                    vm.UpdateRtt(srv.Name.Contains("mysql") ? 9 : srv.Name.Contains("worker") ? 14 : 6);
                }
                HostItems.Add(vm);
                Hosts.Add(vm);
            }

            firstHost = HostItems.FirstOrDefault();
            SelectedHost = firstHost;
            MeshStatus = _demoFleet.DemoMeshStatus;
            NotifyFleetCounts();
        }).ConfigureAwait(false);

        _demoFleet.Start();

        if (firstHost is not null)
        {
            await OpenTerminalTabAsync(firstHost.Id, focus: true).ConfigureAwait(false);
        }
    }

    private async Task EnterRealModeAsync()
    {
        _demoFleet.Stop();
        await CloseAllTabsAsync().ConfigureAwait(false);

        var orderedIds = _settings.DockPreferences.OrderedIds(_settings.Servers.Select(s => s.Id));
        var serverMap = _settings.Servers.ToDictionary(s => s.Id);

        await InvokeOnUiAsync(() =>
        {
            IsDemoMode = false;
            Hosts.Clear();
            HostItems.Clear();
            JumpChannels.Clear();

            foreach (var jc in _settings.JumpChannels)
            {
                JumpChannels.Add(jc);
            }

            foreach (var id in orderedIds)
            {
                if (!serverMap.TryGetValue(id, out var srv)) continue;
                bool starred = _settings.DockPreferences.Favorites.Contains(id);
                var vm = new HostItemViewModel(srv, BuildRouteSummary(srv, _settings.JumpChannels), isStarred: starred);
                HostItems.Add(vm);
                Hosts.Add(vm);
            }

            SelectedHost = HostItems.FirstOrDefault();
            MeshStatus = _meshController.Status;
            NotifyFleetCounts();
        }).ConfigureAwait(false);

        // Start monitoring configured real servers (rate-limited by HandshakeLimiter)
        foreach (var host in GetHostSnapshot())
        {
            _ = StartMonitoringAsync(host.Id);
        }
    }

    public async Task HandleDeepLinkAsync(string rawUri)
    {
        if (string.IsNullOrWhiteSpace(rawUri)) return;

        var parsedShare = MeshShareLinkParser.Parse(rawUri);
        if (parsedShare is not null)
        {
            OpenAdminSection("mesh");
            string serverUrl = parsedShare.ServerUrl ?? _settings.MeshServerUrl;
            var (ok, msg) = await RedeemMeshShareAsync(serverUrl, parsedShare.Code).ConfigureAwait(false);
            OnSendToast?.Invoke(ok ? "已兑换组网分享码" : "组网分享码兑换失败", msg);
            return;
        }

        if (Uri.TryCreate(rawUri, UriKind.Absolute, out var uri)
            && string.Equals(uri.Scheme, "sshmon", StringComparison.OrdinalIgnoreCase))
        {
            if (string.Equals(uri.Host, "host", StringComparison.OrdinalIgnoreCase))
            {
                string key = uri.AbsolutePath.Trim('/');
                var match = GetHostSnapshot().FirstOrDefault(h =>
                    h.Id.ToString("D").Equals(key, StringComparison.OrdinalIgnoreCase)
                    || h.DisplayName.Equals(key, StringComparison.OrdinalIgnoreCase));
                if (match is not null)
                {
                    OpenWorkspace(match.Id);
                    await OpenTerminalTabAsync(match.Id, focus: true).ConfigureAwait(false);
                }
            }
            else if (uri.Host is "mesh" or "jump" or "alerts" or "settings")
            {
                OpenAdminSection(uri.Host.ToLowerInvariant());
            }
        }
    }

    // -------------------------------------------------------------------------
    // Terminal Tabs, Multi-Window Ownership, Split View & Broadcast Input
    // -------------------------------------------------------------------------

    public async Task<TerminalTabViewModel?> OpenTerminalTabAsync(
        Guid hostId,
        bool focus = true,
        bool forceNewTab = false,
        Guid? ownerWindowId = null,
        string? initialDirectory = null)
    {
        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is null) return null;

        Guid resolvedOwner = ownerWindowId ?? Guid.Empty;

        if (!forceNewTab && string.IsNullOrWhiteSpace(initialDirectory))
        {
            var existing = GetTabSnapshot().FirstOrDefault(t => t.Host.Id == hostId && t.OwnerWindowId == resolvedOwner);
            if (existing is not null)
            {
                if (focus)
                {
                    Dispatch(() => ActivateTabForWindowOnUi(existing));
                }
                return existing;
            }
        }

        TerminalTabViewModel? tab = null;
        await InvokeOnUiAsync(() =>
        {
            var theme = TerminalThemes.Resolve(_selectedTerminalThemeId, _isDarkTheme);
            tab = new TerminalTabViewModel(
                host: host,
                isDemo: IsDemoMode,
                theme: theme,
                copyOnSelect: _copyOnSelect,
                rightClickPaste: _rightClickPaste,
                confirmMultilinePaste: _confirmMultilinePaste,
                allowOsc52: _allowOsc52Clipboard,
                jumpChannelProvider: () => host.Server.JumpChannelId is Guid jid
                    ? JumpChannels.FirstOrDefault(j => j.Id == jid)
                    : null,
                sshOptionsResolver: ResolveTerminalSshOptionsAsync,
                meshControlEndpointProvider: () => _meshController.ControlSocketPath,
                fontFamily: _terminalFontFamily,
                fontSize: _terminalFontSize,
                altAsMetaKey: _altAsMetaKey,
                keepAliveEnabled: _antiIdleEnabled,
                initialDirectory: initialDirectory)
            {
                OwnerWindowId = resolvedOwner
            };

            tab.DirectoryChanged += OnTabDirectoryChanged;
            tab.UserInputBroadcastCandidate += OnTabUserInputBroadcastCandidate;

            Tabs.Add(tab);

            if (resolvedOwner == Guid.Empty)
            {
                if (focus || ActiveTab is null)
                {
                    ActiveTab = tab;
                }
                else if (IsSplitView && SecondaryTab is null)
                {
                    SecondaryTab = tab;
                }
            }
            else if (focus || Tabs.Count(t => t.OwnerWindowId == resolvedOwner) == 1)
            {
                ActivateTabForWindowOnUi(tab);
            }

            OnPropertyChanged(nameof(HasTabs));
            OnPropertyChanged(nameof(HasActiveNonDemoTerminals));
        }).ConfigureAwait(false);

        if (tab is not null)
        {
            await tab.ConnectAsync().ConfigureAwait(false);
        }

        return tab;
    }

    public async Task CloseTerminalTabAsync(TerminalTabViewModel tab)
    {
        tab.DirectoryChanged -= OnTabDirectoryChanged;
        tab.UserInputBroadcastCandidate -= OnTabUserInputBroadcastCandidate;

        await InvokeOnUiAsync(() =>
        {
            int idx = Tabs.IndexOf(tab);
            if (idx < 0) return;

            Guid ownerId = tab.OwnerWindowId;
            bool wasActiveSecondaryWindowTab = ownerId != Guid.Empty && tab.IsActive;

            Tabs.RemoveAt(idx);

            if (ReferenceEquals(ActiveTab, tab))
            {
                var primaryTabs = Tabs.Where(t => t.OwnerWindowId == Guid.Empty).ToList();
                ActiveTab = primaryTabs.Count > 0
                    ? primaryTabs[Math.Min(idx, primaryTabs.Count - 1)]
                    : null;
            }
            if (ReferenceEquals(SecondaryTab, tab))
            {
                SecondaryTab = Tabs.FirstOrDefault(t => t.OwnerWindowId == Guid.Empty && !ReferenceEquals(t, ActiveTab));
                if (SecondaryTab is null)
                {
                    IsSplitView = false;
                }
            }

            if (wasActiveSecondaryWindowTab)
            {
                var nextOwned = Tabs.FirstOrDefault(t => t.OwnerWindowId == ownerId);
                if (nextOwned is not null)
                {
                    ActivateTabForWindowOnUi(nextOwned);
                }
            }

            OnPropertyChanged(nameof(HasTabs));
            OnPropertyChanged(nameof(HasActiveNonDemoTerminals));
        }).ConfigureAwait(false);

        await tab.DisposeAsync().ConfigureAwait(false);
    }

    public async Task CloseOtherTabsAsync(TerminalTabViewModel keepTab, Guid? ownerWindowId = null)
    {
        Guid targetOwner = ownerWindowId ?? keepTab.OwnerWindowId;
        var toClose = GetTabSnapshot()
            .Where(t => t.OwnerWindowId == targetOwner && !ReferenceEquals(t, keepTab))
            .ToList();

        foreach (var tab in toClose)
        {
            await CloseTerminalTabAsync(tab).ConfigureAwait(false);
        }

        Dispatch(() => ActivateTabForWindowOnUi(keepTab));
    }

    public async Task CloseTabsForWindowAsync(Guid ownerWindowId)
    {
        var ownedTabs = GetTabSnapshot()
            .Where(t => t.OwnerWindowId == ownerWindowId)
            .ToList();

        foreach (var tab in ownedTabs)
        {
            await CloseTerminalTabAsync(tab).ConfigureAwait(false);
        }
    }

    public async Task CloseAllTabsAsync()
    {
        var snapshot = GetTabSnapshot();
        foreach (var tab in snapshot)
        {
            await CloseTerminalTabAsync(tab).ConfigureAwait(false);
        }
    }

    public async Task ToggleSplitViewAsync()
    {
        if (IsSplitView)
        {
            Dispatch(() => IsSplitView = false);
            return;
        }

        TerminalTabViewModel? other = GetTabSnapshot()
            .FirstOrDefault(t => t.OwnerWindowId == Guid.Empty && !ReferenceEquals(t, ActiveTab));
        if (other is null)
        {
            // Open a second terminal tab automatically for immediate split-pane productivity
            var hosts = GetHostSnapshot();
            var secondHost = hosts.FirstOrDefault(h => h.Id != ActiveTab?.Host.Id) ?? ActiveTab?.Host ?? hosts.FirstOrDefault();
            if (secondHost is not null)
            {
                other = await OpenTerminalTabAsync(secondHost.Id, focus: false, forceNewTab: true, ownerWindowId: Guid.Empty).ConfigureAwait(false);
            }
        }

        Dispatch(() =>
        {
            SecondaryTab = other;
            IsSplitView = other is not null;
        });
    }

    public void ToggleBroadcastMode() => Dispatch(() => IsBroadcastMode = !IsBroadcastMode);

    public void ToggleStarHost(Guid hostId)
    {
        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is null) return;

        host.IsStarred = !host.IsStarred;
        if (!IsDemoMode)
        {
            PersistSettings(s =>
            {
                var favs = new HashSet<Guid>(s.DockPreferences.Favorites);
                if (host.IsStarred) favs.Add(hostId);
                else favs.Remove(hostId);
                return s with { DockPreferences = s.DockPreferences with { Favorites = favs } };
            });
        }
    }

    private void ActivateTabForWindowOnUi(TerminalTabViewModel tab)
    {
        if (tab.OwnerWindowId == Guid.Empty)
        {
            ActiveTab = tab;
            return;
        }

        foreach (var other in Tabs)
        {
            if (other.OwnerWindowId == tab.OwnerWindowId && !ReferenceEquals(other, tab) && other.IsActive)
            {
                other.IsActive = false;
            }
        }
        tab.IsActive = true;
    }

    private void OnTabDirectoryChanged(TerminalTabViewModel tab, string directory)
    {
        if (_isSftpVisible && ReferenceEquals(tab, ActiveTab) && SftpPane.ActiveHost?.Id == tab.Host.Id)
        {
            _ = SftpPane.FollowDirectoryIfEnabledAsync(directory);
        }
    }

    private void OnTabUserInputBroadcastCandidate(TerminalTabViewModel source, byte[] bytes)
    {
        if (!IsBroadcastMode || bytes.Length == 0) return;

        foreach (var tab in GetTabSnapshot())
        {
            if (ReferenceEquals(tab, source) || !tab.IsConnected) continue;
            _ = tab.SendRawBytesAsync(bytes);
        }
    }

    private async Task SyncSftpToHostAsync(HostItemViewModel host, string? initialDir)
    {
        if (IsDemoMode)
        {
            try
            {
                var virtualFs = _demoFleet.GetVirtualSftp(host.Id);
                await SftpPane.BindDemoHostAsync(host, virtualFs, initialDir).ConfigureAwait(false);
            }
            catch { }
            return;
        }

        var jump = host.Server.JumpChannelId is Guid jid
            ? _settings.JumpChannels.FirstOrDefault(j => j.Id == jid)
            : null;
        var opts = BuildCoreSshOptions(host.Server, jump, SshSessionProfile.Interactive, allowInteraction: true);
        await SftpPane.BindRealHostAsync(host, _sshFactory, opts, HandleSshInteractionAsync, initialDir).ConfigureAwait(false);
    }

    // -------------------------------------------------------------------------
    // IAppShellBridge Navigation & Desktop Residency Actions
    // -------------------------------------------------------------------------

    public void OpenWorkspace(Guid? hostId = null, bool openSftp = false, bool newWindow = false)
    {
        if (hostId.HasValue)
        {
            var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId.Value);
            if (host is not null)
            {
                Dispatch(() =>
                {
                    SelectedHost = host;
                    if (openSftp)
                    {
                        SetSftpVisible(true);
                    }
                });
            }
        }
        else if (openSftp)
        {
            Dispatch(() => SetSftpVisible(true));
        }

        OnOpenWorkspace?.Invoke(hostId, openSftp, newWindow);
    }

    public void OpenAdminSection(string section) => OnOpenAdminSection?.Invoke(section);
    public void ToggleFlyoutCenter() => OnShowFlyoutCenter?.Invoke();
    public void ToggleDesktopResidency() => OnToggleDesktopResidency?.Invoke();
    public void ShowDetachedWidget(Guid hostId) => OnShowDetachedWidget?.Invoke(hostId);
    public void CollectAllDetachedWidgets() => OnCollectDetached?.Invoke();

    public void RestoreAllClickThrough()
    {
        ClickThroughEnabled = false;
        OnRestoreClickThrough?.Invoke();
    }

    public void ResetAllWindowPositions() => OnResetPositions?.Invoke();
    public void RequestExitApplication() => OnExitRequested?.Invoke();

    // -------------------------------------------------------------------------
    // Host Monitoring & CRUD
    // -------------------------------------------------------------------------

    public async Task StartMonitoringAsync(Guid hostId)
    {
        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is null) return;

        if (IsDemoMode)
        {
            _demoFleet.Start();
            var snap = _demoFleet.GetLatestSnapshot(hostId);
            if (snap is not null)
            {
                Dispatch(() =>
                {
                    host.ApplySnapshot(snap);
                    NotifyFleetCounts();
                });
            }
            return;
        }

        await StopMonitoringAsync(hostId).ConfigureAwait(false);

        var slot = new MonitorSlot();
        slot.Policy.StartManually();
        _monitorSlots[hostId] = slot;

        Dispatch(() =>
        {
            host.IsMonitoringDesired = true;
            host.SetConnecting("正在建立监控采集会话…");
            NotifyFleetCounts();
        });

        _ = Task.Run(() => RunMonitorLoopAsync(host, slot));
    }

    public async Task StopMonitoringAsync(Guid hostId)
    {
        if (_monitorSlots.TryRemove(hostId, out var slot))
        {
            slot.Policy.StopManually();
            try { await slot.Cts.CancelAsync().ConfigureAwait(false); } catch { }
            try { slot.SshRunner?.Cancel(SshErrorCode.Cancelled); } catch { }
            try { slot.MeshRunner?.Cancel(SshErrorCode.Cancelled); } catch { }
            slot.Cts.Dispose();
        }

        _alertEvaluator.Disconnect(hostId);

        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is not null)
        {
            Dispatch(() =>
            {
                host.IsMonitoringDesired = false;
                host.SetOffline("监控已手动停止");
                NotifyFleetCounts();
            });
        }
    }

    private async Task RunMonitorLoopAsync(HostItemViewModel host, MonitorSlot slot)
    {
        var ct = slot.Cts.Token;
        bool firstAttempt = true;

        while (!ct.IsCancellationRequested && slot.Policy.Desired)
        {
            try
            {
                bool allowInteraction = firstAttempt;
                firstAttempt = false;

                if (host.Server.IsPeerSelfHost && !string.IsNullOrWhiteSpace(host.Server.PeerNodeId))
                {
                    string? netdPath = MeshDaemonController.ResolveDefaultNetdPath();
                    var runner = new MeshPeerMonitorRunner(
                        netdPath ?? string.Empty,
                        _meshController.ControlSocketPath,
                        host.Server.PeerNodeId,
                        onSnapshot: snap => OnRealSnapshotReceived(host, snap),
                        onFirstFrame: () => slot.Policy.MarkConnected(),
                        timeoutSeconds: host.Server.ConnectionTimeoutSeconds);
                    slot.MeshRunner = runner;
                    try
                    {
                        await runner.RunAsync(ct).ConfigureAwait(false);
                    }
                    finally
                    {
                        slot.MeshRunner = null;
                        runner.Dispose();
                    }
                }
                else
                {
                    var jump = host.Server.JumpChannelId is Guid jid
                        ? _settings.JumpChannels.FirstOrDefault(j => j.Id == jid)
                        : null;
                    var opts = BuildCoreSshOptions(host.Server, jump, SshSessionProfile.Monitor, allowInteraction);
                    await using var runner = new SshMonitorRunner(
                        _sshFactory,
                        opts,
                        onSnapshot: snap => OnRealSnapshotReceived(host, snap),
                        onFirstFrame: () => slot.Policy.MarkConnected(),
                        interaction: allowInteraction ? HandleSshInteractionAsync : null,
                        detailInitiallyActive: true);
                    slot.SshRunner = runner;
                    try
                    {
                        await runner.RunAsync(ct).ConfigureAwait(false);
                    }
                    finally
                    {
                        slot.SshRunner = null;
                    }
                }
            }
            catch (SshConnectionException ex)
            {
                if (ex.Reason == SshErrorCode.Cancelled || ct.IsCancellationRequested)
                {
                    break;
                }

                bool keyChanged = ex.Reason == SshErrorCode.HostKeyChanged;
                Dispatch(() =>
                {
                    host.SetOffline(SshOutputSanitizer.CleanSingleLine(ex.Message), hostKeyChanged: keyChanged);
                    NotifyFleetCounts();
                });
                _alertEvaluator.Disconnect(host.Id);

                if (!AutoReconnect)
                {
                    break;
                }

                TimeSpan? delay = slot.Policy.NextDelay(ex.Reason);
                if (!delay.HasValue)
                {
                    break;
                }

                Dispatch(() => host.SetConnecting($"连接中断，{Math.Ceiling(delay.Value.TotalSeconds):0}s 后自动重连…"));
                try { await Task.Delay(delay.Value, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (Exception ex)
            {
                Dispatch(() =>
                {
                    host.SetOffline(SshOutputSanitizer.CleanSingleLine(ex.Message));
                    NotifyFleetCounts();
                });
                _alertEvaluator.Disconnect(host.Id);

                if (!AutoReconnect) break;
                TimeSpan? delay = slot.Policy.NextDelay(SshErrorCode.ConnectionFailed);
                if (!delay.HasValue) break;

                try { await Task.Delay(delay.Value, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
            }
        }
    }

    public bool GetHostCompactMode(Guid hostId) =>
        _settings.GetEffectivePanelPreferences(hostId).Compact;

    public Task SaveServerAsync(ServerDefinition server, string? password, bool rememberPassword, bool connectNow) =>
        SaveServerAsync(server, password, rememberPassword, connectNow, compactWidget: null);

    public async Task SaveServerAsync(
        ServerDefinition server,
        string? password,
        bool rememberPassword,
        bool connectNow,
        bool? compactWidget)
    {
        string? validation = server.Validate();
        if (validation is not null)
        {
            throw new InvalidOperationException(validation);
        }

        if (!string.IsNullOrEmpty(password))
        {
            if (rememberPassword)
            {
                string prefix = CredentialKeyBuilder.BuildPrefix(
                    server.Id.ToString("D"),
                    server.Host.Trim(),
                    server.Port,
                    server.Username,
                    server.JumpChannelId,
                    server.PeerNodeId);
                string credKey = server.Authentication == AuthenticationMethod.PrivateKey
                    ? CredentialKeyBuilder.BuildPassphraseKey(prefix, ExpandPath(server.PrivateKeyPath))
                    : CredentialKeyBuilder.BuildKey(prefix, "password");
                _credentialStore.Save(credKey, password);
                _ephemeralPasswords.TryRemove(server.Id, out _);
            }
            else
            {
                _ephemeralPasswords[server.Id] = password;
            }
        }

        bool wasDemo = IsDemoMode;
        PersistSettings(s =>
        {
            var list = s.Servers.ToList();
            int existingIdx = list.FindIndex(x => x.Id == server.Id);
            if (existingIdx >= 0) list[existingIdx] = server;
            else list.Add(server);

            if (!compactWidget.HasValue)
            {
                return s with { Servers = list };
            }

            var overrides = new Dictionary<Guid, PanelPreferences>(s.HostPanelOverrides);
            var basePrefs = s.GetEffectivePanelPreferences(server.Id);
            overrides[server.Id] = basePrefs with { Compact = compactWidget.Value };
            return s with { Servers = list, HostPanelOverrides = overrides };
        });

        if (wasDemo)
        {
            await EnterRealModeAsync().ConfigureAwait(false);
        }
        else
        {
            string route = BuildRouteSummary(server, _settings.JumpChannels);
            await InvokeOnUiAsync(() =>
            {
                var existing = HostItems.FirstOrDefault(h => h.Id == server.Id);
                if (existing is not null)
                {
                    existing.UpdateServer(server, route);
                }
                else
                {
                    var vm = new HostItemViewModel(server, route);
                    HostItems.Add(vm);
                    Hosts.Add(vm);
                    SelectedHost ??= vm;
                }
                NotifyFleetCounts();
            }).ConfigureAwait(false);
        }

        if (connectNow)
        {
            _ = StartMonitoringAsync(server.Id);
            await OpenTerminalTabAsync(server.Id, focus: true).ConfigureAwait(false);
        }
    }

    public async Task DeleteServerAsync(Guid hostId)
    {
        await StopMonitoringAsync(hostId).ConfigureAwait(false);

        var openTabs = GetTabSnapshot().Where(t => t.Host.Id == hostId).ToList();
        foreach (var tab in openTabs)
        {
            await CloseTerminalTabAsync(tab).ConfigureAwait(false);
        }

        _ephemeralPasswords.TryRemove(hostId, out _);

        if (!IsDemoMode)
        {
            var existingServer = _settings.Servers.FirstOrDefault(s => s.Id == hostId);
            if (existingServer is not null)
            {
                ClearServerCredentialsInternal(existingServer);
            }

            PersistSettings(s =>
            {
                var overrides = new Dictionary<Guid, PanelPreferences>(s.HostPanelOverrides);
                overrides.Remove(hostId);
                var widgetStates = new Dictionary<Guid, DetachedWidgetPlacement>(s.DetachedWidgetStates);
                widgetStates.Remove(hostId);
                var favs = new HashSet<Guid>(s.DockPreferences.Favorites);
                favs.Remove(hostId);

                return s with
                {
                    Servers = s.Servers.Where(x => x.Id != hostId).ToList(),
                    HostPanelOverrides = overrides,
                    DetachedWidgetStates = widgetStates,
                    DetachedHostIds = s.DetachedHostIds.Where(id => id != hostId).ToList(),
                    DockPreferences = s.DockPreferences with
                    {
                        Favorites = favs,
                        Order = s.DockPreferences.Order.Where(id => id != hostId).ToList()
                    }
                };
            });
        }

        await InvokeOnUiAsync(() =>
        {
            var vm = HostItems.FirstOrDefault(h => h.Id == hostId);
            if (vm is not null)
            {
                HostItems.Remove(vm);
                Hosts.Remove(vm);
                if (ReferenceEquals(SelectedHost, vm))
                {
                    SelectedHost = HostItems.FirstOrDefault();
                }
            }
            NotifyFleetCounts();
        }).ConfigureAwait(false);
    }

    public Task ResetHostTrustAsync(Guid hostId)
    {
        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is null) return Task.CompletedTask;

        string? alias = (host.Server.JumpChannelId.HasValue || host.Server.PeerNodeId is not null)
            ? KnownHostsStore.ComputeHostKeyAlias(host.Server.Host, host.Server.Port, host.Server.JumpChannelId, host.Server.PeerNodeId)
            : null;
        int removed = _knownHostsStore.ResetHostTrust(host.Server.Host, host.Server.Port, alias);
        OnSendToast?.Invoke("已重置主机指纹信任", $"{host.DisplayName}：已移除 {removed} 条 known_hosts 记录，下次连接将重新核验 SHA256 指纹。");
        return Task.CompletedTask;
    }

    public Task ForgetServerCredentialsAsync(Guid hostId)
    {
        var host = GetHostSnapshot().FirstOrDefault(h => h.Id == hostId);
        if (host is null) return Task.CompletedTask;

        _ephemeralPasswords.TryRemove(hostId, out _);
        ClearServerCredentialsInternal(host.Server);
        OnSendToast?.Invoke("已清除保存凭据", $"已从 Windows 凭据管理器移除 {host.DisplayName} 的密码/私钥口令。");
        return Task.CompletedTask;
    }

    public async Task RunCommandInTerminalAsync(Guid hostId, string command, bool execute)
    {
        var tab = await OpenTerminalTabAsync(hostId, focus: true).ConfigureAwait(false);
        if (tab is not null)
        {
            await tab.SendCommandAsync(command, execute).ConfigureAwait(false);
        }
    }

    public async Task<IReadOnlyList<BasicHistorySample>> QueryHistoryAsync(Guid hostId, TimeSpan window)
    {
        if (IsDemoMode)
        {
            return _demoFleet.GenerateHistorySamples(hostId, window);
        }

        try
        {
            DateTimeOffset until = DateTimeOffset.UtcNow;
            DateTimeOffset since = until - window;
            return await _historyStore.QueryAsync(hostId, since, until, HistoryResolution.Automatic).ConfigureAwait(false);
        }
        catch
        {
            return Array.Empty<BasicHistorySample>();
        }
    }

    // -------------------------------------------------------------------------
    // Jump Channels
    // -------------------------------------------------------------------------

    public Task SaveJumpChannelAsync(JumpChannel channel)
    {
        string? err = channel.Validate();
        if (err is not null) throw new InvalidOperationException(err);

        PersistSettings(s =>
        {
            var list = s.JumpChannels.ToList();
            int idx = list.FindIndex(c => c.Id == channel.Id);
            if (idx >= 0) list[idx] = channel;
            else list.Add(channel);
            return s with { JumpChannels = list };
        });

        Dispatch(() =>
        {
            int idx = -1;
            for (int i = 0; i < JumpChannels.Count; i++)
            {
                if (JumpChannels[i].Id == channel.Id) { idx = i; break; }
            }
            if (idx >= 0) JumpChannels[idx] = channel;
            else JumpChannels.Add(channel);

            foreach (var h in HostItems.Where(h => h.Server.JumpChannelId == channel.Id))
            {
                h.UpdateServer(h.Server, BuildRouteSummary(h.Server, JumpChannels));
            }
        });

        return Task.CompletedTask;
    }

    public Task DeleteJumpChannelAsync(Guid channelId)
    {
        PersistSettings(s => s with
        {
            JumpChannels = s.JumpChannels.Where(c => c.Id != channelId).ToList(),
            Servers = s.Servers.Select(srv => srv.JumpChannelId == channelId ? srv with { JumpChannelId = null } : srv).ToList()
        });

        Dispatch(() =>
        {
            var existing = JumpChannels.FirstOrDefault(c => c.Id == channelId);
            if (existing is not null) JumpChannels.Remove(existing);
        });

        return Task.CompletedTask;
    }

    public async Task<(bool Success, string Message)> TestJumpChannelAsync(JumpChannel channel)
    {
        if (IsDemoMode && _demoFleet.JumpChannels.Any(j => j.Id == channel.Id))
        {
            await Task.Delay(320).ConfigureAwait(false);
            return (true, $"Demo 跳板通道「{channel.DisplayName}」握手测试通过 (11ms)");
        }

        try
        {
            bool ok = await _sshFactory.TestJumpChannelAsync(channel, HandleSshInteractionAsync).ConfigureAwait(false);
            return ok
                ? (true, $"跳板通道「{channel.DisplayName}」认证与隧道测试成功。")
                : (false, "跳板通道连接未建立。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public Task ResetJumpTrustAsync(JumpChannel channel)
    {
        int removed = _knownHostsStore.ResetHostTrust(channel.Host, channel.Port);
        OnSendToast?.Invoke("已重置跳板指纹信任", $"{channel.DisplayName}：已清理 {removed} 条记录。");
        return Task.CompletedTask;
    }

    public Task ForgetJumpCredentialsAsync(JumpChannel channel)
    {
        string prefix = CredentialKeyBuilder.BuildPrefix($"jump:{channel.Id:D}", channel.Host, channel.Port, channel.Username);
        _credentialStore.DeleteAllWithPrefix(prefix);
        OnSendToast?.Invoke("已清除跳板凭据", $"已移除跳板「{channel.DisplayName}」保存的凭据。");
        return Task.CompletedTask;
    }

    // -------------------------------------------------------------------------
    // Mesh Networking
    // -------------------------------------------------------------------------

    public async Task RefreshMeshStatusAsync()
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            Dispatch(() => MeshStatus = _demoFleet.DemoMeshStatus);
            return;
        }

        await _meshController.EnsureDaemonRunningAsync(silent: true).ConfigureAwait(false);
        await _meshController.RefreshStatusSilentlyAsync().ConfigureAwait(false);
        Dispatch(() => MeshStatus = _meshController.Status);
    }

    public async Task<(bool Ok, string Message)> LoginMeshAsync(
        string serverUrl,
        string username,
        string password,
        string? totp,
        string deviceName,
        bool isRegister)
    {
        bool ok = await _meshController.AuthenticateAsync(
            isRegister, serverUrl, username, password, totp, deviceName).ConfigureAwait(false);
        if (ok)
        {
            PersistSettings(s => s with { MeshServerUrl = serverUrl.Trim() });
            Dispatch(() => MeshStatus = _meshController.Status);
        }
        return (ok, string.IsNullOrWhiteSpace(_meshController.BannerMessage)
            ? (ok ? "已登录组网服务器。" : "登录失败。")
            : _meshController.BannerMessage);
    }

    public async Task LogoutMeshAsync()
    {
        await _meshController.LogoutAsync().ConfigureAwait(false);
        Dispatch(() => MeshStatus = _meshController.Status);
    }

    public async Task<(bool Ok, string Message)> UpdateMeshSelfPolicyAsync(MeshNodeSelfPolicy policy)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            Dispatch(() => MeshStatus = (MeshStatus ?? _demoFleet.DemoMeshStatus) with { SelfPolicy = policy });
            return (true, "Demo 本机授信策略已更新。");
        }

        bool ok = await _meshController.UpdateSelfPolicyAsync(policy).ConfigureAwait(false);
        Dispatch(() => MeshStatus = _meshController.Status);
        return (ok, _meshController.BannerMessage);
    }

    public async Task<(bool Ok, string Message, string? ShareCode)> CreateMeshShareAsync(
        bool allowMetrics,
        bool allowPty,
        bool allowSubnet,
        int maxUses)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            string code = $"SM-{Guid.NewGuid().ToString("N")[..4].ToUpperInvariant()}-{Guid.NewGuid().ToString("N")[..4].ToUpperInvariant()}";
            return (true, "已生成 Demo 分享码。", code);
        }

        try
        {
            var req = new MeshCreateShareRequest
            {
                NodeId = _meshController.Status.SelfNodeId,
                AllowHostMetrics = allowMetrics,
                AllowHostPty = allowPty,
                SubnetPolicy = allowSubnet ? new MeshSubnetPolicy { Mode = MeshSubnetMode.LanAuto } : new MeshSubnetPolicy { Mode = MeshSubnetMode.None },
                MaxUses = Math.Clamp(maxUses, 1, 100)
            };
            var info = await _meshController.CreateShareAsync(req).ConfigureAwait(false);
            await _meshController.RefreshStatusSilentlyAsync().ConfigureAwait(false);
            return (true, "已创建组网分享码。", info.Code);
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message), null);
        }
    }

    public async Task<(bool Ok, string Message)> RedeemMeshShareAsync(string serverUrl, string code)
    {
        var parsed = MeshShareLinkParser.Parse(code);
        if (parsed is null)
        {
            return (false, "分享码格式无效（示例：SM-8K2P-9X4A 或 sshmon://share/...）。");
        }

        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            return (true, $"Demo 模式已模拟兑换分享码 {parsed.Code}。");
        }

        try
        {
            string resolvedUrl = parsed.ServerUrl ?? (string.IsNullOrWhiteSpace(serverUrl) ? _settings.MeshServerUrl : serverUrl);
            await _meshController.RedeemShareAsync(resolvedUrl, parsed.Code).ConfigureAwait(false);
            await _meshController.RefreshStatusSilentlyAsync().ConfigureAwait(false);
            return (true, $"已成功兑换分享码 {parsed.Code}。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> RevokeMeshShareOrGrantAsync(string id, bool isGrant)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            return (true, isGrant ? "Demo 已移除接收授权。" : "Demo 已撤销分享码。");
        }

        try
        {
            if (isGrant) await _meshController.RevokeGrantAsync(id).ConfigureAwait(false);
            else await _meshController.RevokeShareAsync(id).ConfigureAwait(false);
            await _meshController.RefreshStatusSilentlyAsync().ConfigureAwait(false);
            return (true, isGrant ? "已移除该节点授权。" : "已撤销分享码。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> PingMeshPeerAsync(string nodeId)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            await Task.Delay(120).ConfigureAwait(false);
            return (true, $"🟢 P2P 直连 · 4ms ({nodeId})");
        }

        try
        {
            var peer = await _meshController.PingPeerAsync(nodeId).ConfigureAwait(false);
            return (true, MeshDaemonController.FormatLinkBadge(peer));
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> UpgradeMeshPeerDirectAsync(string nodeId)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            await Task.Delay(150).ConfigureAwait(false);
            return (true, $"已尝试触发直连升级 ({nodeId})");
        }

        try
        {
            var peer = await _meshController.UpgradePeerDirectAsync(nodeId).ConfigureAwait(false);
            Dispatch(() => MeshStatus = _meshController.Status);
            return (true, peer.LinkType == MeshLinkType.Direct
                ? $"已升级为 P2P 直连（{peer.RttMillis}ms）"
                : $"已触发直连探测，当前：{MeshDaemonController.FormatLinkBadge(peer)}");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> TrustMeshPeerKeyAsync(string nodeId)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            return (true, $"Demo 模式已重新信任节点 {nodeId} 的公钥。");
        }

        try
        {
            await _meshController.TrustPeerKeyAsync(nodeId).ConfigureAwait(false);
            Dispatch(() => MeshStatus = _meshController.Status);
            return (true, $"已验证身份并重新信任节点 {nodeId} 的公钥。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> ApproveMeshNodeAsync(string nodeId, bool approved)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            return (true, approved ? $"Demo 模式已批准节点 {nodeId} 加入组网。" : $"Demo 模式已拒绝节点 {nodeId}。");
        }

        try
        {
            await _meshController.ApproveNodeAsync(nodeId, approved).ConfigureAwait(false);
            Dispatch(() => MeshStatus = _meshController.Status);
            return (true, approved ? $"已批准节点 {nodeId} 加入组网。" : $"已拒绝节点 {nodeId} 的接入请求。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> UpdateMeshNetPreferencesAsync(MeshNetPreferences prefs)
    {
        if (IsDemoMode && !_meshController.Status.LoggedIn)
        {
            Dispatch(() => MeshStatus = (MeshStatus ?? _demoFleet.DemoMeshStatus) with { NetPrefs = prefs });
            return (true, "Demo NAT 穿透与绕过偏好已更新。");
        }

        try
        {
            await _meshController.UpdateNetPreferencesAsync(prefs).ConfigureAwait(false);
            Dispatch(() => MeshStatus = _meshController.Status);
            return (true, "NAT 穿透与 TUN 绕过设置已即时生效。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public async Task<(bool Ok, string Message)> AddPeerSelfAsServerAsync(MeshPeerRuntimeStatus peer)
    {
        if (peer is null || string.IsNullOrWhiteSpace(peer.Node.Id))
        {
            return (false, "无效的组网节点信息。");
        }

        var existingSaved = _settings.Servers.FirstOrDefault(s =>
            s.IsPeerSelfHost
            && string.Equals(s.PeerNodeId, peer.Node.Id, StringComparison.OrdinalIgnoreCase));
        if (existingSaved is not null)
        {
            var existingVm = GetHostSnapshot().FirstOrDefault(h => h.Id == existingSaved.Id);
            if (existingVm is not null)
            {
                Dispatch(() => SelectedHost = existingVm);
            }
            return (true, $"对端节点「{existingSaved.DisplayName}」已在监控列表中，无需重复添加。");
        }

        var server = new ServerDefinition
        {
            Name = peer.Node.DisplayName,
            Host = peer.Node.Hostname,
            Port = 22,
            Username = string.Empty,
            Authentication = AuthenticationMethod.Agent,
            PeerNodeId = peer.Node.Id,
            IsPeerSelfHost = true
        };

        try
        {
            await SaveServerAsync(server, password: null, rememberPassword: false, connectNow: true, compactWidget: null)
                .ConfigureAwait(false);
            return (true, $"已将对端节点「{peer.Node.DisplayName}」加入监控列表。");
        }
        catch (Exception ex)
        {
            return (false, SshOutputSanitizer.CleanSingleLine(ex.Message));
        }
    }

    public void AddPeerSelfAsServer(MeshPeerRuntimeStatus peer)
    {
        _ = AddPeerSelfAsServerAsync(peer);
    }

    public void BeginAddServerViaPeer(string peerNodeId)
    {
        _ = Task.Run(async () =>
        {
            try
            {
                var handler = ServerEditorHandler;
                if (handler is null) return;
                string? normalizedPeerId = string.IsNullOrWhiteSpace(peerNodeId) ? null : peerNodeId.Trim();
                var res = await InvokeOnUiAsync(() => handler(null, normalizedPeerId)).ConfigureAwait(false);
                if (res is { } saved)
                {
                    await SaveServerAsync(
                        saved.Server,
                        saved.Password,
                        saved.Remember,
                        saved.ConnectNow,
                        saved.CompactWidget).ConfigureAwait(false);
                }
            }
            catch (Exception ex)
            {
                AppLog.Error("BeginAddServerViaPeer failed", ex);
            }
        });
    }

    // -------------------------------------------------------------------------
    // Alerts, Backup & Theme
    // -------------------------------------------------------------------------

    public void UpdateAlertRules(Action<AlertRulesConfig> update)
    {
        var next = _settings.AlertRules;
        update(next);
        ReplaceAlertRules(next);
    }

    public void ReplaceAlertRules(AlertRulesConfig next)
    {
        PersistSettings(s => s with { AlertRules = next.Sanitize() });
        _alertEvaluator.Rules = AlertRule.FromConfig(_settings.AlertRules);
        OnPropertyChanged(nameof(AlertRules));
    }

    public void SendTestToastNotification()
    {
        OnSendToast?.Invoke("SSH Mon 告警通知测试", "Windows 11 原生告警通道正常 · CPU/MEM/Disk 5% 迟滞防抖已激活。");
        Dispatch(() =>
        {
            AlertEvents.Insert(0, new AlertTimelineItem(DateTimeOffset.Now, "系统测试", "已发送测试告警通知", IsResolved: true));
            TrimAlertTimeline();
        });
    }

    public void ExportConfigurationInteractive()
    {
        Dispatch(() =>
        {
            var dialog = new SaveFileDialog
            {
                Title = "导出 SSH Mon 脱敏配置文件（兼容 macOS 版本）",
                Filter = "SSH Mon 配置 (*.json)|*.json",
                FileName = $"sshmon-backup-{DateTime.Now:yyyyMMdd}.json"
            };
            if (dialog.ShowDialog() != true) return;

            try
            {
                var archive = _settingsStore.ExportArchive(_settings);
                File.WriteAllBytes(dialog.FileName, archive.Encode());
                BackupStatusMessage = $"已导出 {archive.Servers.Count} 台服务器与 {archive.JumpChannels.Count} 条跳板通道（不含任何密码/私钥口令）。";
                OnSendToast?.Invoke("配置导出成功", BackupStatusMessage);
            }
            catch (Exception ex)
            {
                BackupStatusMessage = $"导出失败：{ex.Message}";
            }
        });
    }

    public void ImportConfigurationInteractive()
    {
        Dispatch(() =>
        {
            var dialog = new OpenFileDialog
            {
                Title = "导入 SSH Mon 配置文件（兼容 macOS 版本）",
                Filter = "SSH Mon 配置 (*.json)|*.json"
            };
            if (dialog.ShowDialog() != true) return;

            try
            {
                var archive = ConfigurationArchive.DecodeFromFile(dialog.FileName);
                var (updated, merge) = _settingsStore.ImportArchive(_settings, archive);
                _settings = updated;
                BackupStatusMessage = $"导入完成：新增 {merge.AddedServers} 台服务器、{merge.AddedChannels} 条跳板通道（重复项已无损跳过）。";
                OnSendToast?.Invoke("配置导入成功", BackupStatusMessage);
                _ = EnterRealModeAsync();
            }
            catch (Exception ex)
            {
                BackupStatusMessage = $"导入失败：{ex.Message}";
            }
        });
    }

    public void ApplyTheme(AppThemeMode mode)
    {
        bool modeChanged = _themeMode != mode;
        _themeMode = mode;
        bool dark = ResolveIsDarkTheme(mode);

        Dispatch(() =>
        {
            bool darkChanged = _isDarkTheme != dark;
            IsDarkTheme = dark;
            OnPropertyChanged(nameof(ThemeMode));

            if (modeChanged)
            {
                PersistSettings(s => s with { DefaultPanelPreferences = s.DefaultPanelPreferences with { Appearance = mode } });
            }

            if (darkChanged)
            {
                PushTerminalSettingsToAllTabs();
            }

            // Single-path ResourceDictionary swap is handled exclusively by App.ApplyThemeResources via OnThemeApplied
            OnThemeApplied?.Invoke(mode, dark);
        });
    }

    // -------------------------------------------------------------------------
    // Internal Helpers & Wiring
    // -------------------------------------------------------------------------

    private void WireCoreEvents()
    {
        _demoFleet.SnapshotUpdated += (hostId, snap) =>
        {
            if (!IsDemoMode) return;
            Dispatch(() =>
            {
                var host = HostItems.FirstOrDefault(h => h.Id == hostId);
                if (host is null) return;
                host.ApplySnapshot(snap);
                NotifyFleetCounts();
            });
        };

        _demoFleet.AlertRaised += evt =>
        {
            if (!IsDemoMode) return;
            HandleAlertEvent(evt);
        };

        _meshController.StatusChanged += status =>
        {
            Dispatch(() =>
            {
                if (!IsDemoMode || status.LoggedIn)
                {
                    MeshStatus = status;
                }
            });
        };

        _powerWatcher.SystemSuspending += () =>
        {
            foreach (var slot in _monitorSlots.Values)
            {
                slot.Policy.Suspend();
            }
        };

        _powerWatcher.SystemResumed += RecoverAfterWakeOrNetworkChange;
        _powerWatcher.NetworkRouteChanged += RecoverAfterWakeOrNetworkChange;
        _powerWatcher.NetworkAvailabilityChanged += available =>
        {
            if (available) RecoverAfterWakeOrNetworkChange();
        };
    }

    private void OnSystemUserPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (_disposed || _themeMode != AppThemeMode.System) return;
        if (e.Category is not (UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle))
        {
            return;
        }

        bool dark = DetectWindowsDarkTheme();
        Dispatch(() =>
        {
            if (_disposed || _themeMode != AppThemeMode.System || _isDarkTheme == dark) return;
            IsDarkTheme = dark;
            PushTerminalSettingsToAllTabs();
            OnThemeApplied?.Invoke(_themeMode, dark);
        });
    }

    private void RecoverAfterWakeOrNetworkChange()
    {
        if (_disposed) return;

        // Immediately notify sshmon-netd so it invalidates TUN bypass caches and re-punches P2P holes.
        _ = _meshController.NotifyNetworkChangedAsync();

        if (IsDemoMode) return;

        foreach (var host in GetHostSnapshot().Where(h => h.IsMonitoringDesired && !h.IsOnline))
        {
            if (_monitorSlots.TryGetValue(host.Id, out var slot))
            {
                var delay = slot.Policy.ResumeAfterNetworkOrWake();
                if (delay.HasValue)
                {
                    _ = Task.Run(async () =>
                    {
                        await Task.Delay(delay.Value).ConfigureAwait(false);
                        if (!_disposed && !host.IsOnline && host.IsMonitoringDesired)
                        {
                            await StartMonitoringAsync(host.Id).ConfigureAwait(false);
                        }
                    });
                }
            }
        }
    }

    private void OnRealSnapshotReceived(HostItemViewModel host, MetricsSnapshot snapshot)
    {
        Dispatch(() =>
        {
            host.ApplySnapshot(snapshot);
            var sample = host.BuildHistorySample();
            if (sample is not null)
            {
                _historyStore.EnqueueSample(sample);
                foreach (var evt in _alertEvaluator.Evaluate(sample))
                {
                    HandleAlertEvent(evt);
                }
            }
            NotifyFleetCounts();
            OnPropertyChanged(nameof(HistoryStatusSummary));
        });

        _meshController.NotifyServerStateChanged();
    }

    private void HandleAlertEvent(AlertEvent evt)
    {
        Dispatch(() =>
        {
            var host = HostItems.FirstOrDefault(h => h.Id == evt.HostId);
            string hostName = host?.DisplayName ?? evt.HostId.ToString("D")[..8];
            string metricName = evt.Metric switch
            {
                AlertMetric.Cpu => "CPU",
                AlertMetric.Memory => "内存",
                AlertMetric.Disk => "磁盘",
                _ => evt.Metric.ToString()
            };
            bool resolved = evt.Kind == AlertEventKind.Recovered;
            string msg = resolved
                ? $"{metricName} 已恢复正常 ({evt.Value:0.0}%)"
                : $"{metricName} 超过阈值 ({evt.Value:0.0}%)";

            host?.SetAlertState(!resolved, msg);
            AlertEvents.Insert(0, new AlertTimelineItem(evt.SampledAt.ToLocalTime(), hostName, msg, resolved));
            TrimAlertTimeline();
            NotifyFleetCounts();

            if (_settings.AlertRules.ToastNotificationsEnabled)
            {
                OnSendToast?.Invoke(resolved ? $"[已恢复] {hostName}" : $"[阈值告警] {hostName}", msg);
            }
        });
    }

    private async Task<SshAuthenticationResponse> HandleSshInteractionAsync(
        SshAuthenticationRequest request,
        CancellationToken cancellationToken)
    {
        if (InteractiveAuthPromptHandler is null)
        {
            return SshAuthenticationResponse.RequireUserInteraction();
        }

        await _interactionLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var handler = InteractiveAuthPromptHandler;
            if (handler is null)
            {
                return SshAuthenticationResponse.RequireUserInteraction();
            }

            return await InvokeOnUiAsync(() => handler(request)).ConfigureAwait(false);
        }
        finally
        {
            try { _interactionLock.Release(); } catch (ObjectDisposedException) { }
        }
    }

    private bool VerifyTerminalHostKey(
        ServerDefinition server,
        JumpChannel? jump,
        string logicalHost,
        int logicalPort,
        string keyAlgorithm,
        byte[] hostKeyBlob,
        bool isJump)
    {
        string? hostKeyAlias = !isJump && (server.JumpChannelId.HasValue || !string.IsNullOrWhiteSpace(server.PeerNodeId))
            ? KnownHostsStore.ComputeHostKeyAlias(logicalHost, logicalPort, server.JumpChannelId, server.PeerNodeId)
            : null;

        var verdict = _knownHostsStore.Verify(logicalHost, logicalPort, keyAlgorithm, hostKeyBlob, hostKeyAlias);
        if (verdict.Status == HostKeyVerificationStatus.Matched)
        {
            return true;
        }

        if (verdict.Status == HostKeyVerificationStatus.Changed)
        {
            string role = isJump ? "跳板机" : "目标服务器";
            string detail = string.Equals(verdict.ExpectedFingerprintSha256, "REVOKED", StringComparison.Ordinal)
                ? $"{role} {logicalHost}:{logicalPort} 主机密钥已被吊销，已阻断连接。"
                : $"{role} {logicalHost}:{logicalPort} 主机指纹已变更（原 {verdict.ExpectedFingerprintSha256}，现 {verdict.FingerprintSha256}），已阻断连接。";
            OnSendToast?.Invoke("SSH 主机指纹变更已阻断", detail);
            return false;
        }

        string user = isJump
            ? (jump?.Username ?? string.Empty).Trim()
            : (string.IsNullOrWhiteSpace(server.Username) ? Environment.UserName : server.Username.Trim());
        string targetLabel = string.IsNullOrWhiteSpace(user)
            ? $"{logicalHost}:{logicalPort}"
            : $"{user}@{logicalHost}:{logicalPort}";

        var req = new SshAuthenticationRequest(
            Guid.NewGuid(),
            SshAuthenticationRequestKind.HostTrust,
            $"首次连接 {targetLabel}，请核对服务器主机指纹（{keyAlgorithm}）：{verdict.FingerprintSha256}",
            verdict.FingerprintSha256,
            targetLabel,
            isJump);

        try
        {
            var resp = HandleSshInteractionAsync(req, CancellationToken.None).GetAwaiter().GetResult();
            if (resp.Action == SshAuthenticationAction.ApproveHost)
            {
                _knownHostsStore.TrustHostKey(logicalHost, logicalPort, keyAlgorithm, hostKeyBlob, hostKeyAlias);
                return true;
            }
        }
        catch (Exception ex)
        {
            AppLog.Error("VerifyTerminalHostKey interaction failed", ex);
        }

        return false;
    }

    private string? ReadSavedPassphrase(string prefix, string? expandedKeyPath)
    {
        string? secret = _credentialStore.Read(CredentialKeyBuilder.BuildPassphraseKey(prefix, expandedKeyPath));
        if (secret is null && !string.IsNullOrWhiteSpace(expandedKeyPath))
        {
            secret = _credentialStore.Read(CredentialKeyBuilder.BuildKey(prefix, $"passphrase:{expandedKeyPath}"));
        }
        return secret;
    }

    private async Task<TermSshOptions?> ResolveTerminalSshOptionsAsync(ServerDefinition server, JumpChannel? jump)
    {
        string targetUser = string.IsNullOrWhiteSpace(server.Username) ? Environment.UserName : server.Username.Trim();
        string targetPrefix = CredentialKeyBuilder.BuildPrefix(
            server.Id.ToString("D"), server.Host.Trim(), server.Port, server.Username, server.JumpChannelId, server.PeerNodeId);

        string? password = null;
        string? keyPath = null;
        string? keyPassphrase = null;

        if (server.Authentication == AuthenticationMethod.Password)
        {
            string key = CredentialKeyBuilder.BuildKey(targetPrefix, "password");
            if (!_ephemeralPasswords.TryGetValue(server.Id, out password))
            {
                password = _credentialStore.Read(key);
            }

            if (password is null)
            {
                var resp = await HandleSshInteractionAsync(
                    new SshAuthenticationRequest(Guid.NewGuid(), SshAuthenticationRequestKind.Password,
                        $"请输入 {targetUser}@{server.Host}:{server.Port} 的 SSH 登录密码：", Target: $"{targetUser}@{server.Host}:{server.Port}"),
                    CancellationToken.None).ConfigureAwait(false);
                if (resp.Action != SshAuthenticationAction.Provide) return null;
                password = resp.Secret;
                if (!string.IsNullOrEmpty(password))
                {
                    if (resp.Remember)
                    {
                        _credentialStore.Save(key, password);
                        _ephemeralPasswords.TryRemove(server.Id, out _);
                    }
                    else
                    {
                        _ephemeralPasswords[server.Id] = password;
                    }
                }
            }
        }
        else if (server.Authentication == AuthenticationMethod.PrivateKey)
        {
            keyPath = ExpandPath(server.PrivateKeyPath);
            if (!_ephemeralPasswords.TryGetValue(server.Id, out keyPassphrase))
            {
                keyPassphrase = ReadSavedPassphrase(targetPrefix, keyPath);
            }
        }
        else
        {
            // Agent / default OpenSSH keys
            keyPath = DiscoverDefaultPrivateKey();
            if (!_ephemeralPasswords.TryGetValue(server.Id, out password))
            {
                password = _credentialStore.Read(CredentialKeyBuilder.BuildKey(targetPrefix, "password"));
            }
            keyPassphrase = ReadSavedPassphrase(targetPrefix, keyPath);
        }

        Func<string, int, string, byte[], bool, bool> hostKeyVerifier =
            (logicalHost, logicalPort, alg, blob, isJump) =>
                VerifyTerminalHostKey(server, jump, logicalHost, logicalPort, alg, blob, isJump);

        TermSshOptions? jumpOptions = null;
        if (jump is not null)
        {
            string jPrefix = CredentialKeyBuilder.BuildPrefix($"jump:{jump.Id:D}", jump.Host, jump.Port, jump.Username);
            string? jPwd = _credentialStore.Read(CredentialKeyBuilder.BuildKey(jPrefix, "password"));
            string? jKey = jump.Authentication == SshAuthenticationMethod.PrivateKey
                ? ExpandPath(jump.IdentityFile)
                : DiscoverDefaultPrivateKey();
            string? jPass = ReadSavedPassphrase(jPrefix, jKey);

            if (jump.Authentication == SshAuthenticationMethod.Password && jPwd is null)
            {
                var resp = await HandleSshInteractionAsync(
                    new SshAuthenticationRequest(Guid.NewGuid(), SshAuthenticationRequestKind.Password,
                        $"请输入跳板机 {jump.Username}@{jump.Host}:{jump.Port} 的登录密码：",
                        Target: $"{jump.Username}@{jump.Host}:{jump.Port}", IsJumpHost: true),
                    CancellationToken.None).ConfigureAwait(false);
                if (resp.Action != SshAuthenticationAction.Provide) return null;
                jPwd = resp.Secret;
                if (resp.Remember && !string.IsNullOrEmpty(jPwd))
                {
                    _credentialStore.Save(CredentialKeyBuilder.BuildKey(jPrefix, "password"), jPwd);
                }
            }

            jumpOptions = new TermSshOptions
            {
                Host = jump.Host.Trim(),
                Port = jump.Port,
                Username = jump.Username.Trim(),
                Password = jPwd,
                PrivateKeyPath = jKey,
                PrivateKeyPassphrase = jPass,
                ConnectTimeout = TimeSpan.FromSeconds(server.ConnectionTimeoutSeconds),
                HostKeyVerifier = hostKeyVerifier,
                AllowUntrustedHostKeyFallback = false,
                KeepAliveEnabled = _antiIdleEnabled
            };
        }

        bool bypassTun = false;
        string? directDialNetdPath = null;
        string? meshPeerNodeId = null;
        string? meshControlSocketPath = null;

        if (!server.IsPeerSelfHost && !string.IsNullOrWhiteSpace(server.PeerNodeId))
        {
            // Mesh subnet penetration SSH (`sshmon-netd dial-tcp`)
            meshPeerNodeId = server.PeerNodeId.Trim();
            meshControlSocketPath = _meshController.ControlSocketPath;
            directDialNetdPath = MeshDaemonController.ResolveDefaultNetdPath();
        }
        else if (jump is null && server.ShouldBypassTun(_sshDirectBypassTun))
        {
            string? resolvedNetd = MeshDaemonController.ResolveDefaultNetdPath();
            if (!string.IsNullOrWhiteSpace(resolvedNetd) && File.Exists(resolvedNetd))
            {
                bool userHasProxy = server.UsesSshConfig
                    && await SshUserConfigProxyProbe.DefinesProxyAsync(server.Host, server.Username).ConfigureAwait(false);
                if (!userHasProxy)
                {
                    bypassTun = true;
                    directDialNetdPath = resolvedNetd;
                }
            }
        }

        return new TermSshOptions
        {
            Host = server.Host.Trim(),
            Port = server.Port,
            Username = targetUser,
            Password = password,
            PrivateKeyPath = keyPath,
            PrivateKeyPassphrase = keyPassphrase,
            ConnectTimeout = TimeSpan.FromSeconds(server.ConnectionTimeoutSeconds),
            JumpHost = jumpOptions,
            BypassTun = bypassTun,
            DirectDialNetdPath = directDialNetdPath,
            MeshPeerNodeId = meshPeerNodeId,
            MeshControlSocketPath = meshControlSocketPath,
            HostKeyVerifier = hostKeyVerifier,
            AllowUntrustedHostKeyFallback = false,
            KeepAliveEnabled = _antiIdleEnabled
        };
    }

    private CoreSshOptions BuildCoreSshOptions(
        ServerDefinition server,
        JumpChannel? jump,
        SshSessionProfile profile,
        bool allowInteraction) => new()
        {
            Server = server,
            JumpChannel = jump,
            Profile = profile,
            AllowsAuthenticationInteraction = allowInteraction,
            NetdExecutablePath = MeshDaemonController.ResolveDefaultNetdPath(),
            MeshControlSocketPath = _meshController.ControlSocketPath,
            BypassTun = server.ShouldBypassTun(_sshDirectBypassTun),
            KeepAliveEnabled = _antiIdleEnabled
        };

    private IReadOnlyList<MeshScalarHostSnapshot> CollectMeshScalarSnapshots() =>
        GetHostSnapshot().Select(h => MeshScalarHostSnapshot.Create(
            hostId: h.Id.ToString("D"),
            name: h.DisplayName,
            status: h.IsOnline ? "connected" : h.IsConnecting ? "connecting" : h.HostKeyChanged ? "error" : "disconnected",
            sampledAt: h.LastSampledAt,
            cpuPercent: h.CpuPercent,
            memoryPercent: h.MemoryPercent,
            temperatureCelsius: h.TemperatureCelsius,
            receiveBytesPerSecond: h.NetworkDownBps,
            sendBytesPerSecond: h.NetworkUpBps,
            diskPercent: h.DiskPercent)).ToList();

    private void UpdateHostSnapshot()
    {
        lock (_hostSnapshotLock)
        {
            _hostSnapshot = HostItems.ToList();
        }
    }

    private List<HostItemViewModel> GetHostSnapshot()
    {
        lock (_hostSnapshotLock)
        {
            return [.. _hostSnapshot];
        }
    }

    private void UpdateTabSnapshot()
    {
        lock (_tabSnapshotLock)
        {
            _tabSnapshot = Tabs.ToList();
        }
    }

    private List<TerminalTabViewModel> GetTabSnapshot()
    {
        lock (_tabSnapshotLock)
        {
            return [.. _tabSnapshot];
        }
    }

    private void ClearServerCredentialsInternal(ServerDefinition server)
    {
        string prefix = CredentialKeyBuilder.BuildPrefix(
            server.Id.ToString("D"), server.Host.Trim(), server.Port, server.Username, server.JumpChannelId, server.PeerNodeId);
        _credentialStore.DeleteAllWithPrefix(prefix);
    }

    private void PushTerminalSettingsToAllTabs()
    {
        var theme = TerminalThemes.Resolve(_selectedTerminalThemeId, _isDarkTheme);
        foreach (var tab in GetTabSnapshot())
        {
            tab.ApplySettings(
                theme,
                _copyOnSelect,
                _rightClickPaste,
                _confirmMultilinePaste,
                _allowOsc52Clipboard,
                fontFamily: _terminalFontFamily,
                fontSize: _terminalFontSize,
                altAsMetaKey: _altAsMetaKey,
                keepAliveEnabled: _antiIdleEnabled);
        }
    }

    private void PersistSettings(Func<AppSettings, AppSettings> mutator)
    {
        try
        {
            _settings = _settingsStore.Update(mutator);
            _saveFailureToastSent = false;
        }
        catch (Exception ex)
        {
            AppLog.Error("PersistSettings failed", ex);
            string msg = $"配置保存受保护（未覆盖原文件）：{SshOutputSanitizer.CleanSingleLine(ex.Message)}";
            try { _settings = mutator(_settings).Sanitize(); } catch { }

            Dispatch(() =>
            {
                BackupStatusMessage = msg;
                if (!_saveFailureToastSent)
                {
                    _saveFailureToastSent = true;
                    OnSendToast?.Invoke("配置保存受保护", msg);
                }
            });
        }
    }

    private void NotifyFleetCounts()
    {
        OnPropertyChanged(nameof(OnlineCount));
        OnPropertyChanged(nameof(AlertCount));
        OnPropertyChanged(nameof(IsEmptyRealFleet));
    }

    private void TrimAlertTimeline()
    {
        while (AlertEvents.Count > 100)
        {
            AlertEvents.RemoveAt(AlertEvents.Count - 1);
        }
    }

    private async Task StopAllRealMonitorsAsync()
    {
        foreach (var id in _monitorSlots.Keys.ToList())
        {
            await StopMonitoringAsync(id).ConfigureAwait(false);
        }
    }

    private static string NormalizeEdgeDockMode(string? raw) =>
        raw is "OuterLeft" or "PrimaryRight" ? raw : "OuterRight";

    private static string BuildRouteSummary(ServerDefinition server, IEnumerable<JumpChannel> channels)
    {
        if (server.IsPeerSelfHost && !string.IsNullOrWhiteSpace(server.PeerNodeId))
        {
            return $"Mesh 对端直连 · {server.PeerNodeId}";
        }
        if (!string.IsNullOrWhiteSpace(server.PeerNodeId))
        {
            return $"Mesh 穿透 · {server.PeerNodeId}";
        }
        if (server.JumpChannelId is Guid jid)
        {
            var jc = channels.FirstOrDefault(c => c.Id == jid);
            return jc is not null ? $"跳板 · {jc.DisplayName}" : "跳板通道";
        }
        return "SSH 直连";
    }

    private static string? DiscoverDefaultPrivateKey()
    {
        string sshDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh");
        string[] names = ["id_ed25519", "id_ecdsa", "id_rsa"];
        return names.Select(n => Path.Combine(sshDir, n)).FirstOrDefault(File.Exists);
    }

    private static string ExpandPath(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        string trimmed = raw.Trim();
        if (trimmed.StartsWith("~/", StringComparison.Ordinal) || trimmed.StartsWith("~\\", StringComparison.Ordinal))
        {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), trimmed[2..]);
        }
        return trimmed;
    }

    private static bool ResolveIsDarkTheme(AppThemeMode mode) => mode switch
    {
        AppThemeMode.Dark => true,
        AppThemeMode.Light => false,
        _ => DetectWindowsDarkTheme()
    };

    private static bool DetectWindowsDarkTheme()
    {
        if (!OperatingSystem.IsWindows()) return true;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("AppsUseLightTheme") is int val)
            {
                return val == 0;
            }
        }
        catch { }
        return true;
    }

    private void Dispatch(Action action)
    {
        if (_dispatcher.CheckAccess()) action();
        else _dispatcher.BeginInvoke(action);
    }

    private Task InvokeOnUiAsync(Action action)
    {
        if (_dispatcher.CheckAccess())
        {
            action();
            return Task.CompletedTask;
        }
        return _dispatcher.InvokeAsync(action).Task;
    }

    private Task<T> InvokeOnUiAsync<T>(Func<Task<T>> func)
    {
        if (_dispatcher.CheckAccess())
        {
            return func();
        }
        return _dispatcher.InvokeAsync(func).Task.Unwrap();
    }

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;

        if (_systemThemeHooked && OperatingSystem.IsWindows())
        {
            _systemThemeHooked = false;
            try { SystemEvents.UserPreferenceChanged -= OnSystemUserPreferenceChanged; } catch { }
        }

        _ephemeralPasswords.Clear();
        _powerWatcher.Dispose();
        _demoFleet.Dispose();
        await StopAllRealMonitorsAsync().ConfigureAwait(false);
        await CloseAllTabsAsync().ConfigureAwait(false);
        await SftpPane.DisposeAsync().ConfigureAwait(false);
        await _meshController.DisposeAsync().ConfigureAwait(false);
        await _historyStore.DisposeAsync().ConfigureAwait(false);
        _interactionLock.Dispose();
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
