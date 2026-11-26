using System;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Media3D;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using WinForms = System.Windows.Forms;

namespace SSHMon.App.Windows;

/// <summary>
/// Multi-monitor-aware auto-hide 3px glowing rail (zero desktop obstruction when collapsed).
/// Uses a data-bound host list (zero click-drop during live telemetry updates), atomic PerMonitorV2
/// positioning via Win32 SetWindowPos, smooth cancelable slide animations respecting reduced motion,
/// and dynamic theme-aware glow effects.
/// </summary>
public partial class EdgeDrawerWindow : Window
{
    private const double CollapsedWidth = 8;
    private const double CollapsedHeight = 112;
    private const double ExpandedWidth = 256; // 248px card + 8px shadow margin

    private readonly IAppShellBridge _bridge;
    private readonly DispatcherTimer _expandDelayTimer;
    private readonly DispatcherTimer _collapseDelayTimer;
    private string _dockMode = "OuterRight";
    private bool _isExpanded;
    private bool _isCollapsing;
    private int _collapseSeq;
    private bool _isPinned;
    private bool _summaryUpdatePending;

    public EdgeDrawerWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _dockMode = _bridge.EdgeDrawerDockMode;
        InitializeComponent();

        DrawerHostsList.ItemsSource = _bridge.Hosts;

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
        IsVisibleChanged += OnWindowIsVisibleChanged;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

        ApplyDockOrientationVisuals();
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
        DrawerHeaderBorder.CornerRadius = left ? new CornerRadius(0, 11, 0, 0) : new CornerRadius(11, 0, 0, 0);
        DrawerFooterBorder.CornerRadius = left ? new CornerRadius(0, 0, 11, 0) : new CornerRadius(0, 0, 0, 11);

        if (!_isExpanded)
        {
            DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);
            DrawerTranslate.X = left ? -248 : 248;
        }

        MenuDockOuterRight.IsChecked = _dockMode == "OuterRight";
        MenuDockOuterLeft.IsChecked = _dockMode == "OuterLeft";
        MenuDockPrimaryRight.IsChecked = _dockMode == "PrimaryRight";
        MenuPinDrawer.IsChecked = _isPinned;
        PinDrawerLabel.Text = _isPinned ? "已固定" : "固定";
        PinDrawerBtn.SetResourceReference(ForegroundProperty, _isPinned ? "MintBrush" : "TextSecondaryBrush");
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: true);
        // Release fixed XAML Width/Height so native SetWindowPos drives layout cleanly on PerMonitorV2 displays
        ClearValue(WidthProperty);
        ClearValue(HeightProperty);
        PositionOnRightEdge();
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        PositionOnRightEdge();
        UpdateGlowAndSummary();
    }

    private void OnWindowIsVisibleChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (!IsVisible)
        {
            _expandDelayTimer.Stop();
            _collapseDelayTimer.Stop();
            _collapseSeq++;
            _isCollapsing = false;
            _isExpanded = false;
            DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);
            DrawerTranslate.X = IsLeftDocked ? -248 : 248;
            ExpandedDrawerShell.Visibility = Visibility.Collapsed;
            CollapsedRailHitZone.Visibility = Visibility.Visible;
        }
        else
        {
            PositionOnRightEdge();
            UpdateGlowAndSummary();
        }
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

        int physW = Math.Max(1, (int)Math.Round(dipW * dpiScale));
        int physH = Math.Max(1, (int)Math.Round(dipH * dpiScale));
        int physX = IsLeftDocked ? work.Left : work.Right - physW;
        int physY = work.Top + Math.Max(0, (work.Height - physH) / 2);

        // Move and resize atomically in physical pixels first to eliminate wrong-position resize flashes
        if (!Win32WindowInterop.MoveTopmostWindowPhysical(this, physX, physY, physW, physH))
        {
            var primaryWork = SystemParameters.WorkArea;
            Width = dipW;
            Height = dipH;
            Left = IsLeftDocked ? primaryWork.Left : primaryWork.Right - dipW;
            Top = primaryWork.Top + Math.Max(0, (primaryWork.Height - dipH) / 2.0);
        }
    }

    public void ExpandDrawer()
    {
        _expandDelayTimer.Stop();
        _collapseDelayTimer.Stop();

        if (_isCollapsing)
        {
            CancelCollapseAndReopen();
            return;
        }

        if (_isExpanded)
        {
            return;
        }

        _isExpanded = true;
        UpdateGlowAndSummary();
        PositionOnRightEdge();

        CollapsedRailHitZone.Visibility = Visibility.Collapsed;
        ExpandedDrawerShell.Visibility = Visibility.Visible;

        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);

        if (Win32WindowInterop.IsReducedMotionEnabled())
        {
            DrawerTranslate.X = 0;
            return;
        }

        double hiddenX = IsLeftDocked ? -248 : 248;
        DrawerTranslate.X = hiddenX;
        var slideIn = new DoubleAnimation(hiddenX, 0, TimeSpan.FromMilliseconds(180))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, slideIn);
    }

    private void CancelCollapseAndReopen()
    {
        _collapseSeq++;
        _isCollapsing = false;
        _isExpanded = true;

        double currentX = DrawerTranslate.X;
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);

        if (Win32WindowInterop.IsReducedMotionEnabled())
        {
            DrawerTranslate.X = 0;
            return;
        }

        DrawerTranslate.X = currentX;
        var restore = new DoubleAnimation(currentX, 0, TimeSpan.FromMilliseconds(130))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        };
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, restore);
    }

    public void CollapseDrawer(bool force = false)
    {
        _expandDelayTimer.Stop();
        _collapseDelayTimer.Stop();
        if (!_isExpanded || (_isPinned && !force))
        {
            return;
        }

        if (Win32WindowInterop.IsReducedMotionEnabled())
        {
            FinishCollapseImmediate();
            return;
        }

        _isCollapsing = true;
        int seq = ++_collapseSeq;

        double hiddenX = IsLeftDocked ? -248 : 248;
        var slideOut = new DoubleAnimation(DrawerTranslate.X, hiddenX, TimeSpan.FromMilliseconds(155))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn }
        };
        slideOut.Completed += (_, _) =>
        {
            if (seq != _collapseSeq || !_isCollapsing)
            {
                return;
            }

            if ((IsMouseOver || _isPinned || DrawerContextMenu.IsOpen) && !force)
            {
                CancelCollapseAndReopen();
                return;
            }

            FinishCollapseImmediate();
        };
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, slideOut);
    }

    private void FinishCollapseImmediate()
    {
        _collapseSeq++;
        _isCollapsing = false;
        _isExpanded = false;
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        DrawerTranslate.X = IsLeftDocked ? -248 : 248;
        ExpandedDrawerShell.Visibility = Visibility.Collapsed;
        CollapsedRailHitZone.Visibility = Visibility.Visible;
        PositionOnRightEdge();
    }

    private void OnWindowMouseEnter(object sender, MouseEventArgs e)
    {
        _collapseDelayTimer.Stop();

        if (_isCollapsing)
        {
            CancelCollapseAndReopen();
            return;
        }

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

    private void OnContextMenuClosed(object sender, RoutedEventArgs e)
    {
        if (_isExpanded && !_isPinned && !IsMouseOver)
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
        if (e.PropertyName is nameof(IAppShellBridge.AlertCount)
            or nameof(IAppShellBridge.OnlineCount)
            or nameof(IAppShellBridge.IsDarkTheme)
            or "")
        {
            ScheduleSummaryUpdate();
        }
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        ScheduleSummaryUpdate();
    }

    private void ScheduleSummaryUpdate()
    {
        if (_summaryUpdatePending)
        {
            return;
        }

        _summaryUpdatePending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _summaryUpdatePending = false;
            UpdateGlowAndSummary();
        }, DispatcherPriority.Background);
    }

    private void UpdateGlowAndSummary()
    {
        bool hasAlerts = _bridge.AlertCount > 0;
        GlowStrip.SetResourceReference(Border.BackgroundProperty, hasAlerts ? "CopperBrush" : "MintBrush");
        HeaderPulseDot.SetResourceReference(Shape.FillProperty, hasAlerts ? "CopperBrush" : "MintBrush");

        string glowColorKey = hasAlerts ? "CopperColor" : "MintColor";
        if (TryFindResource(glowColorKey) is Color themeColor)
        {
            GlowEffect.Color = themeColor;
        }
        else if (TryFindResource(hasAlerts ? "CopperBrush" : "MintBrush") is SolidColorBrush scb)
        {
            GlowEffect.Color = scb.Color;
        }

        DrawerSummaryText.Text = hasAlerts
            ? $"{_bridge.OnlineCount}/{_bridge.Hosts.Count} 在线 · {_bridge.AlertCount} 异常"
            : $"{_bridge.OnlineCount}/{_bridge.Hosts.Count} 在线 · 全部正常";

        DrawerEmptyState.Visibility = _bridge.Hosts.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnHostCardMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount != 2)
        {
            return;
        }

        if (e.OriginalSource is DependencyObject dep && IsInsideButton(dep))
        {
            return;
        }

        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            _bridge.OpenWorkspace(host.Id, openSftp: false);
            CollapseDrawer();
            e.Handled = true;
        }
    }

    private void OnHostOpenTerminalClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            _bridge.OpenWorkspace(host.Id, openSftp: false);
            CollapseDrawer();
        }
    }

    private void OnHostOpenSftpClick(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if ((sender as FrameworkElement)?.DataContext is IHostCardState host)
        {
            _bridge.OpenWorkspace(host.Id, openSftp: true);
            CollapseDrawer();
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
        DrawerTranslate.BeginAnimation(TranslateTransform.XProperty, null);
        IsVisibleChanged -= OnWindowIsVisibleChanged;
        DrawerContextMenu.Closed -= OnContextMenuClosed;
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged -= OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
    }
}

public sealed class EdgePercentToWidthConverter : IMultiValueConverter
{
    public object Convert(object[] values, Type targetType, object parameter, CultureInfo culture)
    {
        if (values.Length >= 2 && values[0] is double pct && values[1] is double totalWidth
            && double.IsFinite(pct) && double.IsFinite(totalWidth) && totalWidth > 0)
        {
            return Math.Clamp(pct, 0.0, 100.0) / 100.0 * totalWidth;
        }

        return 0.0;
    }

    public object[] ConvertBack(object value, Type[] targetTypes, object parameter, CultureInfo culture) =>
        [Binding.DoNothing, Binding.DoNothing];
}
