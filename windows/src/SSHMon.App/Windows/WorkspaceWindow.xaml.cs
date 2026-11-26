using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Controls;
using SSHMon.App.Dialogs;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;
using SSHMon.Terminal.Controls;
using SSHMon.Terminal.State;

namespace SSHMon.App.Windows;

public sealed record CommandPaletteEntry(
    string Category,
    string Title,
    string Subtitle,
    string Shortcut,
    Action Execute);

public partial class WorkspaceWindow : Window
{
    private const double DefaultLeftSidebarWidth = 224.0;
    private const double DefaultSftpColumnWidth = 268.0;
    private const double DefaultRightMonitorWidth = 276.0;

    public static readonly DependencyProperty CurrentActiveTabProperty =
        DependencyProperty.Register(nameof(CurrentActiveTab), typeof(TerminalTabViewModel), typeof(WorkspaceWindow),
            new PropertyMetadata(null));

    public static readonly DependencyProperty CurrentSecondaryTabProperty =
        DependencyProperty.Register(nameof(CurrentSecondaryTab), typeof(TerminalTabViewModel), typeof(WorkspaceWindow),
            new PropertyMetadata(null));

    public static readonly DependencyProperty CurrentIsSplitViewProperty =
        DependencyProperty.Register(nameof(CurrentIsSplitView), typeof(bool), typeof(WorkspaceWindow),
            new PropertyMetadata(false));

    public static readonly DependencyProperty HasWindowTabsProperty =
        DependencyProperty.Register(nameof(HasWindowTabs), typeof(bool), typeof(WorkspaceWindow),
            new PropertyMetadata(false));

    public static readonly DependencyProperty IsSftpColumnOpenProperty =
        DependencyProperty.Register(nameof(IsSftpColumnOpen), typeof(bool), typeof(WorkspaceWindow),
            new PropertyMetadata(false));

    private readonly AppViewModel _vm;
    private readonly Dictionary<Guid, Border> _terminalDeckContainers = new();
    private readonly Dictionary<string, UIElement> _adminViews = new(StringComparer.OrdinalIgnoreCase);
    private readonly ObservableCollection<HostItemViewModel> _filteredHosts = [];
    private readonly HashSet<HostItemViewModel> _subscribedHosts = [];
    private readonly HashSet<TerminalTabViewModel> _subscribedTabs = [];

    private readonly DispatcherTimer _hostRefreshDebounceTimer;
    private readonly DispatcherTimer _layoutSaveDebounceTimer;
    private readonly DispatcherTimer _freshnessTimer;
    private readonly Action<AppThemeMode, bool> _themeAppliedHandler;

    private string _activeNavSection = "workspace";
    private string _activeHostFilter = "all";
    private bool _leftCollapsed;
    private bool _rightCollapsed;
    private bool _sftpOpen;
    private GridLength _savedLeftWidth = new(DefaultLeftSidebarWidth);
    private GridLength _savedSftpWidth = new(DefaultSftpColumnWidth);
    private GridLength _savedRightWidth = new(DefaultRightMonitorWidth);

    private bool _cpuCoresExpanded;
    private bool _containersExpanded;
    private bool _processesExpanded;
    private bool _historyDrawerOpen;
    private TimeSpan _historyWindow = TimeSpan.FromHours(1);
    private CancellationTokenSource? _historyCts;

    private TerminalTabViewModel? _localActiveTab;
    private TerminalTabViewModel? _localSecondaryTab;
    private bool _localIsSplitView;

    private bool _isSyncingAppearanceControls;
    private bool _isSyncingTerminalScrollBar;
    private bool _layoutRestored;
    private bool _allowCloseBypass;
    private bool _isClosingOrClosed;

    // Fluent in-window modal state
    private bool _modalIsInput;
    private Func<string, string?>? _modalValidate;
    private Action<string?>? _modalOnConfirm;

    public event Action<string>? AdminSectionSelected;

    public ContentControl AdminHostSlot => AdminViewHost;

    public ObservableCollection<TerminalTabViewModel> WindowTabs { get; } = [];

    public TerminalTabViewModel? CurrentActiveTab
    {
        get => (TerminalTabViewModel?)GetValue(CurrentActiveTabProperty);
        private set => SetValue(CurrentActiveTabProperty, value);
    }

    public TerminalTabViewModel? CurrentSecondaryTab
    {
        get => (TerminalTabViewModel?)GetValue(CurrentSecondaryTabProperty);
        private set => SetValue(CurrentSecondaryTabProperty, value);
    }

    public bool CurrentIsSplitView
    {
        get => (bool)GetValue(CurrentIsSplitViewProperty);
        private set => SetValue(CurrentIsSplitViewProperty, value);
    }

    public bool HasWindowTabs
    {
        get => (bool)GetValue(HasWindowTabsProperty);
        private set => SetValue(HasWindowTabsProperty, value);
    }

    public bool IsSftpColumnOpen
    {
        get => (bool)GetValue(IsSftpColumnOpenProperty);
        private set => SetValue(IsSftpColumnOpenProperty, value);
    }

    private Guid WindowOwnerId => Tag is Guid g ? g : Guid.Empty;
    private bool IsPrimaryWindow => WindowOwnerId == Guid.Empty;

    public WorkspaceWindow(AppViewModel viewModel)
    {
        InitializeComponent();
        _vm = viewModel ?? throw new ArgumentNullException(nameof(viewModel));
        DataContext = _vm;

        HostListBox.ItemsSource = _filteredHosts;

        _hostRefreshDebounceTimer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(120)
        };
        _hostRefreshDebounceTimer.Tick += OnHostRefreshDebounceTick;

        _layoutSaveDebounceTimer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(350)
        };
        _layoutSaveDebounceTimer.Tick += OnLayoutSaveDebounceTick;

        _freshnessTimer = new DispatcherTimer(DispatcherPriority.Background, Dispatcher)
        {
            Interval = TimeSpan.FromSeconds(1)
        };
        _freshnessTimer.Tick += OnFreshnessTimerTick;

        _themeAppliedHandler = (_, _) => Dispatcher.BeginInvoke(ApplyWindowChromeTheme);

        SourceInitialized += (_, _) => ApplyWindowChromeTheme();
        Loaded += OnWindowLoaded;
        Closed += OnWindowClosed;

        _vm.PropertyChanged += OnAppViewModelPropertyChanged;
        _vm.Tabs.CollectionChanged += OnTabsCollectionChanged;
        _vm.HostItems.CollectionChanged += OnHostItemsCollectionChanged;
        _vm.SftpPane.PropertyChanged += OnSftpPanePropertyChanged;
        _vm.OnThemeApplied += _themeAppliedHandler;

        InitializeAppearanceControls();
        SyncHostSubscriptions();
        RefreshFilteredHosts();
        SyncSftpPathBarFromViewModel();
        UpdateThemeToggleGlyph();
        UpdateCollapseRailVisuals();
        UpdateSftpToggleVisual();
        UpdateSplitButtonVisual();
        UpdateBroadcastVisual();
    }

    // -------------------------------------------------------------------------
    // Public API for App.xaml.cs Admin View Injection & Control
    // -------------------------------------------------------------------------

    public void RegisterAdminView(string section, UIElement view)
    {
        _adminViews[section] = view;
        if (string.Equals(_activeNavSection, section, StringComparison.OrdinalIgnoreCase))
        {
            AdminViewHost.Content = view;
        }
    }

    public void ShowAdminSection(string section, UIElement? explicitContent = null)
    {
        if (explicitContent is not null)
        {
            _adminViews[section] = explicitContent;
        }

        _activeNavSection = section;
        UpdateNavRailActiveState();

        WorkspaceGrid.Visibility = Visibility.Collapsed;
        AdminViewContainer.Visibility = Visibility.Visible;

        if (_adminViews.TryGetValue(section, out var view))
        {
            AdminViewHost.Content = view;
        }

        AdminSectionSelected?.Invoke(section);
    }

    public void ShowWorkspaceSection(bool openSftp = false)
    {
        _activeNavSection = "workspace";
        UpdateNavRailActiveState();
        AdminViewContainer.Visibility = Visibility.Collapsed;
        WorkspaceGrid.Visibility = Visibility.Visible;

        if (openSftp)
        {
            SetSftpColumnOpen(true, persist: _layoutRestored);
        }

        FocusActiveTerminal();
    }

    public void ForceClose()
    {
        _allowCloseBypass = true;
        Close();
    }

    // -------------------------------------------------------------------------
    // Window Lifecycle, Layout Restore & Persistence
    // -------------------------------------------------------------------------

    private void OnWindowLoaded(object sender, RoutedEventArgs e)
    {
        ApplyWindowChromeTheme();
        RestoreWorkspaceLayoutIfPrimary();
        SyncWindowTabsAndDeck();
        UpdateMaximizeRestoreGlyph();
        UpdateSftpToggleVisual();
        UpdateSplitButtonVisual();
        UpdateBroadcastVisual();
        SyncAppearanceControlsFromViewModel();
        SyncSftpPathBarFromViewModel();
        _freshnessTimer.Start();
        FocusActiveTerminal();
    }

    private void RestoreWorkspaceLayoutIfPrimary()
    {
        if (_layoutRestored) return;

        if (IsPrimaryWindow)
        {
            var settings = _vm.GetSettingsSnapshot();

            if (settings.WorkspaceWidth is double w && double.IsFinite(w) && w >= MinWidth)
            {
                Width = w;
            }
            if (settings.WorkspaceHeight is double h && double.IsFinite(h) && h >= MinHeight)
            {
                Height = h;
            }
            if (settings.WorkspaceLeft is double left && settings.WorkspaceTop is double top
                && double.IsFinite(left) && double.IsFinite(top))
            {
                WindowStartupLocation = WindowStartupLocation.Manual;
                Left = left;
                Top = top;
            }

            Win32WindowInterop.EnsureWindowOnVisibleScreen(this);

            if (settings.WorkspaceMaximized)
            {
                WindowState = WindowState.Maximized;
            }

            _savedLeftWidth = new GridLength(Math.Clamp(settings.LeftSidebarWidth, 180, 340));
            _savedRightWidth = new GridLength(Math.Clamp(settings.RightMonitorWidth, 236, 390));
            _savedSftpWidth = new GridLength(Math.Clamp(settings.SftpPaneWidth, 220, 460));

            SetLeftSidebarCollapsed(settings.LeftSidebarCollapsed, persist: false);
            SetRightMonitorCollapsed(settings.RightMonitorCollapsed, persist: false);
            SetSftpColumnOpen(settings.SftpPaneOpen || _vm.IsSftpVisible, persist: false);
        }
        else
        {
            // Secondary windows start clean with SFTP closed unless explicitly requested
            SetLeftSidebarCollapsed(false, persist: false);
            SetRightMonitorCollapsed(false, persist: false);
            SetSftpColumnOpen(false, persist: false);
        }

        _layoutRestored = true;
    }

    private void SchedulePersistWorkspaceLayout()
    {
        if (!IsPrimaryWindow || !_layoutRestored || _isClosingOrClosed) return;
        _layoutSaveDebounceTimer.Stop();
        _layoutSaveDebounceTimer.Start();
    }

    private void OnLayoutSaveDebounceTick(object? sender, EventArgs e)
    {
        _layoutSaveDebounceTimer.Stop();
        PersistWorkspaceLayoutNow();
    }

    private void PersistWorkspaceLayoutNow()
    {
        if (!IsPrimaryWindow || !_layoutRestored) return;

        var prev = _vm.GetSettingsSnapshot();
        bool maximized = WindowState == WindowState.Maximized;

        double? left = prev.WorkspaceLeft;
        double? top = prev.WorkspaceTop;
        double? width = prev.WorkspaceWidth;
        double? height = prev.WorkspaceHeight;

        if (WindowState == WindowState.Normal)
        {
            double w = ActualWidth >= MinWidth ? ActualWidth : Width;
            double h = ActualHeight >= MinHeight ? ActualHeight : Height;
            if (double.IsFinite(Left) && double.IsFinite(Top) && double.IsFinite(w) && double.IsFinite(h) && w >= 400 && h >= 300)
            {
                left = Left;
                top = Top;
                width = w;
                height = h;
            }
        }
        else if (RestoreBounds.Width >= 400 && RestoreBounds.Height >= 300
                 && double.IsFinite(RestoreBounds.Left) && double.IsFinite(RestoreBounds.Top))
        {
            left = RestoreBounds.Left;
            top = RestoreBounds.Top;
            width = RestoreBounds.Width;
            height = RestoreBounds.Height;
        }

        double leftWidth = _leftCollapsed
            ? _savedLeftWidth.Value
            : (LeftSidebarCol.ActualWidth >= 180 ? LeftSidebarCol.ActualWidth : _savedLeftWidth.Value);
        double rightWidth = _rightCollapsed
            ? _savedRightWidth.Value
            : (RightMonitorCol.ActualWidth >= 236 ? RightMonitorCol.ActualWidth : _savedRightWidth.Value);
        double sftpWidth = !_sftpOpen
            ? _savedSftpWidth.Value
            : (SftpCol.ActualWidth >= 220 ? SftpCol.ActualWidth : _savedSftpWidth.Value);

        _vm.SaveWorkspaceLayout(
            left: left,
            top: top,
            width: width,
            height: height,
            maximized: maximized,
            leftSidebarWidth: Math.Clamp(leftWidth, 180, 340),
            rightMonitorWidth: Math.Clamp(rightWidth, 236, 390),
            sftpPaneWidth: Math.Clamp(sftpWidth, 220, 460),
            leftCollapsed: _leftCollapsed,
            rightCollapsed: _rightCollapsed,
            sftpOpen: _sftpOpen);
    }

    private void OnWindowBoundsChanged(object? sender, EventArgs e)
    {
        if (IsLoaded && _layoutRestored && IsPrimaryWindow && WindowState != WindowState.Minimized)
        {
            SchedulePersistWorkspaceLayout();
        }
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e) => OnWindowBoundsChanged(sender, e);

    private void OnFreshnessTimerTick(object? sender, EventArgs e)
    {
        if (IsVisible && WindowState != WindowState.Minimized)
        {
            _vm.SelectedHost?.RefreshFreshness();
        }
    }

    private void ApplyWindowChromeTheme()
    {
        Win32WindowInterop.ApplyWindows11Chrome(this, _vm.IsDarkTheme, useAcrylic: false);
        UpdateThemeToggleGlyph();
    }

    private void UpdateThemeToggleGlyph()
    {
        if (ThemeSunIcon is not null && ThemeMoonIcon is not null)
        {
            ThemeSunIcon.Visibility = _vm.IsDarkTheme ? Visibility.Visible : Visibility.Collapsed;
            ThemeMoonIcon.Visibility = _vm.IsDarkTheme ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    private void OnWindowStateChanged(object? sender, EventArgs e)
    {
        UpdateMaximizeRestoreGlyph();
        RootWindowBorder.Margin = WindowState == WindowState.Maximized
            ? new Thickness(6)
            : new Thickness(0);
        SchedulePersistWorkspaceLayout();
    }

    private void UpdateMaximizeRestoreGlyph()
    {
        if (MaximizeBtn is not null)
        {
            MaximizeBtn.Content = WindowState == WindowState.Maximized ? "❐" : "□";
        }
    }

    private void OnMinimizeClick(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;

    private void OnMaximizeRestoreClick(object sender, RoutedEventArgs e) =>
        WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;

    private void OnCloseWindowClick(object sender, RoutedEventArgs e) => Close();

    private void OnWindowClosing(object? sender, CancelEventArgs e)
    {
        if (_allowCloseBypass)
        {
            _isClosingOrClosed = true;
            PersistWorkspaceLayoutNow();
            return;
        }

        if (_vm.HasActiveNonDemoTerminalsForWindow(WindowOwnerId))
        {
            e.Cancel = true;
            CloseConfirmOverlay.Visibility = Visibility.Visible;
            return;
        }

        _isClosingOrClosed = true;
        PersistWorkspaceLayoutNow();
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _isClosingOrClosed = true;

        _hostRefreshDebounceTimer.Stop();
        _hostRefreshDebounceTimer.Tick -= OnHostRefreshDebounceTick;

        _layoutSaveDebounceTimer.Stop();
        _layoutSaveDebounceTimer.Tick -= OnLayoutSaveDebounceTick;

        _freshnessTimer.Stop();
        _freshnessTimer.Tick -= OnFreshnessTimerTick;

        CancelHistoryRequest();

        _vm.PropertyChanged -= OnAppViewModelPropertyChanged;
        _vm.Tabs.CollectionChanged -= OnTabsCollectionChanged;
        _vm.HostItems.CollectionChanged -= OnHostItemsCollectionChanged;
        _vm.SftpPane.PropertyChanged -= OnSftpPanePropertyChanged;
        _vm.OnThemeApplied -= _themeAppliedHandler;

        foreach (var host in _subscribedHosts)
        {
            host.PropertyChanged -= OnHostItemPropertyChanged;
        }
        _subscribedHosts.Clear();

        foreach (var tab in _subscribedTabs)
        {
            tab.PropertyChanged -= OnOwnedTabPropertyChanged;
        }
        _subscribedTabs.Clear();

        // Detach ONLY terminals owned by this window
        foreach (var container in _terminalDeckContainers.Values)
        {
            container.Child = null;
        }
        _terminalDeckContainers.Clear();
        TerminalDeckGrid.Children.Clear();
    }

    private void OnCloseConfirmCancelClick(object sender, RoutedEventArgs e) =>
        CloseConfirmOverlay.Visibility = Visibility.Collapsed;

    private void OnCloseConfirmMinimizeClick(object sender, RoutedEventArgs e)
    {
        CloseConfirmOverlay.Visibility = Visibility.Collapsed;
        Hide();
    }

    private async void OnCloseConfirmDisconnectClick(object sender, RoutedEventArgs e)
    {
        CloseConfirmOverlay.Visibility = Visibility.Collapsed;
        await _vm.CloseTabsForWindowAsync(WindowOwnerId);
        _allowCloseBypass = true;
        Close();
    }

    // -------------------------------------------------------------------------
    // Global Keyboard Shortcuts (Zero POSIX Ctrl+W / Ctrl+B / Ctrl+K / Ctrl+T Hijack!)
    // -------------------------------------------------------------------------

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        var mods = Keyboard.Modifiers;
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;

        // Escape priority cascade
        if (key == Key.Escape)
        {
            if (SftpModalOverlay.Visibility == Visibility.Visible)
            {
                CloseSftpModal();
                e.Handled = true;
                return;
            }
            if (CloseConfirmOverlay.Visibility == Visibility.Visible)
            {
                CloseConfirmOverlay.Visibility = Visibility.Collapsed;
                e.Handled = true;
                return;
            }
            if (CommandPaletteOverlay.Visibility == Visibility.Visible)
            {
                CloseCommandPalette();
                e.Handled = true;
                return;
            }
            if (TerminalAppearancePopup.IsOpen)
            {
                TerminalAppearancePopup.IsOpen = false;
                FocusActiveTerminal();
                e.Handled = true;
                return;
            }
            if (_vm.SftpPane.IsEditorOpen)
            {
                RequestCloseSftpEditor();
                e.Handled = true;
                return;
            }
            if (CurrentActiveTab is { IsSearchOpen: true } tab)
            {
                tab.CloseSearch();
                FocusActiveTerminal();
                e.Handled = true;
                return;
            }
        }

        // Block workspace shortcuts while a blocking modal overlay is open
        if (SftpModalOverlay.Visibility == Visibility.Visible || CloseConfirmOverlay.Visibility == Visibility.Visible)
        {
            return;
        }

        bool isTextInputFocused = Keyboard.FocusedElement is TextBoxBase or PasswordBox;

        // Ctrl+Tab / Ctrl+Shift+Tab: Next / Previous tab in THIS window
        if ((mods & ModifierKeys.Control) != 0 && (mods & ModifierKeys.Alt) == 0 && key == Key.Tab)
        {
            if (WindowTabs.Count > 1)
            {
                CycleWindowTab(backward: (mods & ModifierKeys.Shift) != 0);
                e.Handled = true;
            }
            return;
        }

        // Ctrl+Shift+<Key>: Windows Terminal standard workspace & tab shortcuts
        if (mods == (ModifierKeys.Control | ModifierKeys.Shift))
        {
            switch (key)
            {
                case Key.T:
                    _ = OpenNewTabForCurrentHostAsync();
                    e.Handled = true;
                    return;
                case Key.W:
                    if (CurrentActiveTab is { } activeToClose)
                    {
                        _ = _vm.CloseTerminalTabAsync(activeToClose);
                        e.Handled = true;
                    }
                    return;
                case Key.P:
                    FocusHostSearchBox();
                    e.Handled = true;
                    return;
                case Key.B:
                    if (_activeNavSection != "workspace") ShowWorkspaceSection();
                    ToggleLeftSidebar();
                    e.Handled = true;
                    return;
                case Key.E:
                    if (_activeNavSection != "workspace") ShowWorkspaceSection();
                    ToggleSftpColumn();
                    e.Handled = true;
                    return;
                case Key.M:
                    if (_activeNavSection != "workspace") ShowWorkspaceSection();
                    ToggleRightMonitorColumn();
                    e.Handled = true;
                    return;
                case Key.F:
                    if (CurrentActiveTab is { } searchTab)
                    {
                        if (searchTab.IsSearchOpen)
                        {
                            searchTab.CloseSearch();
                            FocusActiveTerminal();
                        }
                        else
                        {
                            searchTab.OpenSearch();
                            Dispatcher.BeginInvoke(() => TerminalSearchInput.Focus());
                        }
                        e.Handled = true;
                    }
                    return;
                case Key.K:
                    ToggleCommandPalette();
                    e.Handled = true;
                    return;
            }
        }

        // Alt+Shift+D: Toggle split view (using resolved SystemKey!)
        if (mods == (ModifierKeys.Alt | ModifierKeys.Shift) && key == Key.D)
        {
            _ = ToggleWindowSplitViewAsync();
            e.Handled = true;
            return;
        }

        // Ctrl+1..4 & Ctrl+,: Nav sections (never touch Ctrl+W/B/K/T!)
        if (mods == ModifierKeys.Control && !isTextInputFocused)
        {
            switch (key)
            {
                case Key.D1:
                    ShowWorkspaceSection();
                    e.Handled = true;
                    return;
                case Key.D2:
                    ShowAdminSection("mesh");
                    e.Handled = true;
                    return;
                case Key.D3:
                    ShowAdminSection("jump");
                    e.Handled = true;
                    return;
                case Key.D4:
                    ShowAdminSection("alerts");
                    e.Handled = true;
                    return;
                case Key.OemComma:
                    ShowAdminSection("settings");
                    e.Handled = true;
                    return;
            }
        }
    }

    private void FocusHostSearchBox()
    {
        if (_activeNavSection != "workspace")
        {
            ShowWorkspaceSection();
        }
        if (_leftCollapsed)
        {
            SetLeftSidebarCollapsed(false, persist: true);
        }
        Dispatcher.BeginInvoke(() =>
        {
            HostSearchBox.Focus();
            HostSearchBox.SelectAll();
        });
    }

    private void CycleWindowTab(bool backward)
    {
        if (WindowTabs.Count <= 1) return;
        int currentIdx = CurrentActiveTab is not null ? WindowTabs.IndexOf(CurrentActiveTab) : -1;
        int nextIdx = currentIdx < 0
            ? 0
            : (currentIdx + (backward ? -1 : 1) + WindowTabs.Count) % WindowTabs.Count;
        ActivateTabInThisWindow(WindowTabs[nextIdx]);
    }

    // -------------------------------------------------------------------------
    // Per-Window Tab Ownership & Persistent NativeTerminalControl Deck
    // -------------------------------------------------------------------------

    private void OnTabsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (!IsLoaded) return;
        SyncWindowTabsAndDeck();
    }

    private void OnAppViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppViewModel.ActiveTab)
            or nameof(AppViewModel.SecondaryTab)
            or nameof(AppViewModel.IsSplitView))
        {
            if (IsPrimaryWindow && IsLoaded)
            {
                SyncWindowTabsAndDeck();
            }
        }
        else if (e.PropertyName == nameof(AppViewModel.IsBroadcastMode))
        {
            UpdateBroadcastVisual();
        }
        else if (e.PropertyName == nameof(AppViewModel.SelectedHost))
        {
            SyncHostListSelection();
            if (_historyDrawerOpen)
            {
                _ = LoadHistoryChartAsync();
            }
        }
        else if (e.PropertyName is nameof(AppViewModel.TerminalFontFamily)
                 or nameof(AppViewModel.TerminalFontSize)
                 or nameof(AppViewModel.SelectedTerminalThemeId))
        {
            SyncAppearanceControlsFromViewModel();
        }
        else if (e.PropertyName == nameof(AppViewModel.IsSftpVisible))
        {
            if (IsPrimaryWindow && IsLoaded && _vm.IsSftpVisible != _sftpOpen)
            {
                SetSftpColumnOpen(_vm.IsSftpVisible, persist: false);
            }
        }
    }

    private void OnOwnedTabPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (sender is not TerminalTabViewModel tab || tab.OwnerWindowId != WindowOwnerId) return;

        if (e.PropertyName == nameof(TerminalTabViewModel.IsActive) && !IsPrimaryWindow && tab.IsActive)
        {
            if (!ReferenceEquals(_localActiveTab, tab))
            {
                _localActiveTab = tab;
                if (ReferenceEquals(_localSecondaryTab, tab))
                {
                    _localSecondaryTab = WindowTabs.FirstOrDefault(t => !ReferenceEquals(t, tab));
                }
                UpdateWindowActiveReferences();
                UpdateTerminalDeckLayout();
            }
        }
        else if (ReferenceEquals(tab, CurrentActiveTab)
                 && e.PropertyName is nameof(TerminalTabViewModel.ScrollOffset)
                     or nameof(TerminalTabViewModel.ScrollbackCount)
                     or nameof(TerminalTabViewModel.ViewportRows))
        {
            SyncTerminalScrollBar();
        }
    }

    private void SyncWindowTabsAndDeck()
    {
        Guid ownerId = WindowOwnerId;
        var ownedTabs = _vm.Tabs.Where(t => t.OwnerWindowId == ownerId).ToList();
        var liveIds = new HashSet<Guid>(ownedTabs.Select(t => t.TabId));

        // Reconcile WindowTabs in-place
        for (int i = 0; i < ownedTabs.Count; i++)
        {
            var desired = ownedTabs[i];
            int existingIdx = WindowTabs.IndexOf(desired);
            if (existingIdx >= 0)
            {
                if (existingIdx != i) WindowTabs.Move(existingIdx, i);
            }
            else
            {
                WindowTabs.Insert(i, desired);
            }
        }
        while (WindowTabs.Count > ownedTabs.Count)
        {
            WindowTabs.RemoveAt(WindowTabs.Count - 1);
        }

        // Sync tab property subscriptions
        foreach (var staleSub in _subscribedTabs.Where(t => !liveIds.Contains(t.TabId)).ToList())
        {
            staleSub.PropertyChanged -= OnOwnedTabPropertyChanged;
            _subscribedTabs.Remove(staleSub);
        }
        foreach (var tab in ownedTabs)
        {
            if (_subscribedTabs.Add(tab))
            {
                tab.PropertyChanged += OnOwnedTabPropertyChanged;
            }
        }

        // Remove closed or no-longer-owned terminal wrappers
        foreach (var staleId in _terminalDeckContainers.Keys.Where(id => !liveIds.Contains(id)).ToList())
        {
            var container = _terminalDeckContainers[staleId];
            container.Child = null;
            TerminalDeckGrid.Children.Remove(container);
            _terminalDeckContainers.Remove(staleId);
        }

        // Mount ONLY tabs owned by THIS window (never steal another window's TerminalControl!)
        foreach (var tab in ownedTabs)
        {
            if (!_terminalDeckContainers.ContainsKey(tab.TabId))
            {
                DetachFromLogicalParent(tab.TerminalControl);

                var wrapper = new Border
                {
                    Child = tab.TerminalControl,
                    Visibility = Visibility.Collapsed
                };
                wrapper.PreviewMouseDown += (_, _) =>
                {
                    if (CurrentIsSplitView && ReferenceEquals(tab, CurrentSecondaryTab))
                    {
                        tab.TerminalControl.Focus();
                    }
                    else if (!ReferenceEquals(CurrentActiveTab, tab))
                    {
                        ActivateTabInThisWindow(tab);
                    }
                };
                _terminalDeckContainers[tab.TabId] = wrapper;
                TerminalDeckGrid.Children.Add(wrapper);
            }
        }

        HasWindowTabs = WindowTabs.Count > 0;
        UpdateWindowActiveReferences();
        UpdateTerminalDeckLayout();
    }

    private void UpdateWindowActiveReferences()
    {
        if (IsPrimaryWindow)
        {
            TerminalTabViewModel? primaryActive = _vm.ActiveTab is { } at && at.OwnerWindowId == WindowOwnerId
                ? at
                : WindowTabs.FirstOrDefault();
            TerminalTabViewModel? primarySecondary = _vm.SecondaryTab is { } st && st.OwnerWindowId == WindowOwnerId
                ? st
                : null;

            CurrentActiveTab = primaryActive;
            CurrentSecondaryTab = primarySecondary;
            CurrentIsSplitView = _vm.IsSplitView && primarySecondary is not null && !ReferenceEquals(primarySecondary, primaryActive);
        }
        else
        {
            if (_localActiveTab is null || !WindowTabs.Contains(_localActiveTab))
            {
                _localActiveTab = WindowTabs.FirstOrDefault(t => t.IsActive) ?? WindowTabs.FirstOrDefault();
            }

            if (_localActiveTab is not null && !_localActiveTab.IsActive)
            {
                foreach (var other in WindowTabs)
                {
                    if (!ReferenceEquals(other, _localActiveTab) && other.IsActive)
                    {
                        other.IsActive = false;
                    }
                }
                _localActiveTab.IsActive = true;
            }

            if (_localSecondaryTab is not null
                && (!WindowTabs.Contains(_localSecondaryTab) || ReferenceEquals(_localSecondaryTab, _localActiveTab)))
            {
                _localSecondaryTab.IsSecondaryVisible = false;
                _localSecondaryTab = WindowTabs.FirstOrDefault(t => !ReferenceEquals(t, _localActiveTab));
            }

            if (_localSecondaryTab is null)
            {
                _localIsSplitView = false;
            }
            else
            {
                _localSecondaryTab.IsSecondaryVisible = _localIsSplitView;
            }

            CurrentActiveTab = _localActiveTab;
            CurrentSecondaryTab = _localSecondaryTab;
            CurrentIsSplitView = _localIsSplitView && _localSecondaryTab is not null && !ReferenceEquals(_localSecondaryTab, _localActiveTab);
        }

        UpdateSplitButtonVisual();
        SyncTerminalScrollBar();
    }

    private void ActivateTabInThisWindow(TerminalTabViewModel tab)
    {
        if (tab.OwnerWindowId != WindowOwnerId) return;

        if (IsPrimaryWindow)
        {
            _vm.ActiveTab = tab;
        }
        else
        {
            foreach (var other in WindowTabs)
            {
                if (!ReferenceEquals(other, tab) && other.IsActive)
                {
                    other.IsActive = false;
                }
            }
            tab.IsActive = true;
            _localActiveTab = tab;
            if (ReferenceEquals(_localSecondaryTab, tab))
            {
                _localSecondaryTab = WindowTabs.FirstOrDefault(t => !ReferenceEquals(t, tab));
            }
            _vm.SelectedHost = tab.Host;
            UpdateWindowActiveReferences();
            UpdateTerminalDeckLayout();
        }
    }

    private async Task ToggleWindowSplitViewAsync()
    {
        if (IsPrimaryWindow)
        {
            await _vm.ToggleSplitViewAsync();
            return;
        }

        if (_localIsSplitView)
        {
            _localIsSplitView = false;
            if (_localSecondaryTab is not null) _localSecondaryTab.IsSecondaryVisible = false;
            UpdateWindowActiveReferences();
            UpdateTerminalDeckLayout();
            return;
        }

        TerminalTabViewModel? other = WindowTabs.FirstOrDefault(t => !ReferenceEquals(t, _localActiveTab));
        if (other is null)
        {
            var secondHost = _vm.HostItems.FirstOrDefault(h => h.Id != _localActiveTab?.Host.Id)
                ?? _localActiveTab?.Host
                ?? _vm.HostItems.FirstOrDefault();
            if (secondHost is not null)
            {
                other = await _vm.OpenTerminalTabAsync(
                    secondHost.Id,
                    focus: false,
                    forceNewTab: true,
                    ownerWindowId: WindowOwnerId);
            }
        }

        _localSecondaryTab = other;
        _localIsSplitView = other is not null;
        if (_localSecondaryTab is not null) _localSecondaryTab.IsSecondaryVisible = _localIsSplitView;
        UpdateWindowActiveReferences();
        UpdateTerminalDeckLayout();
    }

    private static void DetachFromLogicalParent(UIElement element)
    {
        if (element is not FrameworkElement fe) return;
        switch (fe.Parent)
        {
            case Decorator decorator:
                decorator.Child = null;
                break;
            case Panel panel:
                panel.Children.Remove(element);
                break;
            case ContentControl contentControl:
                contentControl.Content = null;
                break;
        }
    }

    private void UpdateTerminalDeckLayout()
    {
        var active = CurrentActiveTab;
        var secondary = CurrentSecondaryTab;
        bool split = CurrentIsSplitView && secondary is not null && !ReferenceEquals(secondary, active);

        SplitTermSplitterCol.Width = split ? new GridLength(4) : new GridLength(0);
        SecondaryTermCol.Width = split ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        SplitTermSplitter.Visibility = split ? Visibility.Visible : Visibility.Collapsed;

        foreach (var tab in WindowTabs)
        {
            if (!_terminalDeckContainers.TryGetValue(tab.TabId, out var wrapper)) continue;

            if (ReferenceEquals(tab, active))
            {
                Grid.SetColumn(wrapper, 0);
                wrapper.Visibility = Visibility.Visible;
            }
            else if (split && ReferenceEquals(tab, secondary))
            {
                Grid.SetColumn(wrapper, 2);
                wrapper.Visibility = Visibility.Visible;
            }
            else
            {
                wrapper.Visibility = Visibility.Collapsed;
            }
        }

        SyncTerminalScrollBar();
        FocusActiveTerminal();
    }

    private void FocusActiveTerminal()
    {
        if (_activeNavSection == "workspace"
            && !_vm.SftpPane.IsEditorOpen
            && CommandPaletteOverlay.Visibility != Visibility.Visible
            && SftpModalOverlay.Visibility != Visibility.Visible
            && CloseConfirmOverlay.Visibility != Visibility.Visible)
        {
            Dispatcher.BeginInvoke(() => CurrentActiveTab?.TerminalControl.Focus());
        }
    }

    private void SyncTerminalScrollBar()
    {
        if (TerminalScrollBar is null) return;
        var tab = CurrentActiveTab;
        if (tab is null)
        {
            TerminalScrollBar.Visibility = Visibility.Collapsed;
            return;
        }

        int sbCount = Math.Max(0, tab.ScrollbackCount);
        if (sbCount <= 0)
        {
            TerminalScrollBar.Visibility = Visibility.Collapsed;
            return;
        }

        int viewportRows = Math.Max(1, tab.ViewportRows);
        int offset = Math.Clamp(tab.ScrollOffset, 0, sbCount);

        _isSyncingTerminalScrollBar = true;
        try
        {
            TerminalScrollBar.Minimum = 0;
            TerminalScrollBar.Maximum = sbCount;
            TerminalScrollBar.ViewportSize = viewportRows;
            TerminalScrollBar.SmallChange = 3;
            TerminalScrollBar.LargeChange = Math.Max(1, viewportRows - 2);
            TerminalScrollBar.Value = Math.Clamp(sbCount - offset, 0, sbCount);
            TerminalScrollBar.Visibility = Visibility.Visible;
        }
        finally
        {
            _isSyncingTerminalScrollBar = false;
        }
    }

    private void OnTerminalScrollBarValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_isSyncingTerminalScrollBar || CurrentActiveTab is not { } tab) return;
        int sbCount = Math.Max(0, tab.ScrollbackCount);
        if (sbCount <= 0) return;

        int targetOffset = Math.Clamp((int)Math.Round(sbCount - e.NewValue), 0, sbCount);
        if (targetOffset != tab.ScrollOffset)
        {
            tab.ScrollToOffset(targetOffset);
        }
    }

    // Theme-safe dynamic resource references (never frozen FindResource!)
    private void UpdateSplitButtonVisual()
    {
        string key = CurrentIsSplitView ? "MintBrush" : "TextSecondaryBrush";
        SplitToggleBtn?.SetResourceReference(ForegroundProperty, key);
        InfoSplitBtn?.SetResourceReference(ForegroundProperty, key);
    }

    private void UpdateBroadcastVisual()
    {
        BroadcastDot?.SetResourceReference(Shape.FillProperty, _vm.IsBroadcastMode ? "CopperBrush" : "TextMutedBrush");
        BroadcastBtn?.SetResourceReference(ForegroundProperty, _vm.IsBroadcastMode ? "CopperBrush" : "TextSecondaryBrush");
    }

    private void UpdateSftpToggleVisual()
    {
        string key = _sftpOpen ? "MintBrush" : "TextSecondaryBrush";
        SftpToggleBtn?.SetResourceReference(ForegroundProperty, key);
        if (RailToggleSftpBtn is not null)
        {
            RailToggleSftpBtn.Tag = _sftpOpen ? "Active" : null;
            RailToggleSftpBtn.ToolTip = _sftpOpen ? "关闭 SFTP 文件浏览栏 (Ctrl+Shift+E)" : "打开 SFTP 文件浏览栏 (Ctrl+Shift+E)";
        }
    }

    // -------------------------------------------------------------------------
    // Title-Tab Bar, Tab Context Menu, Quick Host Picker & Navigation Rail
    // -------------------------------------------------------------------------

    private void OnTabStripPreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (sender is ScrollViewer sv)
        {
            sv.ScrollToHorizontalOffset(sv.HorizontalOffset - e.Delta * 0.55);
            e.Handled = true;
        }
    }

    private void OnTabHeaderMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is TerminalTabViewModel tab)
        {
            ShowWorkspaceSection();
            ActivateTabInThisWindow(tab);
        }
    }

    private void OnTabHeaderAuxMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton == MouseButton.Middle && sender is FrameworkElement fe && fe.DataContext is TerminalTabViewModel tab)
        {
            e.Handled = true;
            _ = _vm.CloseTerminalTabAsync(tab);
        }
    }

    private void OnCloseTabClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is FrameworkElement fe && fe.DataContext is TerminalTabViewModel tab)
        {
            _ = _vm.CloseTerminalTabAsync(tab);
        }
    }

    private static TerminalTabViewModel? GetTabFromMenuSender(object sender) =>
        sender is MenuItem mi && mi.DataContext is TerminalTabViewModel tab ? tab : null;

    private void OnTabCtxNewInCurrentDir(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            ShowWorkspaceSection();
            _ = _vm.OpenTerminalTabAsync(
                tab.Host.Id,
                focus: true,
                forceNewTab: true,
                ownerWindowId: WindowOwnerId,
                initialDirectory: tab.CurrentDirectory);
        }
    }

    private void OnTabCtxDuplicate(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            ShowWorkspaceSection();
            _ = _vm.OpenTerminalTabAsync(
                tab.Host.Id,
                focus: true,
                forceNewTab: true,
                ownerWindowId: WindowOwnerId);
        }
    }

    private void OnTabCtxCopyPath(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            try { Clipboard.SetText(tab.CurrentDirectory); } catch { }
        }
    }

    private void OnTabCtxClear(object sender, RoutedEventArgs e)
    {
        GetTabFromMenuSender(sender)?.ClearScreen();
    }

    private void OnTabCtxReconnect(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            _ = tab.ReconnectAsync();
        }
    }

    private void OnTabCtxCloseOthers(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            _ = _vm.CloseOtherTabsAsync(tab, WindowOwnerId);
        }
    }

    private void OnTabCtxClose(object sender, RoutedEventArgs e)
    {
        if (GetTabFromMenuSender(sender) is { } tab)
        {
            _ = _vm.CloseTerminalTabAsync(tab);
        }
    }

    private void OnNewTabClick(object sender, RoutedEventArgs e) => _ = OpenNewTabForCurrentHostAsync();

    private void OnNewTabPickerClick(object sender, RoutedEventArgs e)
    {
        if (_vm.HostItems.Count == 0)
        {
            _ = AddOrEditServerAsync(null);
            return;
        }

        var menu = new ContextMenu
        {
            PlacementTarget = NewTabBtn,
            Placement = PlacementMode.Bottom
        };

        foreach (var host in _vm.HostItems.OrderByDescending(h => h.IsStarred))
        {
            var captured = host;
            var dot = new Ellipse
            {
                Width = 7,
                Height = 7,
                VerticalAlignment = VerticalAlignment.Center
            };
            dot.SetResourceReference(Shape.FillProperty, ResolveToneBrushKey(captured.StatusTone));

            var item = new MenuItem
            {
                Header = captured.DisplayName,
                InputGestureText = captured.RouteSummary,
                Icon = dot
            };
            item.Click += (_, _) =>
            {
                ShowWorkspaceSection();
                _ = _vm.OpenTerminalTabAsync(captured.Id, focus: true, forceNewTab: true, ownerWindowId: WindowOwnerId);
            };
            menu.Items.Add(item);
        }

        menu.Items.Add(new Separator());
        var addItem = new MenuItem { Header = "+ 添加新服务器…" };
        addItem.Click += (_, _) => _ = AddOrEditServerAsync(null);
        menu.Items.Add(addItem);

        menu.IsOpen = true;
    }

    private async Task OpenNewTabForCurrentHostAsync()
    {
        ShowWorkspaceSection();
        var host = _vm.SelectedHost ?? _vm.HostItems.FirstOrDefault();
        if (host is null)
        {
            await AddOrEditServerAsync(null);
            return;
        }
        await _vm.OpenTerminalTabAsync(host.Id, focus: true, forceNewTab: true, ownerWindowId: WindowOwnerId);
    }

    private void OnToggleSftpClick(object sender, RoutedEventArgs e)
    {
        if (_activeNavSection != "workspace")
        {
            ShowWorkspaceSection();
        }
        ToggleSftpColumn();
    }

    private void OnCloseSftpClick(object sender, RoutedEventArgs e) => SetSftpColumnOpen(false, persist: true);

    private void OnToggleSplitClick(object sender, RoutedEventArgs e) => _ = ToggleWindowSplitViewAsync();
    private void OnOpenCommandPaletteClick(object sender, RoutedEventArgs e) => ToggleCommandPalette();
    private void OnToggleDesktopResidencyClick(object sender, RoutedEventArgs e) => _vm.ToggleDesktopResidency();

    private void OnNavWorkspaceClick(object sender, RoutedEventArgs e) => ShowWorkspaceSection();
    private void OnNavMeshClick(object sender, RoutedEventArgs e) => ShowAdminSection("mesh");
    private void OnNavJumpClick(object sender, RoutedEventArgs e) => ShowAdminSection("jump");
    private void OnNavAlertsClick(object sender, RoutedEventArgs e) => ShowAdminSection("alerts");
    private void OnNavSettingsClick(object sender, RoutedEventArgs e) => ShowAdminSection("settings");

    private void OnQuickToggleThemeClick(object sender, RoutedEventArgs e) =>
        _vm.ApplyTheme(_vm.IsDarkTheme ? AppThemeMode.Light : AppThemeMode.Dark);

    private void OnRailToggleLeftClick(object sender, RoutedEventArgs e)
    {
        if (_activeNavSection != "workspace") ShowWorkspaceSection();
        ToggleLeftSidebar();
    }

    private void OnRailToggleSftpClick(object sender, RoutedEventArgs e)
    {
        if (_activeNavSection != "workspace") ShowWorkspaceSection();
        ToggleSftpColumn();
    }

    private void OnRailToggleRightClick(object sender, RoutedEventArgs e)
    {
        if (_activeNavSection != "workspace") ShowWorkspaceSection();
        ToggleRightMonitorColumn();
    }

    private void OnOpenAccountDialogClick(object sender, RoutedEventArgs e)
    {
        var dialog = new AccountDialog(_vm) { Owner = this };
        dialog.ShowDialog();
    }

    private void UpdateCollapseRailVisuals()
    {
        if (RailLeftFillRect is not null)
        {
            RailLeftFillRect.Visibility = _leftCollapsed ? Visibility.Collapsed : Visibility.Visible;
        }
        if (RailRightFillRect is not null)
        {
            RailRightFillRect.Visibility = _rightCollapsed ? Visibility.Collapsed : Visibility.Visible;
        }
        if (RailToggleLeftBtn is not null)
        {
            RailToggleLeftBtn.ToolTip = _leftCollapsed ? "展开左侧服务器栏 (Ctrl+Shift+B)" : "折叠左侧服务器栏 (Ctrl+Shift+B)";
        }
        if (RailToggleRightBtn is not null)
        {
            RailToggleRightBtn.ToolTip = _rightCollapsed ? "展开右侧监控栏 (Ctrl+Shift+M)" : "折叠右侧监控栏 (Ctrl+Shift+M)";
        }
    }

    private void UpdateNavRailActiveState()
    {
        RailWorkspaceBtn.Tag = _activeNavSection == "workspace" ? "Active" : null;
        RailMeshBtn.Tag = _activeNavSection == "mesh" ? "Active" : null;
        RailJumpBtn.Tag = _activeNavSection == "jump" ? "Active" : null;
        RailAlertsBtn.Tag = _activeNavSection == "alerts" ? "Active" : null;
        RailSettingsBtn.Tag = _activeNavSection == "settings" ? "Active" : null;
    }

    // -------------------------------------------------------------------------
    // 4-Column Panel Collapsing, Independent SFTP Toggle & GridSplitter Reset
    // -------------------------------------------------------------------------

    private void ToggleLeftSidebar() => SetLeftSidebarCollapsed(!_leftCollapsed, persist: true);

    private void SetLeftSidebarCollapsed(bool collapsed, bool persist)
    {
        if (collapsed)
        {
            if (!_leftCollapsed && LeftSidebarCol.ActualWidth >= 180)
            {
                _savedLeftWidth = new GridLength(Math.Clamp(LeftSidebarCol.ActualWidth, 180, 340));
            }
            LeftSidebarCol.MinWidth = 0;
            LeftSidebarCol.Width = new GridLength(0);
            LeftSplitterCol.Width = new GridLength(0);
            LeftSidebarBorder.Visibility = Visibility.Collapsed;
            LeftSplitter.Visibility = Visibility.Collapsed;
            _leftCollapsed = true;
        }
        else
        {
            LeftSidebarCol.MinWidth = 180;
            LeftSidebarCol.Width = _savedLeftWidth;
            LeftSplitterCol.Width = new GridLength(4);
            LeftSidebarBorder.Visibility = Visibility.Visible;
            LeftSplitter.Visibility = Visibility.Visible;
            _leftCollapsed = false;
        }

        UpdateCollapseRailVisuals();
        if (persist) SchedulePersistWorkspaceLayout();
    }

    private void ToggleSftpColumn() => SetSftpColumnOpen(!_sftpOpen, persist: true);

    private void SetSftpColumnOpen(bool open, bool persist)
    {
        if (open)
        {
            SftpCol.MinWidth = 220;
            SftpCol.Width = _savedSftpWidth;
            SftpSplitterCol.Width = new GridLength(4);
            SftpColumnBorder.Visibility = Visibility.Visible;
            SftpSplitter.Visibility = Visibility.Visible;
            _sftpOpen = true;
        }
        else
        {
            if (_sftpOpen && SftpCol.ActualWidth >= 220)
            {
                _savedSftpWidth = new GridLength(Math.Clamp(SftpCol.ActualWidth, 220, 460));
            }
            SftpCol.MinWidth = 0;
            SftpCol.Width = new GridLength(0);
            SftpSplitterCol.Width = new GridLength(0);
            SftpColumnBorder.Visibility = Visibility.Collapsed;
            SftpSplitter.Visibility = Visibility.Collapsed;
            _sftpOpen = false;
        }

        IsSftpColumnOpen = _sftpOpen;
        _vm.SetSftpVisible(_sftpOpen);
        UpdateSftpToggleVisual();
        if (persist) SchedulePersistWorkspaceLayout();
    }

    private void ToggleRightMonitorColumn() => SetRightMonitorCollapsed(!_rightCollapsed, persist: true);

    private void SetRightMonitorCollapsed(bool collapsed, bool persist)
    {
        if (collapsed)
        {
            if (!_rightCollapsed && RightMonitorCol.ActualWidth >= 236)
            {
                _savedRightWidth = new GridLength(Math.Clamp(RightMonitorCol.ActualWidth, 236, 390));
            }
            RightMonitorCol.MinWidth = 0;
            RightMonitorCol.Width = new GridLength(0);
            RightSplitterCol.Width = new GridLength(0);
            RightMonitorBorder.Visibility = Visibility.Collapsed;
            RightSplitter.Visibility = Visibility.Collapsed;
            _rightCollapsed = true;
        }
        else
        {
            RightMonitorCol.MinWidth = 236;
            RightMonitorCol.Width = _savedRightWidth;
            RightSplitterCol.Width = new GridLength(4);
            RightMonitorBorder.Visibility = Visibility.Visible;
            RightSplitter.Visibility = Visibility.Visible;
            _rightCollapsed = false;
        }

        UpdateCollapseRailVisuals();
        if (persist) SchedulePersistWorkspaceLayout();
    }

    private void OnLayoutSplitterDragCompleted(object sender, DragCompletedEventArgs e)
    {
        if (!_leftCollapsed && LeftSidebarCol.ActualWidth >= 180)
        {
            _savedLeftWidth = new GridLength(Math.Clamp(LeftSidebarCol.ActualWidth, 180, 340));
        }
        if (_sftpOpen && SftpCol.ActualWidth >= 220)
        {
            _savedSftpWidth = new GridLength(Math.Clamp(SftpCol.ActualWidth, 220, 460));
        }
        if (!_rightCollapsed && RightMonitorCol.ActualWidth >= 236)
        {
            _savedRightWidth = new GridLength(Math.Clamp(RightMonitorCol.ActualWidth, 236, 390));
        }
        SchedulePersistWorkspaceLayout();
    }

    private void OnLeftSplitterDoubleClick(object sender, MouseButtonEventArgs e)
    {
        _savedLeftWidth = new GridLength(DefaultLeftSidebarWidth);
        if (!_leftCollapsed) LeftSidebarCol.Width = _savedLeftWidth;
        SchedulePersistWorkspaceLayout();
    }

    private void OnSftpSplitterDoubleClick(object sender, MouseButtonEventArgs e)
    {
        _savedSftpWidth = new GridLength(DefaultSftpColumnWidth);
        if (_sftpOpen) SftpCol.Width = _savedSftpWidth;
        SchedulePersistWorkspaceLayout();
    }

    private void OnRightSplitterDoubleClick(object sender, MouseButtonEventArgs e)
    {
        _savedRightWidth = new GridLength(DefaultRightMonitorWidth);
        if (!_rightCollapsed) RightMonitorCol.Width = _savedRightWidth;
        SchedulePersistWorkspaceLayout();
    }

    private void OnSplitTermSplitterDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (CurrentIsSplitView)
        {
            PrimaryTermCol.Width = new GridLength(1, GridUnitType.Star);
            SecondaryTermCol.Width = new GridLength(1, GridUnitType.Star);
        }
    }

    // -------------------------------------------------------------------------
    // Left Host Sidebar: Live Subscriptions, Debounced In-Place Filtering, Context Menu
    // -------------------------------------------------------------------------

    private void OnHostItemsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        SyncHostSubscriptions();
        RefreshFilteredHosts();
    }

    private void SyncHostSubscriptions()
    {
        var live = new HashSet<HostItemViewModel>(_vm.HostItems);
        foreach (var stale in _subscribedHosts.Where(h => !live.Contains(h)).ToList())
        {
            stale.PropertyChanged -= OnHostItemPropertyChanged;
            _subscribedHosts.Remove(stale);
        }
        foreach (var host in _vm.HostItems)
        {
            if (_subscribedHosts.Add(host))
            {
                host.PropertyChanged += OnHostItemPropertyChanged;
            }
        }
    }

    private void OnHostItemPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(HostItemViewModel.IsOnline)
            or nameof(HostItemViewModel.IsConnecting)
            or nameof(HostItemViewModel.HasAlert)
            or nameof(HostItemViewModel.HostKeyChanged)
            or nameof(HostItemViewModel.DisplayName)
            or nameof(HostItemViewModel.IsStarred))
        {
            ScheduleHostFilterRefresh();
        }
    }

    private void ScheduleHostFilterRefresh()
    {
        if (_isClosingOrClosed) return;
        if (!Dispatcher.CheckAccess())
        {
            Dispatcher.BeginInvoke(ScheduleHostFilterRefresh);
            return;
        }
        _hostRefreshDebounceTimer.Stop();
        _hostRefreshDebounceTimer.Start();
    }

    private void OnHostRefreshDebounceTick(object? sender, EventArgs e)
    {
        _hostRefreshDebounceTimer.Stop();
        RefreshFilteredHosts();
    }

    private void OnHostSearchTextChanged(object sender, TextChangedEventArgs e) => RefreshFilteredHosts();

    private void OnClearHostSearchClick(object sender, RoutedEventArgs e)
    {
        HostSearchBox.Text = string.Empty;
        HostSearchBox.Focus();
    }

    private void OnFilterClick(object sender, RoutedEventArgs e)
    {
        if (sender == FilterAllBtn) _activeHostFilter = "all";
        else if (sender == FilterOnlineBtn) _activeHostFilter = "online";
        else if (sender == FilterAlertBtn) _activeHostFilter = "alert";
        else if (sender == FilterOfflineBtn) _activeHostFilter = "offline";

        FilterAllBtn.Tag = _activeHostFilter == "all" ? "Active" : null;
        FilterOnlineBtn.Tag = _activeHostFilter == "online" ? "Active" : null;
        FilterAlertBtn.Tag = _activeHostFilter == "alert" ? "Active" : null;
        FilterOfflineBtn.Tag = _activeHostFilter == "offline" ? "Active" : null;

        RefreshFilteredHosts();
    }

    private void UpdateFilterChipCounts()
    {
        int total = _vm.HostItems.Count;
        int online = 0;
        int alert = 0;
        int offline = 0;

        foreach (var h in _vm.HostItems)
        {
            if (h.IsOnline) online++;
            if (h.HasAlert || h.HostKeyChanged) alert++;
            if (!h.IsOnline && !h.IsConnecting) offline++;
        }

        if (FilterAllBtn is not null) FilterAllBtn.Content = $"全部 {total}";
        if (FilterOnlineBtn is not null) FilterOnlineBtn.Content = $"在线 {online}";
        if (FilterAlertBtn is not null) FilterAlertBtn.Content = $"异常 {alert}";
        if (FilterOfflineBtn is not null) FilterOfflineBtn.Content = $"离线 {offline}";
    }

    private void RefreshFilteredHosts()
    {
        UpdateFilterChipCounts();
        if (HostListBox is null) return;

        string query = (HostSearchBox?.Text ?? string.Empty).Trim();
        var desired = _vm.HostItems.Where(h =>
        {
            bool matchFilter = _activeHostFilter switch
            {
                "online" => h.IsOnline,
                "alert" => h.HasAlert || h.HostKeyChanged,
                "offline" => !h.IsOnline && !h.IsConnecting,
                _ => true
            };
            if (!matchFilter) return false;

            if (string.IsNullOrEmpty(query)) return true;
            return h.DisplayName.Contains(query, StringComparison.OrdinalIgnoreCase)
                || h.Server.Host.Contains(query, StringComparison.OrdinalIgnoreCase)
                || h.RouteSummary.Contains(query, StringComparison.OrdinalIgnoreCase);
        })
        .OrderByDescending(h => h.IsStarred)
        .ToList();

        // In-place reconciliation preserves scroll offset & mounted visual containers!
        for (int i = 0; i < desired.Count; i++)
        {
            var target = desired[i];
            int existingIdx = _filteredHosts.IndexOf(target);
            if (existingIdx >= 0)
            {
                if (existingIdx != i) _filteredHosts.Move(existingIdx, i);
            }
            else
            {
                _filteredHosts.Insert(i, target);
            }
        }

        while (_filteredHosts.Count > desired.Count)
        {
            _filteredHosts.RemoveAt(_filteredHosts.Count - 1);
        }

        SyncHostListSelection();
    }

    private void SyncHostListSelection()
    {
        if (_vm.SelectedHost is not null
            && _filteredHosts.Contains(_vm.SelectedHost)
            && !ReferenceEquals(HostListBox.SelectedItem, _vm.SelectedHost))
        {
            HostListBox.SelectedItem = _vm.SelectedHost;
        }
    }

    private void OnHostSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (HostListBox.SelectedItem is HostItemViewModel host)
        {
            _vm.SelectedHost = host;
        }
    }

    private void OnHostDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (HostListBox.SelectedItem is HostItemViewModel host)
        {
            _ = _vm.OpenTerminalTabAsync(host.Id, focus: true, ownerWindowId: WindowOwnerId);
        }
    }

    private void OnToggleStarClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is FrameworkElement fe && fe.DataContext is HostItemViewModel host)
        {
            _vm.ToggleStarHost(host.Id);
            RefreshFilteredHosts();
        }
    }

    private void OnAddServerClick(object sender, RoutedEventArgs e) => _ = AddOrEditServerAsync(null);

    private async Task AddOrEditServerAsync(ServerDefinition? existing, string? preselectedPeerId = null)
    {
        bool? initialCompact = existing is not null ? _vm.GetHostCompactMode(existing.Id) : false;
        var dialog = new ServerEditorDialog(
            existing,
            _vm.JumpChannels,
            _vm.MeshStatus?.Peers,
            preselectedPeerId,
            _vm.IsDarkTheme,
            initialCompact)
        {
            Owner = this
        };

        if (dialog.ShowDialog() == true && dialog.ResultServer is not null)
        {
            await _vm.SaveServerAsync(
                dialog.ResultServer,
                dialog.ResultPassword,
                dialog.RememberPassword,
                dialog.ConnectNow,
                dialog.CompactWidget);
            RefreshFilteredHosts();
        }
    }

    private static HostItemViewModel? GetHostFromMenuSender(object sender) =>
        sender is MenuItem mi && mi.DataContext is HostItemViewModel h ? h : null;

    private void OnHostCtxOpenTerminal(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h)
        {
            ShowWorkspaceSection();
            _ = _vm.OpenTerminalTabAsync(h.Id, focus: true, forceNewTab: true, ownerWindowId: WindowOwnerId);
        }
    }

    private void OnHostCtxOpenNewWindow(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h)
        {
            _vm.OpenWorkspace(h.Id, openSftp: false, newWindow: true);
        }
    }

    private void OnHostCtxOpenSftp(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h)
        {
            ShowWorkspaceSection();
            _vm.SelectedHost = h;
            SetSftpColumnOpen(true, persist: true);
        }
    }

    private void OnHostCtxDetachedWidget(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _vm.ShowDetachedWidget(h.Id);
    }

    private void OnHostCtxStartMonitor(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = _vm.StartMonitoringAsync(h.Id);
    }

    private void OnHostCtxStopMonitor(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = _vm.StopMonitoringAsync(h.Id);
    }

    private void OnHostCtxEdit(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = AddOrEditServerAsync(h.Server);
    }

    private async void OnHostCtxResetTrustAndReconnect(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h)
        {
            await _vm.ResetHostTrustAsync(h.Id);
            _ = _vm.StartMonitoringAsync(h.Id);
        }
    }

    private void OnHostCtxResetTrust(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = _vm.ResetHostTrustAsync(h.Id);
    }

    private void OnHostCtxForgetCreds(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = _vm.ForgetServerCredentialsAsync(h.Id);
    }

    private void OnHostCtxDelete(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is not { } h) return;
        ShowConfirmModal(
            title: "删除服务器",
            message: $"确认删除服务器「{h.DisplayName}」？已保存的凭据、监控与该主机的终端标签页也会一并清理。",
            confirmText: "删除服务器",
            isDanger: true,
            onConfirm: () => _ = _vm.DeleteServerAsync(h.Id));
    }

    // -------------------------------------------------------------------------
    // Independent SFTP Column, Path Bar, Recursive Transfers & Fluent Modal
    // -------------------------------------------------------------------------

    private void OnSftpPanePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(SftpPaneViewModel.CurrentPath))
        {
            Dispatcher.BeginInvoke(SyncSftpPathBarFromViewModel);
        }
    }

    private void SyncSftpPathBarFromViewModel()
    {
        if (SftpPathInput is not null && !SftpPathInput.IsKeyboardFocused)
        {
            SftpPathInput.Text = _vm.SftpPane.CurrentPath;
        }
    }

    private void OnSftpPathInputKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            string target = SftpPathInput.Text.Trim();
            if (!string.IsNullOrEmpty(target))
            {
                _ = _vm.SftpPane.NavigateToAsync(target);
            }
            FocusActiveTerminal();
        }
        else if (e.Key == Key.Escape)
        {
            e.Handled = true;
            SftpPathInput.Text = _vm.SftpPane.CurrentPath;
            FocusActiveTerminal();
        }
    }

    private void OnSftpPathInputLostFocus(object sender, RoutedEventArgs e)
    {
        SftpPathInput.Text = _vm.SftpPane.CurrentPath;
    }

    private void OnClearSftpSearchClick(object sender, RoutedEventArgs e)
    {
        _vm.SftpPane.SearchQuery = string.Empty;
        SftpSearchBox.Focus();
    }

    private void OnSftpBackClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.NavigateBackAsync();
    private void OnSftpUpClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.NavigateUpAsync();
    private void OnSftpRefreshClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.RefreshAsync();
    private void OnSftpClearTransfersClick(object sender, RoutedEventArgs e) => _vm.SftpPane.ClearCompletedTransfers();

    private void OnSftpCancelTransferClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is SftpTransferItemViewModel item)
        {
            _vm.SftpPane.CancelTransfer(item.TaskId);
        }
    }

    private void OnSftpBreadcrumbClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is SftpBreadcrumbItem crumb)
        {
            _ = _vm.SftpPane.NavigateToAsync(crumb.Path);
        }
    }

    private void OnSftpNewFolderClick(object sender, RoutedEventArgs e)
    {
        ShowInputModal(
            title: "新建远程文件夹",
            message: $"将在 {_vm.SftpPane.CurrentPath} 下创建新目录：",
            initialValue: "new-folder",
            confirmText: "创建",
            validate: name => string.IsNullOrWhiteSpace(name) || name.Contains('/') ? "请输入有效的单级文件夹名称（不能包含 /）。" : null,
            onConfirm: name => _ = _vm.SftpPane.CreateDirectoryAsync(name));
    }

    private void OnSftpUploadClick(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "选择要上传到当前远程目录的文件",
            Multiselect = true
        };
        if (dialog.ShowDialog(this) == true && dialog.FileNames.Length > 0)
        {
            _ = _vm.SftpPane.UploadPathsAsync(dialog.FileNames);
        }
    }

    private void OnSftpUploadFolderClick(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog
        {
            Title = "选择要递归上传到当前远程目录的文件夹",
            Multiselect = true
        };
        if (dialog.ShowDialog(this) == true)
        {
            string[] folders = dialog.FolderNames is { Length: > 0 }
                ? dialog.FolderNames
                : (!string.IsNullOrWhiteSpace(dialog.FolderName) ? [dialog.FolderName] : Array.Empty<string>());
            if (folders.Length > 0)
            {
                _ = _vm.SftpPane.UploadPathsAsync(folders);
            }
        }
    }

    private void OnSftpDragOver(object sender, DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnSftpFilesDrop(object sender, DragEventArgs e)
    {
        if (e.Data.GetDataPresent(DataFormats.FileDrop) && e.Data.GetData(DataFormats.FileDrop) is string[] paths && paths.Length > 0)
        {
            _ = _vm.SftpPane.UploadPathsAsync(paths);
        }
    }

    private void OnSftpEntryDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (SftpFileListBox.SelectedItem is not SftpFileItemViewModel item) return;
        if (item.IsDirectory)
        {
            _ = _vm.SftpPane.NavigateToAsync(item.Path);
        }
        else
        {
            _ = _vm.SftpPane.OpenTextEditorAsync(item.Entry);
        }
    }

    private static SftpFileItemViewModel? GetSftpItemFromSender(object sender) =>
        sender is MenuItem mi && mi.DataContext is SftpFileItemViewModel item ? item : null;

    private void OnSftpCtxEditText(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is { } item && !item.IsDirectory)
        {
            _ = _vm.SftpPane.OpenTextEditorAsync(item.Entry);
        }
    }

    private void OnSftpCtxDownload(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;

        if (item.IsDirectory)
        {
            var folderDlg = new OpenFolderDialog
            {
                Title = $"选择下载文件夹「{item.Name}」的本地保存目录"
            };
            if (folderDlg.ShowDialog(this) == true && !string.IsNullOrWhiteSpace(folderDlg.FolderName))
            {
                _ = _vm.SftpPane.DownloadEntryAsync(item.Entry, folderDlg.FolderName);
            }
            return;
        }

        var saveDlg = new SaveFileDialog
        {
            Title = $"下载 {item.Name}",
            FileName = item.Name
        };
        if (saveDlg.ShowDialog(this) == true)
        {
            _ = _vm.SftpPane.DownloadEntryAsync(item.Entry, saveDlg.FileName);
        }
    }

    private void OnSftpCtxRename(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        ShowInputModal(
            title: "重命名",
            message: $"请输入「{item.Name}」的新名称：",
            initialValue: item.Name,
            confirmText: "重命名",
            validate: next => string.IsNullOrWhiteSpace(next) || next.Contains('/') ? "名称不能为空且不能包含 /。" : null,
            onConfirm: next =>
            {
                if (!string.Equals(next, item.Name, StringComparison.Ordinal))
                {
                    _ = _vm.SftpPane.RenameEntryAsync(item.Entry, next);
                }
            });
    }

    private void OnSftpCtxChmod(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        ShowInputModal(
            title: "修改权限 (chmod)",
            message: $"修改「{item.Name}」的八进制权限（如 644 / 755）：",
            initialValue: item.PermissionText,
            confirmText: "应用权限",
            validate: raw => SSHMon.Core.Sftp.SftpDirectoryEntry.ParseOctalPermissions(raw) is null
                ? "请输入 3~4 位八进制权限数字（0-7，如 644 或 0755）。"
                : null,
            onConfirm: octal => _ = _vm.SftpPane.ChangePermissionsAsync(item.Entry, octal));
    }

    private void OnSftpCtxCopyPath(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is { } item)
        {
            try { Clipboard.SetText(item.Path); } catch { }
        }
    }

    private async void OnSftpCtxInsertPathToTerminal(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        string escaped = EscapePosixSingleQuotes(item.Path);

        if (CurrentActiveTab is { } activeTab)
        {
            await activeTab.SendCommandAsync(escaped, execute: false);
            FocusActiveTerminal();
        }
        else if (_vm.SftpPane.ActiveHost is { } host)
        {
            await RunCommandInWindowTerminalAsync(host.Id, escaped, execute: false);
        }
    }

    private void OnSftpCtxDelete(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        string kindLabel = item.IsDirectory ? "目录（含内部所有子文件）" : "文件";
        ShowConfirmModal(
            title: "删除远端项",
            message: $"确认永久删除远端{kindLabel}「{item.Name}」？此操作不可撤销。",
            confirmText: "确认删除",
            isDanger: true,
            onConfirm: () => _ = _vm.SftpPane.DeleteEntryAsync(item.Entry));
    }

    private void OnSftpEditorSaveClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.SaveEditorAsync();

    private void OnSftpEditorCloseClick(object sender, RoutedEventArgs e) => RequestCloseSftpEditor();

    private void RequestCloseSftpEditor()
    {
        if (!_vm.SftpPane.IsEditorOpen) return;

        if (_vm.SftpPane.EditorIsDirty)
        {
            ShowConfirmModal(
                title: "放弃未保存更改？",
                message: $"文件「{_vm.SftpPane.EditorFileName}」存在尚未保存的修改。是否放弃修改并关闭编辑器？",
                confirmText: "放弃并关闭",
                isDanger: true,
                onConfirm: () =>
                {
                    _vm.SftpPane.CloseEditor();
                    FocusActiveTerminal();
                });
            return;
        }

        _vm.SftpPane.CloseEditor();
        FocusActiveTerminal();
    }

    private void OnSftpEditorKeyDown(object sender, KeyEventArgs e)
    {
        if ((Keyboard.Modifiers & ModifierKeys.Control) != 0 && e.Key == Key.S)
        {
            e.Handled = true;
            _ = _vm.SftpPane.SaveEditorAsync();
        }
    }

    // -------------------------------------------------------------------------
    // Fluent In-Window Modal Overlay Helper
    // -------------------------------------------------------------------------

    private void ShowInputModal(
        string title,
        string message,
        string initialValue,
        string confirmText,
        Func<string, string?>? validate,
        Action<string> onConfirm)
    {
        _modalIsInput = true;
        _modalValidate = validate;
        _modalOnConfirm = val => onConfirm(val ?? string.Empty);

        SftpModalTitle.Text = title;
        SftpModalMessage.Text = message;
        SftpModalInput.Text = initialValue;
        SftpModalInput.Visibility = Visibility.Visible;
        SftpModalError.Visibility = Visibility.Collapsed;
        SftpModalError.Text = string.Empty;
        SftpModalConfirmBtn.Content = confirmText;
        ApplyModalConfirmButtonStyle(isDanger: false);

        SftpModalOverlay.Visibility = Visibility.Visible;
        Dispatcher.BeginInvoke(() =>
        {
            SftpModalInput.Focus();
            SftpModalInput.SelectAll();
        });
    }

    private void ShowConfirmModal(
        string title,
        string message,
        string confirmText,
        bool isDanger,
        Action onConfirm)
    {
        _modalIsInput = false;
        _modalValidate = null;
        _modalOnConfirm = _ => onConfirm();

        SftpModalTitle.Text = title;
        SftpModalMessage.Text = message;
        SftpModalInput.Visibility = Visibility.Collapsed;
        SftpModalError.Visibility = Visibility.Collapsed;
        SftpModalError.Text = string.Empty;
        SftpModalConfirmBtn.Content = confirmText;
        ApplyModalConfirmButtonStyle(isDanger);

        SftpModalOverlay.Visibility = Visibility.Visible;
        Dispatcher.BeginInvoke(() => SftpModalConfirmBtn.Focus());
    }

    private void ApplyModalConfirmButtonStyle(bool isDanger)
    {
        if (isDanger)
        {
            SftpModalConfirmBtn.SetResourceReference(StyleProperty, "OutlineButtonStyle");
            SftpModalConfirmBtn.SetResourceReference(ForegroundProperty, "CoralBrush");
            SftpModalConfirmBtn.SetResourceReference(BorderBrushProperty, "CoralBrush");
        }
        else
        {
            SftpModalConfirmBtn.ClearValue(ForegroundProperty);
            SftpModalConfirmBtn.ClearValue(BorderBrushProperty);
            SftpModalConfirmBtn.SetResourceReference(StyleProperty, "AccentButtonStyle");
        }
    }

    private void CloseSftpModal()
    {
        SftpModalOverlay.Visibility = Visibility.Collapsed;
        _modalValidate = null;
        _modalOnConfirm = null;
        FocusActiveTerminal();
    }

    private void ConfirmSftpModal()
    {
        if (_modalIsInput)
        {
            string value = SftpModalInput.Text.Trim();
            string? err = _modalValidate?.Invoke(value);
            if (!string.IsNullOrEmpty(err))
            {
                SftpModalError.Text = err;
                SftpModalError.Visibility = Visibility.Visible;
                SftpModalInput.Focus();
                return;
            }

            var callback = _modalOnConfirm;
            CloseSftpModal();
            callback?.Invoke(value);
        }
        else
        {
            var callback = _modalOnConfirm;
            CloseSftpModal();
            callback?.Invoke(null);
        }
    }

    private void OnSftpModalBackdropClick(object sender, MouseButtonEventArgs e) => CloseSftpModal();
    private void OnSftpModalCardMouseDown(object sender, MouseButtonEventArgs e) => e.Handled = true;
    private void OnSftpModalCancelClick(object sender, RoutedEventArgs e) => CloseSftpModal();
    private void OnSftpModalConfirmClick(object sender, RoutedEventArgs e) => ConfirmSftpModal();

    private void OnSftpModalInputKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            ConfirmSftpModal();
        }
        else if (e.Key == Key.Escape)
        {
            e.Handled = true;
            CloseSftpModal();
        }
    }

    // -------------------------------------------------------------------------
    // Terminal Appearance Quick Popup, Info Strip, Paste Guard & Search
    // -------------------------------------------------------------------------

    private void InitializeAppearanceControls()
    {
        _isSyncingAppearanceControls = true;
        try
        {
            TerminalFontFamilyCombo.ItemsSource = NativeTerminalFontResolver.GetAvailableFontOptions();
            TerminalThemeCombo.ItemsSource = TerminalThemes.All;
        }
        finally
        {
            _isSyncingAppearanceControls = false;
        }
        SyncAppearanceControlsFromViewModel();
    }

    private void SyncAppearanceControlsFromViewModel()
    {
        if (TerminalFontFamilyCombo is null || TerminalThemeCombo is null || TerminalFontSizeLabel is null) return;

        _isSyncingAppearanceControls = true;
        try
        {
            TerminalFontFamilyCombo.SelectedValue = _vm.TerminalFontFamily;
            if (TerminalFontFamilyCombo.SelectedIndex < 0 && TerminalFontFamilyCombo.Items.Count > 0)
            {
                TerminalFontFamilyCombo.SelectedIndex = 0;
            }

            TerminalThemeCombo.SelectedValue = _vm.SelectedTerminalThemeId;
            if (TerminalThemeCombo.SelectedIndex < 0 && TerminalThemeCombo.Items.Count > 0)
            {
                TerminalThemeCombo.SelectedIndex = 0;
            }

            TerminalFontSizeLabel.Text = $"{_vm.TerminalFontSize:0}pt";
        }
        finally
        {
            _isSyncingAppearanceControls = false;
        }
    }

    private void OnToggleAppearancePopupClick(object sender, RoutedEventArgs e)
    {
        if (!TerminalAppearancePopup.IsOpen)
        {
            SyncAppearanceControlsFromViewModel();
        }
        TerminalAppearancePopup.IsOpen = !TerminalAppearancePopup.IsOpen;
    }

    private void OnTerminalFontFamilyChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isSyncingAppearanceControls) return;
        if (TerminalFontFamilyCombo.SelectedValue is string fontId && !string.IsNullOrWhiteSpace(fontId))
        {
            _vm.TerminalFontFamily = fontId;
        }
    }

    private void OnTerminalThemeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isSyncingAppearanceControls) return;
        if (TerminalThemeCombo.SelectedValue is string themeId && !string.IsNullOrWhiteSpace(themeId))
        {
            _vm.SelectedTerminalThemeId = themeId;
        }
    }

    private void OnTerminalFontDecreaseClick(object sender, RoutedEventArgs e)
    {
        _vm.TerminalFontSize = NativeTerminalFontResolver.ClampFontSize(_vm.TerminalFontSize - 1.0);
        SyncAppearanceControlsFromViewModel();
    }

    private void OnTerminalFontIncreaseClick(object sender, RoutedEventArgs e)
    {
        _vm.TerminalFontSize = NativeTerminalFontResolver.ClampFontSize(_vm.TerminalFontSize + 1.0);
        SyncAppearanceControlsFromViewModel();
    }

    private void OnTerminalFontResetClick(object sender, RoutedEventArgs e)
    {
        _vm.TerminalFontSize = NativeTerminalFontResolver.DefaultFontSize;
        SyncAppearanceControlsFromViewModel();
    }

    private void OnSyncSftpFromTerminalPathClick(object sender, RoutedEventArgs e)
    {
        if (CurrentActiveTab is { } tab)
        {
            _vm.SelectedHost = tab.Host;
            SetSftpColumnOpen(true, persist: true);
            _ = _vm.SftpPane.NavigateToAsync(tab.CurrentDirectory);
        }
    }

    private void OnToggleBroadcastClick(object sender, RoutedEventArgs e) => _vm.ToggleBroadcastMode();

    private void OnOpenSearchClick(object sender, RoutedEventArgs e)
    {
        if (CurrentActiveTab is { } tab)
        {
            tab.OpenSearch();
            Dispatcher.BeginInvoke(() => TerminalSearchInput.Focus());
        }
    }

    private void OnClearTerminalClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.ClearScreen();
    private void OnReconnectTerminalClick(object sender, RoutedEventArgs e) => _ = CurrentActiveTab?.ReconnectAsync();
    private void OnDismissConnectionErrorClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.DismissConnectionError();
    private void OnConfirmMultilinePasteClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.ConfirmMultilinePaste();

    private void OnConfirmMultilinePasteDontAskClick(object sender, RoutedEventArgs e)
    {
        _vm.ConfirmMultilinePaste = false;
        CurrentActiveTab?.ConfirmMultilinePaste();
    }

    private void OnCancelMultilinePasteClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.CancelMultilinePaste();
    private void OnScrollToBottomClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.ScrollToBottom();
    private void OnSearchPrevClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.PreviousMatch();
    private void OnSearchNextClick(object sender, RoutedEventArgs e) => CurrentActiveTab?.NextMatch();

    private void OnSearchCloseClick(object sender, RoutedEventArgs e)
    {
        CurrentActiveTab?.CloseSearch();
        FocusActiveTerminal();
    }

    private void OnTerminalSearchKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0) CurrentActiveTab?.PreviousMatch();
            else CurrentActiveTab?.NextMatch();
        }
    }

    // -------------------------------------------------------------------------
    // Right Telemetry Inspector: History Chart, Heatmap, Containers & Processes
    // -------------------------------------------------------------------------

    private void OnCpuCardClick(object sender, MouseButtonEventArgs e)
    {
        _cpuCoresExpanded = !_cpuCoresExpanded;
        PerCoreHeatmapPanel.Visibility = _cpuCoresExpanded ? Visibility.Visible : Visibility.Collapsed;
        CpuCoreExpandHint.Text = _cpuCoresExpanded ? " ▴" : " ▾";
    }

    private async void OnResetHostTrustAndReconnectClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is not { } host) return;
        await _vm.ResetHostTrustAsync(host.Id);
        _ = _vm.StartMonitoringAsync(host.Id);
    }

    private void OnToggleHistoryDrawerClick(object sender, RoutedEventArgs e)
    {
        _historyDrawerOpen = !_historyDrawerOpen;
        HistoryDrawerCard.Visibility = _historyDrawerOpen ? Visibility.Visible : Visibility.Collapsed;
        if (_historyDrawerOpen)
        {
            _ = LoadHistoryChartAsync();
        }
        else
        {
            CancelHistoryRequest();
        }
    }

    private void OnHistoryRange1hClick(object sender, RoutedEventArgs e)
    {
        _historyWindow = TimeSpan.FromHours(1);
        History1hBtn.Tag = "Active";
        History24hBtn.Tag = null;
        HistoryToggleBtn.Content = "1h";
        _ = LoadHistoryChartAsync();
    }

    private void OnHistoryRange24hClick(object sender, RoutedEventArgs e)
    {
        _historyWindow = TimeSpan.FromHours(24);
        History1hBtn.Tag = null;
        History24hBtn.Tag = "Active";
        HistoryToggleBtn.Content = "24h";
        _ = LoadHistoryChartAsync();
    }

    private void CancelHistoryRequest()
    {
        var previous = _historyCts;
        _historyCts = null;
        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            previous.Dispose();
        }
    }

    private async Task LoadHistoryChartAsync()
    {
        CancelHistoryRequest();
        if (_vm.SelectedHost is not { } host) return;

        var cts = new CancellationTokenSource();
        _historyCts = cts;
        var ct = cts.Token;

        Guid targetHostId = host.Id;
        TimeSpan targetWindow = _historyWindow;
        DateTimeOffset windowEnd = DateTimeOffset.UtcNow;
        DateTimeOffset windowStart = windowEnd - targetWindow;

        IReadOnlyList<BasicHistorySample> samples;
        try
        {
            samples = await _vm.QueryHistoryAsync(targetHostId, targetWindow);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            if (!ct.IsCancellationRequested && _vm.SelectedHost?.Id == targetHostId && _historyWindow == targetWindow)
            {
                HistorySummaryText.Text = "历史趋势读取失败";
            }
            return;
        }

        // Guard against stale async completion after rapid host or range switching
        if (ct.IsCancellationRequested || _isClosingOrClosed || _vm.SelectedHost?.Id != targetHostId || _historyWindow != targetWindow)
        {
            return;
        }

        var cpuPoints = new List<TimedMetricPoint>(samples.Count + 4);
        var memPoints = new List<TimedMetricPoint>(samples.Count + 4);
        Guid? prevSession = null;
        DateTimeOffset? prevTime = null;
        double gapThresholdSec = targetWindow.TotalHours > 2 ? 180.0 : 45.0;

        foreach (var s in samples)
        {
            if (prevTime.HasValue && s.SessionId != prevSession)
            {
                // Explicit break marker on session change
                var breakTs = prevTime.Value.AddMilliseconds(1);
                cpuPoints.Add(new TimedMetricPoint(breakTs, null));
                memPoints.Add(new TimedMetricPoint(breakTs, null));
            }
            cpuPoints.Add(new TimedMetricPoint(s.SampledAt, s.CpuPercent));
            memPoints.Add(new TimedMetricPoint(s.SampledAt, s.MemoryPercent));
            prevSession = s.SessionId;
            prevTime = s.SampledAt;
        }

        HistorySparkline.GapThresholdSeconds = gapThresholdSec;
        HistorySparkline.WindowStart = windowStart;
        HistorySparkline.WindowEnd = windowEnd;
        HistorySparkline.PrimaryTimedValues = cpuPoints;
        HistorySparkline.SecondaryTimedValues = memPoints;
        HistorySummaryText.Text = samples.Count > 0
            ? $"{samples.Count} 个采样点 · 绿 CPU / 蓝 内存"
            : "该时间窗口暂无历史样本";
    }

    private void OnPopoutDetachedWidgetClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host)
        {
            _vm.ShowDetachedWidget(host.Id);
        }
    }

    private void OnToggleContainersExpandClick(object sender, RoutedEventArgs e)
    {
        _containersExpanded = !_containersExpanded;
        ContainersItemsControl.SetBinding(
            ItemsControl.ItemsSourceProperty,
            new Binding(_containersExpanded ? nameof(HostItemViewModel.AllContainers) : nameof(HostItemViewModel.TopContainers)));
        ContainerExpandBtn.Content = _containersExpanded ? "收起" : "展开全部";
    }

    private void OnToggleProcessesExpandClick(object sender, RoutedEventArgs e)
    {
        _processesExpanded = !_processesExpanded;
        ProcessesItemsControl.SetBinding(
            ItemsControl.ItemsSourceProperty,
            new Binding(_processesExpanded ? nameof(HostItemViewModel.AllProcesses) : nameof(HostItemViewModel.TopProcesses)));
        ProcessExpandBtn.Content = _processesExpanded ? "收起" : "展开全部";
    }

    private void OnToggleProcessSortClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host)
        {
            host.SortProcessesByMemory = !host.SortProcessesByMemory;
        }
    }

    private async Task RunCommandInWindowTerminalAsync(Guid hostId, string command, bool execute)
    {
        ShowWorkspaceSection();
        var tab = await _vm.OpenTerminalTabAsync(hostId, focus: true, ownerWindowId: WindowOwnerId);
        if (tab is not null)
        {
            await tab.SendCommandAsync(command, execute);
            FocusActiveTerminal();
        }
    }

    private void OnContainerLogsClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ContainerItemViewModel c)
        {
            string target = !string.IsNullOrWhiteSpace(c.Id) ? c.Id : c.Name;
            _ = RunCommandInWindowTerminalAsync(host.Id, $"docker logs -f --tail 100 {EscapePosixSingleQuotes(target)}", execute: true);
        }
    }

    private void OnContainerExecClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ContainerItemViewModel c)
        {
            string target = !string.IsNullOrWhiteSpace(c.Id) ? c.Id : c.Name;
            _ = RunCommandInWindowTerminalAsync(host.Id, $"docker exec -it {EscapePosixSingleQuotes(target)} sh", execute: true);
        }
    }

    private void OnProcessInspectClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ProcessItemViewModel p)
        {
            _ = RunCommandInWindowTerminalAsync(host.Id, $"ps -fp {p.Pid} -o pid,ppid,user,%cpu,%mem,etime,cmd", execute: true);
        }
    }

    private void OnProcessKillClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ProcessItemViewModel p)
        {
            // Do not auto-execute destructive kill; prefill in terminal for human confirmation!
            _ = RunCommandInWindowTerminalAsync(host.Id, $"kill -15 {p.Pid}", execute: false);
        }
    }

    // -------------------------------------------------------------------------
    // Ctrl+Shift+K Quick Command Palette
    // -------------------------------------------------------------------------

    private void ToggleCommandPalette()
    {
        if (CommandPaletteOverlay.Visibility == Visibility.Visible)
        {
            CloseCommandPalette();
        }
        else
        {
            CommandPaletteOverlay.Visibility = Visibility.Visible;
            CommandPaletteInput.Text = string.Empty;
            RebuildCommandPaletteResults(string.Empty);
            Dispatcher.BeginInvoke(() => CommandPaletteInput.Focus());
        }
    }

    private void CloseCommandPalette()
    {
        CommandPaletteOverlay.Visibility = Visibility.Collapsed;
        FocusActiveTerminal();
    }

    private void OnCommandPaletteBackdropClick(object sender, MouseButtonEventArgs e) => CloseCommandPalette();
    private void OnCommandPaletteCardMouseDown(object sender, MouseButtonEventArgs e) => e.Handled = true;

    private void OnCommandPaletteTextChanged(object sender, TextChangedEventArgs e) =>
        RebuildCommandPaletteResults(CommandPaletteInput.Text);

    private void RebuildCommandPaletteResults(string query)
    {
        if (CommandPaletteList is null) return;
        string q = (query ?? string.Empty).Trim();
        var items = new List<CommandPaletteEntry>();

        foreach (var h in _vm.HostItems)
        {
            var captured = h;
            items.Add(new CommandPaletteEntry(
                "服务器",
                captured.DisplayName,
                $"{captured.RouteSummary} · {captured.CompactMetricsText}",
                "Enter",
                () =>
                {
                    ShowWorkspaceSection();
                    _ = _vm.OpenTerminalTabAsync(captured.Id, focus: true, ownerWindowId: WindowOwnerId);
                }));
        }

        items.Add(new CommandPaletteEntry("操作", "添加新服务器", "配置直连 / 跳板 / Mesh 路由服务器", "", () => _ = AddOrEditServerAsync(null)));
        items.Add(new CommandPaletteEntry("终端", "新建终端标签页", "在当前窗口为选中主机新建终端", "Ctrl+Shift+T", () => _ = OpenNewTabForCurrentHostAsync()));
        items.Add(new CommandPaletteEntry("布局", "切换独立 SFTP 文件浏览栏", "与主机列表解耦的可拖拽 SFTP 面板", "Ctrl+Shift+E", () => { if (_activeNavSection != "workspace") ShowWorkspaceSection(); ToggleSftpColumn(); }));
        items.Add(new CommandPaletteEntry("布局", "切换左右分屏终端", "同屏并行操作两个原生终端", "Alt+Shift+D", () => _ = ToggleWindowSplitViewAsync()));
        items.Add(new CommandPaletteEntry("终端", "切换广播输入模式", "向所有已连接标签页同步键入命令", "", () => _vm.ToggleBroadcastMode()));
        items.Add(new CommandPaletteEntry("布局", "折叠 / 展开左侧服务器栏", "获得更宽的终端视野", "Ctrl+Shift+B", () => { if (_activeNavSection != "workspace") ShowWorkspaceSection(); ToggleLeftSidebar(); }));
        items.Add(new CommandPaletteEntry("布局", "折叠 / 展开右侧监控栏", "极简纯终端模式", "Ctrl+Shift+M", () => { if (_activeNavSection != "workspace") ShowWorkspaceSection(); ToggleRightMonitorColumn(); }));
        items.Add(new CommandPaletteEntry("导航", "聚焦服务器搜索框", "快速筛选主机列表", "Ctrl+Shift+P", FocusHostSearchBox));
        items.Add(new CommandPaletteEntry("桌面", "切换桌面常驻监控浮窗", "任务栏伴侣 / 边缘抽屉 / 独立浮窗", "Ctrl+Alt+M", () => _vm.ToggleDesktopResidency()));
        items.Add(new CommandPaletteEntry("导航", "打开 Mesh 组网互联", "P2P 直连、分享码与 Windows Hello 授信", "Ctrl+2", () => ShowAdminSection("mesh")));
        items.Add(new CommandPaletteEntry("导航", "打开跳板通道管理", "可视化拓扑与一键认证测试", "Ctrl+3", () => ShowAdminSection("jump")));
        items.Add(new CommandPaletteEntry("导航", "打开阈值告警与历史", "CPU/内存/磁盘 5% 迟滞告警与 SQLite WAL", "Ctrl+4", () => ShowAdminSection("alerts")));
        items.Add(new CommandPaletteEntry("导航", "打开全局设置与备份", "终端字体配色、云同步与 macOS 兼容 JSON", "Ctrl+,", () => ShowAdminSection("settings")));
        items.Add(new CommandPaletteEntry("外观", "切换深色 / 浅色主题", "SSH Mon Graphite Dark / Quartz Light", "", () => _vm.ApplyTheme(_vm.IsDarkTheme ? AppThemeMode.Light : AppThemeMode.Dark)));

        var filtered = string.IsNullOrEmpty(q)
            ? items
            : items.Where(i =>
                i.Title.Contains(q, StringComparison.OrdinalIgnoreCase)
                || i.Subtitle.Contains(q, StringComparison.OrdinalIgnoreCase)
                || i.Category.Contains(q, StringComparison.OrdinalIgnoreCase)).ToList();

        CommandPaletteList.ItemsSource = filtered;
        if (filtered.Count > 0)
        {
            CommandPaletteList.SelectedIndex = 0;
        }
    }

    private void OnCommandPaletteInputKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Down)
        {
            if (CommandPaletteList.Items.Count > 0)
            {
                CommandPaletteList.SelectedIndex = (CommandPaletteList.SelectedIndex + 1) % CommandPaletteList.Items.Count;
                CommandPaletteList.ScrollIntoView(CommandPaletteList.SelectedItem);
            }
            e.Handled = true;
        }
        else if (e.Key == Key.Up)
        {
            if (CommandPaletteList.Items.Count > 0)
            {
                CommandPaletteList.SelectedIndex = (CommandPaletteList.SelectedIndex - 1 + CommandPaletteList.Items.Count) % CommandPaletteList.Items.Count;
                CommandPaletteList.ScrollIntoView(CommandPaletteList.SelectedItem);
            }
            e.Handled = true;
        }
        else if (e.Key == Key.Enter)
        {
            ExecuteSelectedPaletteEntry();
            e.Handled = true;
        }
    }

    private void OnCommandPaletteItemDoubleClick(object sender, MouseButtonEventArgs e) => ExecuteSelectedPaletteEntry();

    private void ExecuteSelectedPaletteEntry()
    {
        if (CommandPaletteList.SelectedItem is CommandPaletteEntry entry)
        {
            CloseCommandPalette();
            entry.Execute();
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private static string EscapePosixSingleQuotes(string raw) =>
        "'" + (raw ?? string.Empty).Replace("'", "'\"'\"'") + "'";

    private static string ResolveToneBrushKey(string? tone) => (tone ?? string.Empty).ToLowerInvariant() switch
    {
        "mint" => "MintBrush",
        "blue" => "BlueBrush",
        "copper" => "CopperBrush",
        "coral" => "CoralBrush",
        _ => "TextMutedBrush"
    };
}

// =============================================================================
// Lightweight WPF Converters scoped to SSHMon.App.Windows
// =============================================================================

public sealed class InverseBoolToVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture) =>
        value is bool b && b ? Visibility.Collapsed : Visibility.Visible;

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}

public sealed class PositiveIntToVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture) =>
        value is int n && n > 0 ? Visibility.Visible : Visibility.Collapsed;

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}

public sealed class StringNotEmptyToVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture) =>
        value is string s && !string.IsNullOrWhiteSpace(s) ? Visibility.Visible : Visibility.Collapsed;

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}

public sealed class CollectionNotEmptyToVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
    {
        if (value is ICollection collection)
        {
            return collection.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        if (value is IEnumerable enumerable)
        {
            var enumerator = enumerable.GetEnumerator();
            try
            {
                return enumerator.MoveNext() ? Visibility.Visible : Visibility.Collapsed;
            }
            finally
            {
                (enumerator as IDisposable)?.Dispose();
            }
        }
        return Visibility.Collapsed;
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}

public sealed class ToneToBrushConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
    {
        string key = (value as string)?.ToLowerInvariant() switch
        {
            "mint" => "MintBrush",
            "blue" => "BlueBrush",
            "copper" => "CopperBrush",
            "coral" => "CoralBrush",
            _ => "TextMutedBrush"
        };
        return Application.Current?.TryFindResource(key) as Brush ?? Brushes.Gray;
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}

public sealed class FractionToWidthConverter : IMultiValueConverter
{
    public object Convert(object[] values, Type targetType, object parameter, CultureInfo culture)
    {
        if (values.Length >= 2 && values[0] is double frac && values[1] is double totalWidth
            && double.IsFinite(frac) && double.IsFinite(totalWidth))
        {
            return Math.Max(0, Math.Clamp(frac, 0, 1) * totalWidth);
        }
        return 0.0;
    }

    public object[] ConvertBack(object value, Type[] targetTypes, object parameter, CultureInfo culture) =>
        [Binding.DoNothing, Binding.DoNothing];
}

public sealed class TabStripMaxWidthConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
    {
        if (value is double width && double.IsFinite(width) && width > 0)
        {
            return Math.Max(120.0, width - 76.0);
        }
        return double.PositiveInfinity;
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}
