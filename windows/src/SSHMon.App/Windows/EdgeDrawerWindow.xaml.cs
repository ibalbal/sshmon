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
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using WinForms = System.Windows.Forms;

namespace SSHMon.App.Windows;

/// <summary>
/// Multi-monitor-aware auto-hide 3px glowing rail (zero desktop obstruction when collapsed).
/// Defaults to the outermost right screen edge (avoiding inter-monitor seams) with a 260ms hover dwell
/// delay, instant click-to-expand, optional pin lock, and selectable OuterRight / OuterLeft / PrimaryRight dock modes.
/// </summary>
public partial class EdgeDrawerWindow : Window
{
    private const double CollapsedWidth = 8;
    private const double CollapsedHeight = 112;
    private const double ExpandedWidth = 256; // 248px card + 8px shadow margin

    private readonly IAppShellBridge _bridge;
    private readonly DispatcherTimer _expandDelayTimer;
    private readonly DispatcherTimer _collapseDelayTimer;
    private readonly List<IHostCardState> _subscribedHosts = [];
    private string _dockMode = "OuterRight";
    private bool _isExpanded;
    private bool _isPinned;
    private bool _rebuildPending;

    public EdgeDrawerWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _dockMode = _bridge.EdgeDrawerDockMode;
        InitializeComponent();

        _expandDelayTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(260)
        };
        _expandDelayTimer.Tick += OnExpandDelayTick;

        _collapseDelayTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(500)
        };
        _collapseDelayTimer.Tick += OnCollapseDelayTick;

        SourceInitialized += OnSourceInitialized;
        Loaded += OnLoaded;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

        ApplyDockOrientationVisuals();
        ResubscribeHosts();
        UpdateGlowAndSummary();
    }

    private bool IsLeftDocked => string.Equals(_dockMode, "OuterLeft", StringComparison.OrdinalIgnoreCase);

    public void SetDockMode(string mode)
    {
        _dockMode = mode is "OuterLeft" or "PrimaryRight" ? mode : "OuterRight";
        ApplyDockOrientationVisuals();
        PositionOnRightEdge();
    }

    private void ApplyDockOrientationVisuals()
    {
        bool left = IsLeftDocked;
        CollapsedRailHitZone.HorizontalAlignment = left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        GlowStrip.HorizontalAlignment = left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        GlowStrip.CornerRadius = left ? new CornerRadius(0, 2, 2, 0) : new CornerRadius(2, 0, 0, 2);

        ExpandedDrawerShell.HorizontalAlignment = left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        ExpandedDrawerShell.Margin = left ? new Thickness(0, 6, 8, 6) : new Thickness(8, 6, 0, 6);
        ExpandedDrawerShell.CornerRadius = left ? new CornerRadius(0, 12, 12, 0) : new CornerRadius(12, 0, 0, 12);
        ExpandedDrawerShell.BorderThickness = left ? new Thickness(0, 1, 1, 1) : new Thickness(1, 1, 0, 1);

        if (!_isExpanded)
        {
            DrawerTranslate.X = left ? -248 : 248;
        }

        MenuDockOuterRight.IsChecked = _dockMode == "OuterRight";
        MenuDockOuterLeft.IsChecked = _dockMode == "OuterLeft";
        MenuDockPrimaryRight.IsChecked = _dockMode == "PrimaryRight";
        MenuPinDrawer.IsChecked = _isPinned;
        PinDrawerBtn.Content = _isPinned ? "已固定" : "固定";
        PinDrawerBtn.SetResourceReference(ForegroundProperty, _isPinned ? "MintBrush" : "TextSecondaryBrush");
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: true);
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        PositionOnRightEdge();
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(PositionOnRightEdge);
    }

    private WinForms.Screen ResolveTargetScreen()
    {
        var screens = WinForms.Screen.AllScreens;
        if (screens.Length == 0)
        {
            return WinForms.Screen.PrimaryScreen!;
        }

        return _dockMode switch
        {
            "OuterLeft" => screens.OrderBy(s => s.Bounds.Left).First(),
            "PrimaryRight" => WinForms.Screen.PrimaryScreen ?? screens[0],
            _ => screens.OrderByDescending(s => s.Bounds.Right).First()
        };
    }

    public void PositionOnRightEdge()
    {
        var screen = ResolveTargetScreen();
        var work = screen.WorkingArea;
        double dpiScale = Win32WindowInterop.GetDpiScaleForPhysicalPoint(
            work.Left + work.Width / 2,
            work.Top + work.Height / 2);

        double dipW = _isExpanded ? ExpandedWidth : CollapsedWidth;
        double dipH = _isExpanded
            ? Math.Clamp((work.Height / dpiScale) - 96, 320, 560)
            : CollapsedHeight;

        int physW = (int)Math.Round(dipW * dpiScale);
        int physH = (int)Math.Round(dipH * dpiScale);
        int physX = IsLeftDocked ? work.Left : work.Right - physW;
        int physY = work.Top + Math.Max(0, (work.Height - physH) / 2);

        Width = dipW;
        Height = dipH;

        if (!Win32WindowInterop.MoveTopmostWindowPhysical(this, physX, physY, physW, physH))
        {
            var primaryWork = SystemParameters.WorkArea;
            Left = IsLeftDocked ? primaryWork.Left : primaryWork.Right - dipW;
            Top = primaryWork.Top + Math.Max(0, (primaryWork.Height - dipH) / 2.0);
        }
    }

    public void ExpandDrawer()
    {
        _expandDelayTimer.Stop();
        _collapseDelayTimer.Stop();
        if (_isExpanded)
        {
            return;
        }

        _isExpanded = true;
        RebuildHostList();
        PositionOnRightEdge();

        CollapsedRailHitZone.Visibility = Visibility.Collapsed;
        ExpandedDrawerShell.Visibility = Visibility.Visible;

        double hiddenX = IsLeftDocked ? -248 : 248;
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        DrawerTranslate.X = hiddenX;

        var slideIn = new DoubleAnimation(hiddenX, 0, TimeSpan.FromMilliseconds(180))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, slideIn);
    }

    public void CollapseDrawer(bool force = false)
    {
        _expandDelayTimer.Stop();
        _collapseDelayTimer.Stop();
        if (!_isExpanded || (_isPinned && !force))
        {
            return;
        }

        double hiddenX = IsLeftDocked ? -248 : 248;
        var slideOut = new DoubleAnimation(DrawerTranslate.X, hiddenX, TimeSpan.FromMilliseconds(155))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn }
        };
        slideOut.Completed += (_, _) =>
        {
            if ((IsMouseOver || _isPinned) && !force)
            {
                return;
            }

            _isExpanded = false;
            ExpandedDrawerShell.Visibility = Visibility.Collapsed;
            CollapsedRailHitZone.Visibility = Visibility.Visible;
            PositionOnRightEdge();
        };
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, slideOut);
    }

    private void OnWindowMouseEnter(object sender, MouseEventArgs e)
    {
        _collapseDelayTimer.Stop();
        if (!_isExpanded)
        {
            // 260ms dwell prevents accidental expansion when cursor sweeps across or nears the edge
            _expandDelayTimer.Stop();
            _expandDelayTimer.Start();
        }
    }

    private void OnWindowMouseLeave(object sender, MouseEventArgs e)
    {
        _expandDelayTimer.Stop();
        if (_isExpanded && !_isPinned && !DrawerContextMenu.IsOpen)
        {
            _collapseDelayTimer.Stop();
            _collapseDelayTimer.Start();
        }
    }

    private void OnExpandDelayTick(object? sender, EventArgs e)
    {
        _expandDelayTimer.Stop();
        if (IsMouseOver && !_isExpanded)
        {
            ExpandDrawer();
        }
    }

    private void OnCollapseDelayTick(object? sender, EventArgs e)
    {
        _collapseDelayTimer.Stop();
        if (!IsMouseOver && !_isPinned && !DrawerContextMenu.IsOpen)
        {
            CollapseDrawer();
        }
    }

    private void OnCollapsedRailClick(object sender, MouseButtonEventArgs e)
    {
        ExpandDrawer();
        e.Handled = true;
    }

    private void OnTogglePinClick(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        ApplyDockOrientationVisuals();
    }

    private void OnMenuTogglePin(object sender, RoutedEventArgs e)
    {
        _isPinned = MenuPinDrawer.IsChecked;
        ApplyDockOrientationVisuals();
        if (_isPinned && !_isExpanded)
        {
            ExpandDrawer();
        }
    }

    private void OnMenuDockOuterRight(object sender, RoutedEventArgs e) => _bridge.EdgeDrawerDockMode = "OuterRight";
    private void OnMenuDockOuterLeft(object sender, RoutedEventArgs e) => _bridge.EdgeDrawerDockMode = "OuterLeft";
    private void OnMenuDockPrimaryRight(object sender, RoutedEventArgs e) => _bridge.EdgeDrawerDockMode = "PrimaryRight";

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            UpdateGlowAndSummary();
            if (_isExpanded)
            {
                ScheduleRebuild();
            }
        });
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            ResubscribeHosts();
            UpdateGlowAndSummary();
            if (_isExpanded)
            {
                ScheduleRebuild();
            }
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
        if (!_isExpanded)
        {
            return;
        }

        ScheduleRebuild();
    }

    private void ScheduleRebuild()
    {
        if (_rebuildPending)
        {
            return;
        }

        _rebuildPending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _rebuildPending = false;
            UpdateGlowAndSummary();
            if (_isExpanded)
            {
                RebuildHostList();
            }
        }, DispatcherPriority.Background);
    }

    private void UpdateGlowAndSummary()
    {
        bool hasAlerts = _bridge.AlertCount > 0;
        GlowStrip.SetResourceReference(Border.BackgroundProperty, hasAlerts ? "CopperBrush" : "MintBrush");
        HeaderPulseDot.SetResourceReference(Shape.FillProperty, hasAlerts ? "CopperBrush" : "MintBrush");
        GlowEffect.Color = hasAlerts ? Color.FromRgb(0xE8, 0xA8, 0x66) : Color.FromRgb(0x7D, 0xE3, 0xAD);

        DrawerSummaryText.Text = hasAlerts
            ? $"{_bridge.OnlineCount}/{_bridge.Hosts.Count} 在线 · {_bridge.AlertCount} 异常"
            : $"{_bridge.OnlineCount}/{_bridge.Hosts.Count} 在线 · 全部正常";
    }

    private void RebuildHostList()
    {
        DrawerHostsPanel.Children.Clear();

        if (_bridge.Hosts.Count == 0)
        {
            var empty = new TextBlock
            {
                Text = "尚未添加监控服务器",
                FontSize = 11.5,
                Margin = new Thickness(6, 20, 6, 20),
                HorizontalAlignment = HorizontalAlignment.Center
            };
            empty.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
            DrawerHostsPanel.Children.Add(empty);
            return;
        }

        foreach (var host in _bridge.Hosts)
        {
            DrawerHostsPanel.Children.Add(BuildHostRow(host));
        }
    }

    private Border BuildHostRow(IHostCardState host)
    {
        var card = new Border
        {
            Margin = new Thickness(0, 0, 0, 6),
            Padding = new Thickness(9, 7, 9, 7),
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
            Cursor = Cursors.Hand
        };
        card.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        card.SetResourceReference(Border.BorderBrushProperty, host.HasAlert ? "CopperBrush" : "BorderBrushSubtle");

        card.MouseEnter += (_, _) => card.SetResourceReference(Border.BackgroundProperty, "CardElevatedBrush");
        card.MouseLeave += (_, _) => card.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        card.MouseLeftButtonDown += (_, e) =>
        {
            if (e.ClickCount == 2)
            {
                _bridge.OpenWorkspace(host.Id, openSftp: false);
                CollapseDrawer();
                e.Handled = true;
            }
        };

        var stack = new StackPanel();

        // Row 1: Dot + Hostname + RTT + Detach button
        var topRow = new Grid();
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var dot = new Ellipse { Width = 6, Height = 6, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty,
            host.HostKeyChanged ? "CoralBrush"
            : host.HasAlert || host.IsConnecting ? "CopperBrush"
            : host.IsOnline ? "MintBrush" : "TextMutedBrush");
        left.Children.Add(dot);

        var title = new TextBlock
        {
            Text = host.DisplayName,
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            MaxWidth = 128,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        };
        title.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        left.Children.Add(title);

        Grid.SetColumn(left, 0);
        topRow.Children.Add(left);

        var right = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        if (!string.IsNullOrWhiteSpace(host.RttText))
        {
            var rtt = new TextBlock
            {
                Text = host.RttText,
                FontSize = 9.5,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 5, 0)
            };
            rtt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            rtt.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
            right.Children.Add(rtt);
        }

        var pinBtn = new Button
        {
            Content = "📌",
            ToolTip = "弹出独立仪表浮窗",
            Padding = new Thickness(4, 1, 4, 1),
            FontSize = 10
        };
        pinBtn.SetResourceReference(StyleProperty, "SubtleButtonStyle");
        pinBtn.Click += (_, e) =>
        {
            e.Handled = true;
            _bridge.ShowDetachedWidget(host.Id);
        };
        right.Children.Add(pinBtn);

        Grid.SetColumn(right, 1);
        topRow.Children.Add(right);
        stack.Children.Add(topRow);

        // Row 2: CPU & MEM compact bars
        var barsGrid = new Grid { Margin = new Thickness(0, 6, 0, 0) };
        barsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        barsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
        barsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var cpuBlock = BuildMiniMeter("CPU", host.CpuPercent, host.CpuText,
            host.CpuPercent >= _bridge.AlertRules.CpuThreshold ? "CopperBrush" : "MintBrush");
        var memBlock = BuildMiniMeter("MEM", host.MemoryPercent, host.MemoryText,
            host.MemoryPercent >= _bridge.AlertRules.MemoryThreshold ? "CopperBrush" : "BlueBrush");

        Grid.SetColumn(cpuBlock, 0);
        Grid.SetColumn(memBlock, 2);
        barsGrid.Children.Add(cpuBlock);
        barsGrid.Children.Add(memBlock);
        stack.Children.Add(barsGrid);

        // Row 3: Net rates
        var netRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 5, 0, 0) };
        var upText = new TextBlock { Text = $"↑ {StripArrow(host.NetworkUpText)}", FontSize = 9.5, Margin = new Thickness(0, 0, 10, 0) };
        upText.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        upText.SetResourceReference(TextBlock.ForegroundProperty, "MintBrush");

        var downText = new TextBlock { Text = $"↓ {StripArrow(host.NetworkDownText)}", FontSize = 9.5 };
        downText.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        downText.SetResourceReference(TextBlock.ForegroundProperty, "BlueBrush");

        netRow.Children.Add(upText);
        netRow.Children.Add(downText);
        stack.Children.Add(netRow);

        card.Child = stack;
        return card;
    }

    private static StackPanel BuildMiniMeter(string label, double? percent, string valueText, string barBrushKey)
    {
        var sp = new StackPanel();
        var header = new Grid();
        var lbl = new TextBlock { Text = label, FontSize = 9.5 };
        lbl.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");

        var val = new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(valueText) ? "--%" : valueText,
            FontSize = 9.5,
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Right
        };
        val.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        val.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");

        header.Children.Add(lbl);
        header.Children.Add(val);
        sp.Children.Add(header);

        var track = new Border
        {
            Height = 3,
            CornerRadius = new CornerRadius(1.5),
            Margin = new Thickness(0, 2, 0, 0),
            ClipToBounds = true
        };
        track.SetResourceReference(Border.BackgroundProperty, "HoverBrush");

        double ratio = percent.HasValue && double.IsFinite(percent.Value) ? Math.Clamp(percent.Value / 100.0, 0, 1) : 0;
        var fillGrid = new Grid();
        fillGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(ratio, GridUnitType.Star) });
        fillGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1 - ratio, GridUnitType.Star) });

        var fill = new Border { CornerRadius = new CornerRadius(1.5) };
        fill.SetResourceReference(Border.BackgroundProperty, barBrushKey);
        Grid.SetColumn(fill, 0);
        fillGrid.Children.Add(fill);
        track.Child = fillGrid;
        sp.Children.Add(track);

        return sp;
    }

    private static string StripArrow(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "--";
        return raw.Trim().TrimStart('↑', '↓', ' ');
    }

    private void OnOpenWorkspaceClick(object sender, RoutedEventArgs e)
    {
        _bridge.OpenWorkspace();
        CollapseDrawer();
    }

    private void OnDisableDrawerClick(object sender, RoutedEventArgs e)
    {
        _bridge.EdgeDrawerEnabled = false;
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _expandDelayTimer.Stop();
        _expandDelayTimer.Tick -= OnExpandDelayTick;
        _collapseDelayTimer.Stop();
        _collapseDelayTimer.Tick -= OnCollapseDelayTick;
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
