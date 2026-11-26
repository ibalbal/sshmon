using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Media3D;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Windows;

/// <summary>
/// Windows 11 Quick-Settings-inspired bottom-right system tray command flyout.
/// Uses Win32 foreground activation for reliable click-outside auto-hide, an in-place synced
/// data-bound host list (zero click-drop during live telemetry updates), unified alert filtering,
/// quick server creation, and reduced-motion-aware reveal animations.
/// </summary>
public partial class TrayCommandFlyoutWindow : Window
{
    private readonly IAppShellBridge _bridge;
    private readonly List<IHostCardState> _subscribedHosts = [];
    private readonly ObservableCollection<IHostCardState> _filteredHosts = [];
    private DateTime _lastHiddenUtc = DateTime.MinValue;
    private bool _suppressDeactivateHide;
    private bool _syncPending;

    public TrayCommandFlyoutWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        InitializeComponent();

        HostCardsList.ItemsSource = _filteredHosts;

        SourceInitialized += OnSourceInitialized;
        Deactivated += OnWindowDeactivated;
        SizeChanged += OnWindowSizeChanged;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

        ResubscribeHosts();
        SyncHeaderAndTiles();
        SyncFilteredHosts();
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: false);
        Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme, useAcrylic: true);
    }

    public void ToggleFlyout()
    {
        if (IsVisible)
        {
            HideFlyout();
            return;
        }

        // Prevent immediate reopen when user clicks the tray icon to dismiss the active flyout
        if ((DateTime.UtcNow - _lastHiddenUtc).TotalMilliseconds < 220)
        {
            return;
        }

        ShowFlyout();
    }

    public void ShowFlyout()
    {
        _suppressDeactivateHide = true;
        SyncHeaderAndTiles();
        SyncFilteredHosts();

        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();
        PositionBottomRight();
        Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme, useAcrylic: true);

        ShellTranslate.BeginAnimation(TranslateTransform.YProperty, null);
        RootShell.BeginAnimation(OpacityProperty, null);

        if (Win32WindowInterop.IsReducedMotionEnabled())
        {
            ShellTranslate.Y = 0;
            RootShell.Opacity = 1;
        }
        else
        {
            // Smooth Win11 upward reveal animation
            ShellTranslate.Y = 14;
            RootShell.Opacity = 0;

            var slide = new DoubleAnimation(14, 0, TimeSpan.FromMilliseconds(170))
            {
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
            };
            var fade = new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(150));
            ShellTranslate.BeginAnimation(TranslateTransform.YProperty, slide);
            RootShell.BeginAnimation(OpacityProperty, fade);
        }

        // Reliable Win32 foreground activation even when opened from the WS_EX_NOACTIVATE taskbar pill or WinForms tray
        Win32WindowInterop.BringToForeground(this);

        Dispatcher.BeginInvoke(() =>
        {
            if (IsVisible)
            {
                SearchBox.Focus();
                Keyboard.Focus(SearchBox);
                SearchBox.SelectAll();
            }

            _suppressDeactivateHide = false;
        }, DispatcherPriority.ApplicationIdle);
    }

    public void HideFlyout()
    {
        if (!IsVisible)
        {
            return;
        }

        _lastHiddenUtc = DateTime.UtcNow;
        Hide();
    }

    public void PositionBottomRight()
    {
        var workArea = SystemParameters.WorkArea;
        double h = ActualHeight > 0 ? ActualHeight : 460;
        double bottomOffset = _bridge.TaskbarCompanionEnabled ? 50 : 12;
        Left = Math.Max(workArea.Left + 12, workArea.Right - Width - 16);
        Top = Math.Max(workArea.Top + 12, workArea.Bottom - h - bottomOffset);
        Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (IsVisible)
            {
                PositionBottomRight();
            }
        });
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (IsVisible)
        {
            PositionBottomRight();
        }
    }

    private void OnWindowDeactivated(object? sender, EventArgs e)
    {
        if (!_suppressDeactivateHide && IsVisible)
        {
            HideFlyout();
        }
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            if (!string.IsNullOrEmpty(SearchBox.Text))
            {
                SearchBox.Clear();
                e.Handled = true;
                return;
            }

            HideFlyout();
            e.Handled = true;
        }
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            SyncHeaderAndTiles();

            if (e.PropertyName == nameof(IAppShellBridge.TaskbarCompanionEnabled) && IsVisible)
            {
                PositionBottomRight();
            }

            if (e.PropertyName == nameof(IAppShellBridge.IsDarkTheme) && IsLoaded)
            {
                Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme, useAcrylic: true);
            }
        });
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            ResubscribeHosts();
            ScheduleSync();
        });
    }

    private void ResubscribeHosts()
    {
        foreach (var h in _subscribedHosts)
        {
            h.PropertyChanged -= OnHostPropertyChanged;
        }
        _subscribedHosts.Clear();

        foreach (var h in _bridge.Hosts)
        {
            h.PropertyChanged += OnHostPropertyChanged;
            _subscribedHosts.Add(h);
        }
    }

    private void OnHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        // Only re-evaluate filter/sort/summary on structural state changes; numeric telemetry updates bind live without rebuilding!
        if (e.PropertyName is nameof(IHostCardState.IsOnline)
            or nameof(IHostCardState.IsConnecting)
            or nameof(IHostCardState.HasAlert)
            or nameof(IHostCardState.HostKeyChanged)
            or nameof(IHostCardState.IsStarred)
            or nameof(IHostCardState.DisplayName)
            or nameof(IHostCardState.RouteSummary)
            or nameof(IHostCardState.OsSummary)
            or "")
        {
            ScheduleSync();
        }
    }

    private void ScheduleSync()
    {
        if (_syncPending)
        {
            return;
        }

        _syncPending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _syncPending = false;
            SyncHeaderAndTiles();
            SyncFilteredHosts();
        }, DispatcherPriority.Background);
    }

    private static bool IsAlertHost(IHostCardState host) => host.HasAlert || host.HostKeyChanged;

    private void SyncHeaderAndTiles()
    {
        int totalHosts = _bridge.Hosts.Count;
        int onlineCount = _bridge.OnlineCount;
        int alertCount = _bridge.Hosts.Count(IsAlertHost);
        bool hasKeyChanged = _bridge.Hosts.Any(h => h.HostKeyChanged);

        OnlineSummaryText.Text = $"{onlineCount} / {totalHosts} 在线";

        string dotBrushKey = hasKeyChanged
            ? "CoralBrush"
            : alertCount > 0
                ? "CopperBrush"
                : onlineCount > 0
                    ? "MintBrush"
                    : totalHosts > 0
                        ? "CoralBrush"
                        : "TextMutedBrush";
        HeaderStatusDot.SetResourceReference(Shape.FillProperty, dotBrushKey);

        if (alertCount > 0)
        {
            HeaderAlertPill.Visibility = Visibility.Visible;
            HeaderAlertText.Text = $"{alertCount} 异常";
        }
        else
        {
            HeaderAlertPill.Visibility = Visibility.Collapsed;
        }

        TileTaskbar.IsChecked = _bridge.TaskbarCompanionEnabled;
        TileEdgeDrawer.IsChecked = _bridge.EdgeDrawerEnabled;
        TileClickThrough.IsChecked = _bridge.ClickThroughEnabled;
        TilePreventSleep.IsChecked = _bridge.PreventSleepEnabled;

        TileEdgeDrawerSub.Text = _bridge.EdgeDrawerDockMode switch
        {
            "OuterLeft" => "左边缘 3px 滑出",
            "PrimaryRight" => "主屏右侧 3px 滑出",
            _ => "右边缘 3px 滑出"
        };

        CollectDetachedBtn.Content = _bridge.DetachedCount > 0
            ? $"收纳 ({_bridge.DetachedCount})"
            : "收纳浮窗";
    }

    private void SyncFilteredHosts()
    {
        string query = (SearchBox.Text ?? string.Empty).Trim();
        bool alertsOnly = AlertsOnlyToggle.IsChecked == true;

        var desired = _bridge.Hosts
            .Where(h =>
            {
                if (alertsOnly && !IsAlertHost(h))
                {
                    return false;
                }

                if (string.IsNullOrEmpty(query))
                {
                    return true;
                }

                return h.DisplayName.Contains(query, StringComparison.OrdinalIgnoreCase)
                    || h.RouteSummary.Contains(query, StringComparison.OrdinalIgnoreCase)
                    || (h.Server.Host?.Contains(query, StringComparison.OrdinalIgnoreCase) ?? false)
                    || h.OsSummary.Contains(query, StringComparison.OrdinalIgnoreCase);
            })
            .OrderByDescending(h => h.IsStarred)
            .ThenByDescending(IsAlertHost)
            .ThenByDescending(h => h.IsOnline)
            .ThenBy(h => h.DisplayName, StringComparer.OrdinalIgnoreCase)
            .ToList();

        // In-place reconciliation preserves item containers and button focus/clicks
        var desiredSet = new HashSet<IHostCardState>(desired);
        for (int i = _filteredHosts.Count - 1; i >= 0; i--)
        {
            if (!desiredSet.Contains(_filteredHosts[i]))
            {
                _filteredHosts.RemoveAt(i);
            }
        }

        for (int i = 0; i < desired.Count; i++)
        {
            var target = desired[i];
            if (i < _filteredHosts.Count && ReferenceEquals(_filteredHosts[i], target))
            {
                continue;
            }

            int existingIdx = _filteredHosts.IndexOf(target);
            if (existingIdx >= 0)
            {
                _filteredHosts.Move(existingIdx, i);
            }
            else
            {
                _filteredHosts.Insert(i, target);
            }
        }

        if (_filteredHosts.Count == 0)
        {
            EmptyStatePanel.Visibility = Visibility.Visible;
            EmptyStateText.Text = _bridge.Hosts.Count == 0
                ? "尚未添加监控服务器，点击底部「添加服务器」开始"
                : alertsOnly
                    ? "当前没有异常告警主机"
                    : "未找到匹配的主机";
        }
        else
        {
            EmptyStatePanel.Visibility = Visibility.Collapsed;
        }
    }

    private void OnHostCardMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject dep && IsInsideButton(dep))
        {
            return;
        }

        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: false);
            e.Handled = true;
        }
    }

    private void OnHostOpenTerminalClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: false);
        }
    }

    private void OnHostOpenSftpClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: true);
        }
    }

    private void OnHostDetachWidgetClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            _bridge.ShowDetachedWidget(host.Id);
        }
    }

    private static bool IsInsideButton(DependencyObject source)
    {
        DependencyObject? current = source;
        while (current is not null)
        {
            if (current is ButtonBase)
            {
                return true;
            }

            current = current is Visual or Visual3D
                ? VisualTreeHelper.GetParent(current)
                : LogicalTreeHelper.GetParent(current);
        }
        return false;
    }

    private void OnSearchTextChanged(object sender, TextChangedEventArgs e)
    {
        bool empty = string.IsNullOrEmpty(SearchBox.Text);
        SearchPlaceholder.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        ClearSearchBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        SyncFilteredHosts();
    }

    private void OnClearSearchClick(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SearchBox.Focus();
    }

    private void OnHeaderAlertPillClick(object sender, MouseButtonEventArgs e)
    {
        AlertsOnlyToggle.IsChecked = !(AlertsOnlyToggle.IsChecked == true);
        e.Handled = true;
    }

    private void OnFilterChanged(object sender, RoutedEventArgs e) => SyncFilteredHosts();

    private void OnOpenWorkspaceClick(object sender, RoutedEventArgs e)
    {
        HideFlyout();
        _bridge.OpenWorkspace();
    }

    private void OnAddServerClick(object sender, RoutedEventArgs e)
    {
        HideFlyout();
        _bridge.BeginAddServerViaPeer(string.Empty);
    }

    private void OnTileTaskbarClick(object sender, RoutedEventArgs e)
    {
        _bridge.TaskbarCompanionEnabled = TileTaskbar.IsChecked == true;
    }

    private void OnTileEdgeDrawerClick(object sender, RoutedEventArgs e)
    {
        _bridge.EdgeDrawerEnabled = TileEdgeDrawer.IsChecked == true;
    }

    private void OnTileClickThroughClick(object sender, RoutedEventArgs e)
    {
        _bridge.ClickThroughEnabled = TileClickThrough.IsChecked == true;
    }

    private void OnTilePreventSleepClick(object sender, RoutedEventArgs e)
    {
        _bridge.PreventSleepEnabled = TilePreventSleep.IsChecked == true;
    }

    private void OnSettingsClick(object sender, RoutedEventArgs e)
    {
        HideFlyout();
        _bridge.OpenAdminSection("settings");
    }

    private void OnCollectDetachedClick(object sender, RoutedEventArgs e)
    {
        _bridge.CollectAllDetachedWidgets();
    }

    private void OnExitClick(object sender, RoutedEventArgs e)
    {
        HideFlyout();
        _bridge.RequestExitApplication();
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        ShellTranslate.BeginAnimation(TranslateTransform.YProperty, null);
        RootShell.BeginAnimation(OpacityProperty, null);
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged -= OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
        foreach (var h in _subscribedHosts)
        {
            h.PropertyChanged -= OnHostPropertyChanged;
        }
        _subscribedHosts.Clear();
    }
}
