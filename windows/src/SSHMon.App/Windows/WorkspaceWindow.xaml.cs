using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using Microsoft.Win32;
using SSHMon.App.Dialogs;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;

namespace SSHMon.App.Windows;

public sealed record CommandPaletteEntry(
    string Category,
    string Title,
    string Subtitle,
    string Shortcut,
    Action Execute);

public partial class WorkspaceWindow : Window
{
    private readonly AppViewModel _vm;
    private readonly Dictionary<Guid, Border> _terminalDeckContainers = new();
    private readonly Dictionary<string, UIElement> _adminViews = new(StringComparer.OrdinalIgnoreCase);

    private string _activeNavSection = "workspace";
    private string _activeHostFilter = "all";
    private bool _leftCollapsed;
    private bool _rightCollapsed;
    private GridLength _savedLeftWidth = new(210);
    private GridLength _savedRightWidth = new(228);
    private bool _cpuCoresExpanded;
    private bool _historyDrawerOpen;
    private TimeSpan _historyWindow = TimeSpan.FromHours(1);
    private bool _allowCloseBypass;

    public event Action<string>? AdminSectionSelected;

    public ContentControl AdminHostSlot => AdminViewHost;

    private readonly Action<AppThemeMode, bool> _themeAppliedHandler;

    public WorkspaceWindow(AppViewModel viewModel)
    {
        InitializeComponent();
        _vm = viewModel ?? throw new ArgumentNullException(nameof(viewModel));
        DataContext = _vm;

        _themeAppliedHandler = (_, _) => ApplyWindowChromeTheme();

        SourceInitialized += (_, _) => ApplyWindowChromeTheme();
        Loaded += OnWindowLoaded;
        Closed += OnWindowClosed;

        _vm.PropertyChanged += OnAppViewModelPropertyChanged;
        _vm.Tabs.CollectionChanged += OnTabsCollectionChanged;
        _vm.HostItems.CollectionChanged += OnHostItemsCollectionChanged;
        _vm.OnThemeApplied += _themeAppliedHandler;

        // Register native Fluent dialogs on AppViewModel
        _vm.InteractiveAuthPromptHandler = req => AuthPromptDialog.ShowPromptAsync(this, req, _vm.IsDarkTheme);
        _vm.ServerEditorHandler = (existing, peerId) => ShowServerEditorAsync(existing, peerId);

        RefreshFilteredHosts();
        SyncTerminalDeckControls();
        UpdateThemeToggleGlyph();
        UpdateCollapseRailVisuals();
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
            SwitchLeftPivot(sftp: true);
        }

        FocusActiveTerminal();
    }

    public void ForceClose()
    {
        _allowCloseBypass = true;
        Close();
    }

    // -------------------------------------------------------------------------
    // Window Lifecycle & Chrome
    // -------------------------------------------------------------------------

    private void OnWindowLoaded(object sender, RoutedEventArgs e)
    {
        ApplyWindowChromeTheme();
        SyncTerminalDeckControls();
        UpdateMaximizeRestoreGlyph();
        FocusActiveTerminal();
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
        // Prevent maximized window border bleed under WindowChrome
        RootWindowBorder.Margin = WindowState == WindowState.Maximized
            ? new Thickness(6)
            : new Thickness(0);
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
            return;
        }

        if (_vm.HasActiveNonDemoTerminals)
        {
            e.Cancel = true;
            CloseConfirmOverlay.Visibility = Visibility.Visible;
        }
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _vm.PropertyChanged -= OnAppViewModelPropertyChanged;
        _vm.Tabs.CollectionChanged -= OnTabsCollectionChanged;
        _vm.HostItems.CollectionChanged -= OnHostItemsCollectionChanged;
        _vm.OnThemeApplied -= _themeAppliedHandler;

        // Detach all persistent NativeTerminalControl instances so a newly opened WorkspaceWindow can cleanly re-host them.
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
        await _vm.CloseAllTabsAsync();
        _allowCloseBypass = true;
        Close();
    }

    // -------------------------------------------------------------------------
    // Global Keyboard Shortcuts
    // -------------------------------------------------------------------------

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        var mods = Keyboard.Modifiers;

        if (e.Key == Key.Escape)
        {
            if (CommandPaletteOverlay.Visibility == Visibility.Visible)
            {
                CloseCommandPalette();
                e.Handled = true;
                return;
            }
            if (_vm.SftpPane.IsEditorOpen)
            {
                _vm.SftpPane.CloseEditor();
                e.Handled = true;
                return;
            }
            if (_vm.ActiveTab is { IsSearchOpen: true } tab)
            {
                tab.CloseSearch();
                FocusActiveTerminal();
                e.Handled = true;
                return;
            }
        }

        if ((mods & ModifierKeys.Control) != 0 && (mods & ModifierKeys.Shift) == 0 && (mods & ModifierKeys.Alt) == 0)
        {
            switch (e.Key)
            {
                case Key.K:
                    ToggleCommandPalette();
                    e.Handled = true;
                    return;
                case Key.B:
                    ToggleLeftSidebar();
                    e.Handled = true;
                    return;
                case Key.T:
                    _ = OpenNewTabForCurrentHostAsync();
                    e.Handled = true;
                    return;
                case Key.W:
                    if (_vm.ActiveTab is not null)
                    {
                        _ = _vm.CloseTerminalTabAsync(_vm.ActiveTab);
                        e.Handled = true;
                    }
                    return;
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

        if ((mods & ModifierKeys.Control) != 0 && (mods & ModifierKeys.Shift) != 0 && (mods & ModifierKeys.Alt) == 0)
        {
            if (e.Key == Key.M)
            {
                ToggleRightMonitorColumn();
                e.Handled = true;
                return;
            }
            if (e.Key == Key.F && _vm.ActiveTab is not null)
            {
                _vm.ActiveTab.OpenSearch();
                Dispatcher.BeginInvoke(() => TerminalSearchInput.Focus());
                e.Handled = true;
                return;
            }
        }

        if ((mods & ModifierKeys.Alt) != 0 && (mods & ModifierKeys.Shift) != 0 && e.Key == Key.D)
        {
            _ = _vm.ToggleSplitViewAsync();
            e.Handled = true;
        }
    }

    // -------------------------------------------------------------------------
    // Persistent NativeTerminalControl Deck (never triggers Unloaded on tab switch)
    // -------------------------------------------------------------------------

    private void OnTabsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        SyncTerminalDeckControls();
    }

    private void OnAppViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppViewModel.ActiveTab)
            or nameof(AppViewModel.SecondaryTab)
            or nameof(AppViewModel.IsSplitView))
        {
            UpdateTerminalDeckLayout();
            UpdateSplitButtonVisual();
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
    }

    private void SyncTerminalDeckControls()
    {
        var liveIds = new HashSet<Guid>(_vm.Tabs.Select(t => t.TabId));

        // Remove closed tabs
        foreach (var staleId in _terminalDeckContainers.Keys.Where(id => !liveIds.Contains(id)).ToList())
        {
            var container = _terminalDeckContainers[staleId];
            container.Child = null;
            TerminalDeckGrid.Children.Remove(container);
            _terminalDeckContainers.Remove(staleId);
        }

        // Mount newly added tabs once and keep them in the visual tree
        foreach (var tab in _vm.Tabs)
        {
            if (!_terminalDeckContainers.ContainsKey(tab.TabId))
            {
                // Defensively detach from any previous logical parent (e.g., closed or secondary window)
                DetachFromLogicalParent(tab.TerminalControl);

                var wrapper = new Border
                {
                    Child = tab.TerminalControl,
                    Visibility = Visibility.Collapsed
                };
                wrapper.PreviewMouseDown += (_, _) =>
                {
                    if (_vm.IsSplitView && ReferenceEquals(tab, _vm.SecondaryTab))
                    {
                        tab.TerminalControl.Focus();
                    }
                    else if (!ReferenceEquals(_vm.ActiveTab, tab))
                    {
                        _vm.ActiveTab = tab;
                    }
                };
                _terminalDeckContainers[tab.TabId] = wrapper;
                TerminalDeckGrid.Children.Add(wrapper);
            }
        }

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
        bool split = _vm.IsSplitView && _vm.SecondaryTab is not null && !ReferenceEquals(_vm.SecondaryTab, _vm.ActiveTab);

        SplitTermSplitterCol.Width = split ? new GridLength(4) : new GridLength(0);
        SecondaryTermCol.Width = split ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        SplitTermSplitter.Visibility = split ? Visibility.Visible : Visibility.Collapsed;

        foreach (var tab in _vm.Tabs)
        {
            if (!_terminalDeckContainers.TryGetValue(tab.TabId, out var wrapper)) continue;

            if (ReferenceEquals(tab, _vm.ActiveTab))
            {
                Grid.SetColumn(wrapper, 0);
                wrapper.Visibility = Visibility.Visible;
            }
            else if (split && ReferenceEquals(tab, _vm.SecondaryTab))
            {
                Grid.SetColumn(wrapper, 2);
                wrapper.Visibility = Visibility.Visible;
            }
            else
            {
                wrapper.Visibility = Visibility.Collapsed;
            }
        }

        FocusActiveTerminal();
    }

    private void FocusActiveTerminal()
    {
        if (_activeNavSection == "workspace" && !_vm.SftpPane.IsEditorOpen && CommandPaletteOverlay.Visibility != Visibility.Visible)
        {
            Dispatcher.BeginInvoke(() => _vm.ActiveTab?.TerminalControl.Focus());
        }
    }

    private void UpdateSplitButtonVisual()
    {
        SplitToggleBtn.Foreground = _vm.IsSplitView
            ? (Brush)FindResource("MintBrush")
            : (Brush)FindResource("TextSecondaryBrush");
    }

    private void UpdateBroadcastVisual()
    {
        BroadcastDot.Fill = _vm.IsBroadcastMode
            ? (Brush)FindResource("CopperBrush")
            : (Brush)FindResource("TextMutedBrush");
        BroadcastBtn.Foreground = _vm.IsBroadcastMode
            ? (Brush)FindResource("CopperBrush")
            : (Brush)FindResource("TextSecondaryBrush");
    }

    // -------------------------------------------------------------------------
    // Title-Tab Bar & Navigation Rail Handlers
    // -------------------------------------------------------------------------

    private void OnTabHeaderMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is TerminalTabViewModel tab)
        {
            ShowWorkspaceSection();
            _vm.ActiveTab = tab;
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

    private void OnNewTabClick(object sender, RoutedEventArgs e) => _ = OpenNewTabForCurrentHostAsync();

    private async Task OpenNewTabForCurrentHostAsync()
    {
        ShowWorkspaceSection();
        var host = _vm.SelectedHost ?? _vm.HostItems.FirstOrDefault();
        if (host is null)
        {
            await AddOrEditServerAsync(null);
            return;
        }
        await _vm.OpenTerminalTabAsync(host.Id, focus: true, forceNewTab: true);
    }

    private void OnToggleSplitClick(object sender, RoutedEventArgs e) => _ = _vm.ToggleSplitViewAsync();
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
        if (_activeNavSection != "workspace")
        {
            ShowWorkspaceSection();
        }
        ToggleLeftSidebar();
    }

    private void OnRailToggleRightClick(object sender, RoutedEventArgs e)
    {
        if (_activeNavSection != "workspace")
        {
            ShowWorkspaceSection();
        }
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
            RailToggleLeftBtn.ToolTip = _leftCollapsed ? "展开左侧服务器栏 (Ctrl+B)" : "折叠左侧服务器栏 (Ctrl+B)";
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
    // Left Sidebar: Collapse, Pivot, Server Filter & Context Menu
    // -------------------------------------------------------------------------

    private void ToggleLeftSidebar()
    {
        if (_leftCollapsed)
        {
            LeftSidebarCol.MinWidth = 180;
            LeftSidebarCol.Width = _savedLeftWidth;
            LeftSplitterCol.Width = new GridLength(4);
            LeftSidebarBorder.Visibility = Visibility.Visible;
            LeftSplitter.Visibility = Visibility.Visible;
            _leftCollapsed = false;
        }
        else
        {
            _savedLeftWidth = LeftSidebarCol.Width;
            LeftSidebarCol.MinWidth = 0;
            LeftSidebarCol.Width = new GridLength(0);
            LeftSplitterCol.Width = new GridLength(0);
            LeftSidebarBorder.Visibility = Visibility.Collapsed;
            LeftSplitter.Visibility = Visibility.Collapsed;
            _leftCollapsed = true;
        }
        UpdateCollapseRailVisuals();
    }

    private void ToggleRightMonitorColumn()
    {
        if (_rightCollapsed)
        {
            RightMonitorCol.MinWidth = 204;
            RightMonitorCol.Width = _savedRightWidth;
            RightSplitterCol.Width = new GridLength(4);
            RightMonitorBorder.Visibility = Visibility.Visible;
            RightSplitter.Visibility = Visibility.Visible;
            _rightCollapsed = false;
        }
        else
        {
            _savedRightWidth = RightMonitorCol.Width;
            RightMonitorCol.MinWidth = 0;
            RightMonitorCol.Width = new GridLength(0);
            RightSplitterCol.Width = new GridLength(0);
            RightMonitorBorder.Visibility = Visibility.Collapsed;
            RightSplitter.Visibility = Visibility.Collapsed;
            _rightCollapsed = true;
        }
        UpdateCollapseRailVisuals();
    }

    private void OnPivotServersClick(object sender, RoutedEventArgs e) => SwitchLeftPivot(sftp: false);
    private void OnPivotSftpClick(object sender, RoutedEventArgs e) => SwitchLeftPivot(sftp: true);

    private void SwitchLeftPivot(bool sftp)
    {
        PivotServersBtn.Tag = sftp ? null : "Active";
        PivotSftpBtn.Tag = sftp ? "Active" : null;
        ServersPane.Visibility = sftp ? Visibility.Collapsed : Visibility.Visible;
        SftpPaneView.Visibility = sftp ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnHostItemsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e) =>
        RefreshFilteredHosts();

    private void OnHostSearchTextChanged(object sender, TextChangedEventArgs e) => RefreshFilteredHosts();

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

    private void RefreshFilteredHosts()
    {
        if (HostListBox is null) return;
        string query = (HostSearchBox?.Text ?? string.Empty).Trim();
        var filtered = _vm.HostItems.Where(h =>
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

        HostListBox.ItemsSource = filtered;
        SyncHostListSelection();
    }

    private void SyncHostListSelection()
    {
        if (_vm.SelectedHost is not null && !ReferenceEquals(HostListBox.SelectedItem, _vm.SelectedHost))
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
            _ = _vm.OpenTerminalTabAsync(host.Id, focus: true);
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
        var result = await ShowServerEditorAsync(existing, preselectedPeerId);
        if (result is { } saved)
        {
            await _vm.SaveServerAsync(saved.Server, saved.Password, saved.Remember, saved.ConnectNow);
            RefreshFilteredHosts();
        }
    }

    private Task<(ServerDefinition Server, string? Password, bool Remember, bool ConnectNow)?> ShowServerEditorAsync(
        ServerDefinition? existing,
        string? preselectedPeerId)
    {
        var dialog = new ServerEditorDialog(
            existing,
            _vm.JumpChannels,
            _vm.MeshStatus?.Peers,
            preselectedPeerId,
            _vm.IsDarkTheme)
        {
            Owner = this
        };

        if (dialog.ShowDialog() == true && dialog.ResultServer is not null)
        {
            return Task.FromResult<(ServerDefinition, string?, bool, bool)?>(
                (dialog.ResultServer, dialog.ResultPassword, dialog.RememberPassword, dialog.ConnectNow));
        }

        return Task.FromResult<(ServerDefinition, string?, bool, bool)?>(null);
    }

    private static HostItemViewModel? GetHostFromMenuSender(object sender) =>
        sender is MenuItem mi && mi.DataContext is HostItemViewModel h ? h : null;

    private void OnHostCtxOpenTerminal(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _ = _vm.OpenTerminalTabAsync(h.Id, focus: true);
    }

    private void OnHostCtxOpenNewWindow(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h) _vm.OpenWorkspace(h.Id, openSftp: false, newWindow: true);
    }

    private void OnHostCtxOpenSftp(object sender, RoutedEventArgs e)
    {
        if (GetHostFromMenuSender(sender) is { } h)
        {
            _vm.SelectedHost = h;
            SwitchLeftPivot(sftp: true);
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
        if (GetHostFromMenuSender(sender) is { } h)
        {
            if (MessageBox.Show(this, $"确认删除服务器「{h.DisplayName}」？已保存的凭据也会一并清理。",
                "删除服务器", MessageBoxButton.YesNo, MessageBoxImage.Warning) == MessageBoxResult.Yes)
            {
                _ = _vm.DeleteServerAsync(h.Id);
            }
        }
    }

    // -------------------------------------------------------------------------
    // SFTP Handlers & Inline Text Editor
    // -------------------------------------------------------------------------

    private void OnSftpUpClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.NavigateUpAsync();
    private void OnSftpRefreshClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.RefreshAsync();
    private void OnSftpClearTransfersClick(object sender, RoutedEventArgs e) => _vm.SftpPane.ClearCompletedTransfers();

    private void OnSftpBreadcrumbClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is SftpBreadcrumbItem crumb)
        {
            _ = _vm.SftpPane.NavigateToAsync(crumb.Path);
        }
    }

    private void OnSftpNewFolderClick(object sender, RoutedEventArgs e)
    {
        string? name = PromptSimpleInput("新建远程文件夹", "文件夹名称：", "new-folder");
        if (!string.IsNullOrWhiteSpace(name))
        {
            _ = _vm.SftpPane.CreateDirectoryAsync(name);
        }
    }

    private void OnSftpUploadClick(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "选择要上传到当前远程目录的文件",
            Multiselect = true
        };
        if (dialog.ShowDialog(this) == true)
        {
            _ = _vm.SftpPane.UploadFilesAsync(dialog.FileNames);
        }
    }

    private void OnSftpDragOver(object sender, DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnSftpFilesDrop(object sender, DragEventArgs e)
    {
        if (e.Data.GetDataPresent(DataFormats.FileDrop) && e.Data.GetData(DataFormats.FileDrop) is string[] files)
        {
            _ = _vm.SftpPane.UploadFilesAsync(files);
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
        if (GetSftpItemFromSender(sender) is not { } item || item.IsDirectory) return;
        var dialog = new SaveFileDialog
        {
            Title = $"下载 {item.Name}",
            FileName = item.Name
        };
        if (dialog.ShowDialog(this) == true)
        {
            _ = _vm.SftpPane.DownloadEntryAsync(item.Entry, dialog.FileName);
        }
    }

    private void OnSftpCtxRename(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        string? next = PromptSimpleInput("重命名", "新名称：", item.Name);
        if (!string.IsNullOrWhiteSpace(next) && next != item.Name)
        {
            _ = _vm.SftpPane.RenameEntryAsync(item.Entry, next);
        }
    }

    private void OnSftpCtxChmod(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        string? octal = PromptSimpleInput("修改权限 (chmod)", "八进制权限（如 644 / 755）：", item.PermissionText);
        if (!string.IsNullOrWhiteSpace(octal))
        {
            _ = _vm.SftpPane.ChangePermissionsAsync(item.Entry, octal);
        }
    }

    private void OnSftpCtxDelete(object sender, RoutedEventArgs e)
    {
        if (GetSftpItemFromSender(sender) is not { } item) return;
        if (MessageBox.Show(this, $"确认删除远端{(item.IsDirectory ? "目录" : "文件")}「{item.Name}」？",
            "删除确认", MessageBoxButton.YesNo, MessageBoxImage.Warning) == MessageBoxResult.Yes)
        {
            _ = _vm.SftpPane.DeleteEntryAsync(item.Entry);
        }
    }

    private void OnSftpEditorSaveClick(object sender, RoutedEventArgs e) => _ = _vm.SftpPane.SaveEditorAsync();
    private void OnSftpEditorCloseClick(object sender, RoutedEventArgs e) => _vm.SftpPane.CloseEditor();

    private void OnSftpEditorKeyDown(object sender, KeyEventArgs e)
    {
        if ((Keyboard.Modifiers & ModifierKeys.Control) != 0 && e.Key == Key.S)
        {
            e.Handled = true;
            _ = _vm.SftpPane.SaveEditorAsync();
        }
    }

    // -------------------------------------------------------------------------
    // Terminal Info Bar, Paste Guard, Search & Scrollback
    // -------------------------------------------------------------------------

    private void OnSyncSftpFromTerminalPathClick(object sender, RoutedEventArgs e)
    {
        if (_vm.ActiveTab is { } tab)
        {
            SwitchLeftPivot(sftp: true);
            _ = _vm.SftpPane.NavigateToAsync(tab.CurrentDirectory);
        }
    }

    private void OnToggleBroadcastClick(object sender, RoutedEventArgs e) => _vm.ToggleBroadcastMode();

    private void OnOpenSearchClick(object sender, RoutedEventArgs e)
    {
        if (_vm.ActiveTab is { } tab)
        {
            tab.OpenSearch();
            Dispatcher.BeginInvoke(() => TerminalSearchInput.Focus());
        }
    }

    private void OnClearTerminalClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.ClearScreen();
    private void OnReconnectTerminalClick(object sender, RoutedEventArgs e) => _ = _vm.ActiveTab?.ReconnectAsync();
    private void OnConfirmMultilinePasteClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.ConfirmMultilinePaste();
    private void OnCancelMultilinePasteClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.CancelMultilinePaste();
    private void OnScrollToBottomClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.ScrollToBottom();
    private void OnSearchPrevClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.PreviousMatch();
    private void OnSearchNextClick(object sender, RoutedEventArgs e) => _vm.ActiveTab?.NextMatch();

    private void OnSearchCloseClick(object sender, RoutedEventArgs e)
    {
        _vm.ActiveTab?.CloseSearch();
        FocusActiveTerminal();
    }

    private void OnTerminalSearchKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0) _vm.ActiveTab?.PreviousMatch();
            else _vm.ActiveTab?.NextMatch();
        }
    }

    // -------------------------------------------------------------------------
    // Right Telemetry Column: 8-Core Heatmap, SQLite History, Container/Process Actions
    // -------------------------------------------------------------------------

    private void OnCpuCardClick(object sender, MouseButtonEventArgs e)
    {
        _cpuCoresExpanded = !_cpuCoresExpanded;
        PerCoreHeatmapPanel.Visibility = _cpuCoresExpanded ? Visibility.Visible : Visibility.Collapsed;
        CpuCoreExpandHint.Text = _cpuCoresExpanded ? " ▴" : " ▾";
    }

    private void OnToggleHistoryDrawerClick(object sender, RoutedEventArgs e)
    {
        _historyDrawerOpen = !_historyDrawerOpen;
        HistoryDrawerCard.Visibility = _historyDrawerOpen ? Visibility.Visible : Visibility.Collapsed;
        if (_historyDrawerOpen)
        {
            _ = LoadHistoryChartAsync();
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

    private async Task LoadHistoryChartAsync()
    {
        if (_vm.SelectedHost is not { } host) return;
        var samples = await _vm.QueryHistoryAsync(host.Id, _historyWindow);

        var cpuSeries = new List<double?>(samples.Count);
        var memSeries = new List<double?>(samples.Count);
        DateTimeOffset? prevTime = null;
        Guid? prevSession = null;
        double gapThresholdSec = _historyWindow.TotalHours > 2 ? 180 : 30;

        foreach (var s in samples)
        {
            if (prevTime.HasValue && ((s.SampledAt - prevTime.Value).TotalSeconds > gapThresholdSec || s.SessionId != prevSession))
            {
                // Preserve real disconnect gap in sparkline!
                cpuSeries.Add(null);
                memSeries.Add(null);
            }
            cpuSeries.Add(s.CpuPercent);
            memSeries.Add(s.MemoryPercent);
            prevTime = s.SampledAt;
            prevSession = s.SessionId;
        }

        HistorySparkline.PrimaryValues = cpuSeries;
        HistorySparkline.SecondaryValues = memSeries;
        HistorySummaryText.Text = $"{samples.Count} 个采样点 · 绿 CPU / 蓝 内存（保留断线空隙）";
    }

    private void OnPopoutDetachedWidgetClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host)
        {
            _vm.ShowDetachedWidget(host.Id);
        }
    }

    private void OnContainerLogsClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ContainerItemViewModel c)
        {
            ShowWorkspaceSection();
            _ = _vm.RunCommandInTerminalAsync(host.Id, $"docker logs -f --tail 100 {c.Name}", execute: true);
        }
    }

    private void OnContainerExecClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ContainerItemViewModel c)
        {
            ShowWorkspaceSection();
            _ = _vm.RunCommandInTerminalAsync(host.Id, $"docker exec -it {c.Name} sh", execute: true);
        }
    }

    private void OnProcessInspectClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ProcessItemViewModel p)
        {
            ShowWorkspaceSection();
            _ = _vm.RunCommandInTerminalAsync(host.Id, $"ps -fp {p.Pid} -o pid,ppid,user,%cpu,%mem,etime,cmd", execute: true);
        }
    }

    private void OnProcessKillClick(object sender, RoutedEventArgs e)
    {
        if (_vm.SelectedHost is { } host && sender is FrameworkElement fe && fe.DataContext is ProcessItemViewModel p)
        {
            ShowWorkspaceSection();
            // Do not auto-execute destructive kill; prefill in terminal for human confirmation!
            _ = _vm.RunCommandInTerminalAsync(host.Id, $"kill -15 {p.Pid}", execute: false);
        }
    }

    // -------------------------------------------------------------------------
    // Ctrl+K Quick Command Palette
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
            items.Add(new CommandPaletteEntry(
                "服务器",
                h.DisplayName,
                $"{h.RouteSummary} · {h.CompactMetricsText}",
                "Enter",
                () =>
                {
                    ShowWorkspaceSection();
                    _ = _vm.OpenTerminalTabAsync(h.Id, focus: true);
                }));
        }

        items.Add(new CommandPaletteEntry("操作", "添加新服务器", "配置直连 / 跳板 / Mesh 路由服务器", "", () => _ = AddOrEditServerAsync(null)));
        items.Add(new CommandPaletteEntry("布局", "切换左右分屏终端", "同屏并行操作两个原生终端", "Alt+Shift+D", () => _ = _vm.ToggleSplitViewAsync()));
        items.Add(new CommandPaletteEntry("终端", "切换广播输入模式", "向所有已连接标签页同步键入命令", "", () => _vm.ToggleBroadcastMode()));
        items.Add(new CommandPaletteEntry("布局", "折叠 / 展开左侧服务器栏", "获得更宽的终端视野", "Ctrl+B", ToggleLeftSidebar));
        items.Add(new CommandPaletteEntry("布局", "折叠 / 展开右侧监控栏", "极简纯终端模式", "Ctrl+Shift+M", ToggleRightMonitorColumn));
        items.Add(new CommandPaletteEntry("桌面", "切换桌面常驻监控浮窗", "任务栏伴侣 / 边缘抽屉 / 独立浮窗", "Ctrl+Alt+M", () => _vm.ToggleDesktopResidency()));
        items.Add(new CommandPaletteEntry("导航", "打开 Mesh 组网互联", "P2P 直连、分享码与 Windows Hello 授信", "Ctrl+2", () => ShowAdminSection("mesh")));
        items.Add(new CommandPaletteEntry("导航", "打开跳板通道管理", "可视化拓扑与一键认证测试", "Ctrl+3", () => ShowAdminSection("jump")));
        items.Add(new CommandPaletteEntry("导航", "打开阈值告警与历史", "CPU/内存/磁盘 5% 迟滞告警与 SQLite WAL", "Ctrl+4", () => ShowAdminSection("alerts")));
        items.Add(new CommandPaletteEntry("导航", "打开全局设置与备份", "7 套终端配色、云同步与 macOS 兼容 JSON", "Ctrl+,", () => ShowAdminSection("settings")));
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
    // Lightweight Native Prompt Helper (for SFTP Mkdir / Rename / Chmod)
    // -------------------------------------------------------------------------

    private string? PromptSimpleInput(string title, string label, string defaultValue)
    {
        var box = new TextBox
        {
            Text = defaultValue,
            Style = (Style)FindResource("FluentTextBoxStyle"),
            Margin = new Thickness(0, 8, 0, 14)
        };
        box.SelectAll();

        string? result = null;
        var dlg = new Window
        {
            Title = title,
            Width = 360,
            SizeToContent = SizeToContent.Height,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Owner = this,
            ShowInTaskbar = false,
            Background = (Brush)FindResource("PanelBrush"),
            Foreground = (Brush)FindResource("TextPrimaryBrush"),
            FontFamily = (FontFamily)FindResource("UiFont")
        };

        var okBtn = new Button { Content = "确认", Style = (Style)FindResource("AccentButtonStyle"), MinWidth = 76 };
        var cancelBtn = new Button { Content = "取消", Style = (Style)FindResource("OutlineButtonStyle"), MinWidth = 72, Margin = new Thickness(0, 0, 8, 0) };
        okBtn.Click += (_, _) => { result = box.Text.Trim(); dlg.DialogResult = true; };
        cancelBtn.Click += (_, _) => dlg.DialogResult = false;
        box.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter) { result = box.Text.Trim(); dlg.DialogResult = true; }
            else if (e.Key == Key.Escape) { dlg.DialogResult = false; }
        };

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(cancelBtn);
        buttons.Children.Add(okBtn);

        var root = new StackPanel { Margin = new Thickness(16) };
        root.Children.Add(new TextBlock { Text = label, FontSize = 12, Foreground = (Brush)FindResource("TextSecondaryBrush") });
        root.Children.Add(box);
        root.Children.Add(buttons);
        dlg.Content = root;
        dlg.Loaded += (_, _) => box.Focus();

        return dlg.ShowDialog() == true ? result : null;
    }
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
