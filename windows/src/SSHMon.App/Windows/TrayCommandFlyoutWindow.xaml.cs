using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Windows;

/// <summary>
/// Windows 11 Quick-Settings-inspired bottom-right system tray command flyout (356px wide, Acrylic backdrop).
/// Auto-hides smoothly on focus loss or Esc.
/// </summary>
public partial class TrayCommandFlyoutWindow : Window
{
    private readonly IAppShellBridge _bridge;
    private readonly List<IHostCardState> _subscribedHosts = [];
    private DateTime _lastHiddenUtc = DateTime.MinValue;
    private bool _suppressDeactivateHide;
    private bool _rebuildPending;

    public TrayCommandFlyoutWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        InitializeComponent();

        SourceInitialized += OnSourceInitialized;
        Deactivated += OnWindowDeactivated;
        SizeChanged += OnWindowSizeChanged;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;

        ResubscribeHosts();
        SyncHeaderAndTiles();
        RebuildHostCards();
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
        RebuildHostCards();

        if (!IsVisible)
        {
            Show();
        }

        UpdateLayout();
        PositionBottomRight();
        Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme, useAcrylic: true);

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

        Activate();
        Dispatcher.BeginInvoke(() => _suppressDeactivateHide = false, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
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
            HideFlyout();
            e.Handled = true;
        }
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            SyncHeaderAndTiles();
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
            SyncHeaderAndTiles();
            ScheduleRebuildHostCards();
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
        if (!IsVisible)
        {
            return;
        }

        ScheduleRebuildHostCards();
    }

    private void ScheduleRebuildHostCards()
    {
        if (_rebuildPending)
        {
            return;
        }

        _rebuildPending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _rebuildPending = false;
            SyncHeaderAndTiles();
            RebuildHostCards();
        }, System.Windows.Threading.DispatcherPriority.Background);
    }

    private void SyncHeaderAndTiles()
    {
        OnlineSummaryText.Text = $"{_bridge.OnlineCount} / {_bridge.Hosts.Count} 在线";

        if (_bridge.AlertCount > 0)
        {
            HeaderAlertPill.Visibility = Visibility.Visible;
            HeaderAlertText.Text = $"{_bridge.AlertCount} 异常";
        }
        else
        {
            HeaderAlertPill.Visibility = Visibility.Collapsed;
        }

        TileTaskbar.IsChecked = _bridge.TaskbarCompanionEnabled;
        TileEdgeDrawer.IsChecked = _bridge.EdgeDrawerEnabled;
        TileClickThrough.IsChecked = _bridge.ClickThroughEnabled;
        TilePreventSleep.IsChecked = _bridge.PreventSleepEnabled;

        CollectDetachedBtn.Content = _bridge.DetachedCount > 0
            ? $"收纳浮窗 ({_bridge.DetachedCount})"
            : "收纳浮窗";
    }

    private void RebuildHostCards()
    {
        HostCardsPanel.Children.Clear();
        string query = (SearchBox.Text ?? string.Empty).Trim();
        bool alertsOnly = AlertsOnlyToggle.IsChecked == true;

        var filtered = _bridge.Hosts.Where(h =>
        {
            if (alertsOnly && !h.HasAlert && !h.HostKeyChanged && h.IsOnline)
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
        }).ToList();

        if (filtered.Count == 0)
        {
            EmptyStatePanel.Visibility = Visibility.Visible;
            EmptyStateText.Text = alertsOnly ? "太棒了，当前没有异常主机" : "未找到匹配的主机";
            return;
        }

        EmptyStatePanel.Visibility = Visibility.Collapsed;

        foreach (var host in filtered)
        {
            HostCardsPanel.Children.Add(BuildHostCard(host));
        }
    }

    private Border BuildHostCard(IHostCardState host)
    {
        var card = new Border
        {
            Margin = new Thickness(0, 0, 0, 7),
            Padding = new Thickness(10, 8, 10, 8),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Cursor = Cursors.Hand
        };
        card.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        card.SetResourceReference(Border.BorderBrushProperty, host.HasAlert ? "CopperBrush" : "BorderBrushSubtle");

        card.MouseEnter += (_, _) => card.SetResourceReference(Border.BackgroundProperty, "CardElevatedBrush");
        card.MouseLeave += (_, _) => card.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        card.MouseLeftButtonUp += (_, _) =>
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: false);
        };

        var rootStack = new StackPanel();

        // Top row: status dot + name + RTT + quick actions
        var topGrid = new Grid();
        topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftInfo = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var dot = new Ellipse { Width = 7, Height = 7, Margin = new Thickness(0, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty,
            host.HostKeyChanged ? "CoralBrush"
            : host.HasAlert || host.IsConnecting ? "CopperBrush"
            : host.IsOnline ? "MintBrush" : "TextMutedBrush");
        leftInfo.Children.Add(dot);

        var nameText = new TextBlock
        {
            Text = host.DisplayName,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            MaxWidth = 132,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        };
        nameText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        leftInfo.Children.Add(nameText);

        if (!string.IsNullOrWhiteSpace(host.RttText))
        {
            var rttText = new TextBlock
            {
                Text = host.RttText,
                FontSize = 10,
                Margin = new Thickness(6, 1, 0, 0),
                VerticalAlignment = VerticalAlignment.Center
            };
            rttText.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            rttText.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
            leftInfo.Children.Add(rttText);
        }

        Grid.SetColumn(leftInfo, 0);
        topGrid.Children.Add(leftInfo);

        // Quick action buttons
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var btnTerm = CreateCardActionButton("终端", "打开 SSH 终端", () =>
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: false);
        });
        var btnSftp = CreateCardActionButton("SFTP", "打开 SFTP 文件管理", () =>
        {
            HideFlyout();
            _bridge.OpenWorkspace(host.Id, openSftp: true);
        });
        var btnPin = CreateCardActionButton("📌", "弹出独立桌面仪表浮窗", () =>
        {
            _bridge.ShowDetachedWidget(host.Id);
        });

        actions.Children.Add(btnTerm);
        actions.Children.Add(btnSftp);
        actions.Children.Add(btnPin);

        Grid.SetColumn(actions, 1);
        topGrid.Children.Add(actions);
        rootStack.Children.Add(topGrid);

        // Metrics row
        var metricsPanel = new WrapPanel { Margin = new Thickness(14, 5, 0, 0) };
        metricsPanel.Children.Add(BuildMetricChip("CPU", host.CpuText, host.CpuPercent >= _bridge.AlertRules.CpuThreshold ? "CopperBrush" : "TextSecondaryBrush"));
        metricsPanel.Children.Add(BuildMetricChip("MEM", host.MemoryText, host.MemoryPercent >= _bridge.AlertRules.MemoryThreshold ? "CopperBrush" : "TextSecondaryBrush"));
        metricsPanel.Children.Add(BuildMetricChip("↑", StripArrow(host.NetworkUpText), "MintBrush"));
        metricsPanel.Children.Add(BuildMetricChip("↓", StripArrow(host.NetworkDownText), "BlueBrush"));
        rootStack.Children.Add(metricsPanel);

        // Optional alert line
        if (host.HasAlert && !string.IsNullOrWhiteSpace(host.AlertMessage))
        {
            var alertLine = new TextBlock
            {
                Text = $"⚠ {host.AlertMessage}",
                FontSize = 10.5,
                Margin = new Thickness(14, 4, 0, 0),
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            alertLine.SetResourceReference(TextBlock.ForegroundProperty, "CopperBrush");
            rootStack.Children.Add(alertLine);
        }

        card.Child = rootStack;
        return card;
    }

    private Button CreateCardActionButton(string label, string tooltip, Action onClick)
    {
        var btn = new Button
        {
            Content = label,
            ToolTip = tooltip,
            Padding = new Thickness(6, 2, 6, 2),
            Margin = new Thickness(3, 0, 0, 0),
            FontSize = 10.5
        };
        btn.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btn.Click += (_, e) =>
        {
            e.Handled = true;
            onClick();
        };
        return btn;
    }

    private static StackPanel BuildMetricChip(string prefix, string value, string valueBrushKey)
    {
        var sp = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 10, 0) };
        var p = new TextBlock { Text = prefix + " ", FontSize = 10 };
        p.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");

        var v = new TextBlock { Text = string.IsNullOrWhiteSpace(value) ? "--" : value, FontSize = 10.5, FontWeight = FontWeights.SemiBold };
        v.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        v.SetResourceReference(TextBlock.ForegroundProperty, valueBrushKey);

        sp.Children.Add(p);
        sp.Children.Add(v);
        return sp;
    }

    private static string StripArrow(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "--";
        return raw.Trim().TrimStart('↑', '↓', ' ');
    }

    private void OnSearchTextChanged(object sender, TextChangedEventArgs e)
    {
        SearchPlaceholder.Visibility = string.IsNullOrEmpty(SearchBox.Text) ? Visibility.Visible : Visibility.Collapsed;
        RebuildHostCards();
    }

    private void OnFilterChanged(object sender, RoutedEventArgs e) => RebuildHostCards();

    private void OnOpenWorkspaceClick(object sender, RoutedEventArgs e)
    {
        HideFlyout();
        _bridge.OpenWorkspace();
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
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged -= OnHostsCollectionChanged;
        foreach (var h in _subscribedHosts)
        {
            h.PropertyChanged -= OnHostPropertyChanged;
        }
        _subscribedHosts.Clear();
    }
}
