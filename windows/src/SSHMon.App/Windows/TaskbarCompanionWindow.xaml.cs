using System;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Windows;

/// <summary>
/// Native-feeling Windows 11 taskbar companion pill (28-30px height).
/// Docks cleanly along the bottom taskbar left of the notification tray so maximized windows do not occlude it.
/// Supports mouse-wheel host switching, 2-60s auto-carousel (pause on hover), left-click flyout toggle, and compact context menu.
/// </summary>
public partial class TaskbarCompanionWindow : Window
{
    private readonly IAppShellBridge _bridge;
    private readonly DispatcherTimer _carouselTimer;
    private IHostCardState? _activeHost;
    private int _hostIndex;
    private bool _carouselEnabled = true;
    private bool _isHovered;
    private bool _hasManualPosition;
    private bool _isDragging;

    public TaskbarCompanionWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        InitializeComponent();

        _carouselTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromSeconds(5)
        };
        _carouselTimer.Tick += OnCarouselTick;

        SourceInitialized += OnSourceInitialized;
        Loaded += OnLoaded;
        SizeChanged += OnWindowSizeChanged;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

        StartPulseAnimation();
        SelectHostAtIndex(0);
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: true);
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        PositionNearTaskbar();
        if (_carouselEnabled)
        {
            _carouselTimer.Start();
        }
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!_hasManualPosition && IsLoaded)
        {
            PositionNearTaskbar();
        }
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (!_hasManualPosition)
            {
                PositionNearTaskbar();
            }
        });
    }

    public void PositionNearTaskbar()
    {
        _hasManualPosition = false;
        var workArea = SystemParameters.WorkArea;
        double screenW = SystemParameters.PrimaryScreenWidth;
        double screenH = SystemParameters.PrimaryScreenHeight;
        double w = ActualWidth > 0 ? ActualWidth : MinWidth;
        double h = Height;

        double bottomTaskbarHeight = screenH - workArea.Bottom;
        if (bottomTaskbarHeight >= 32)
        {
            // Sit cleanly inside the Windows 11 taskbar strip to the left of the system tray / clock cluster
            const double trayClusterReserved = 236;
            Left = Math.Max(workArea.Left + 12, screenW - trayClusterReserved - w);
            Top = workArea.Bottom + Math.Max(0, (bottomTaskbarHeight - h) / 2.0);
        }
        else
        {
            // Fallback when taskbar is auto-hidden or docked on another screen edge
            Left = Math.Max(workArea.Left + 12, workArea.Right - w - 14);
            Top = Math.Max(workArea.Top + 12, workArea.Bottom - h - 6);
        }
    }

    public void SetCarouselIntervalSeconds(int seconds)
    {
        int clamped = Math.Clamp(seconds, 2, 60);
        _carouselTimer.Interval = TimeSpan.FromSeconds(clamped);
    }

    public void SetCarouselEnabled(bool enabled)
    {
        _carouselEnabled = enabled;
        MenuAutoRotate.IsChecked = enabled;
        if (enabled && !_isHovered)
        {
            _carouselTimer.Start();
        }
        else
        {
            _carouselTimer.Stop();
        }
    }

    private void StartPulseAnimation()
    {
        var anim = new DoubleAnimation
        {
            From = 0.28,
            To = 0.92,
            Duration = TimeSpan.FromMilliseconds(1600),
            AutoReverse = true,
            RepeatBehavior = RepeatBehavior.Forever
        };
        PulseRing.BeginAnimation(OpacityProperty, anim);
    }

    private void OnCarouselTick(object? sender, EventArgs e)
    {
        if (!_carouselEnabled || _isHovered || _bridge.Hosts.Count <= 1)
        {
            return;
        }

        StepHost(1);
    }

    private void StepHost(int delta)
    {
        int count = _bridge.Hosts.Count;
        if (count == 0)
        {
            SelectHost(null);
            return;
        }

        _hostIndex = ((_hostIndex + delta) % count + count) % count;
        SelectHostAtIndex(_hostIndex);
    }

    private void SelectHostAtIndex(int index)
    {
        int count = _bridge.Hosts.Count;
        if (count == 0)
        {
            _hostIndex = 0;
            SelectHost(null);
            return;
        }

        _hostIndex = Math.Clamp(index, 0, count - 1);
        SelectHost(_bridge.Hosts[_hostIndex]);
    }

    private void SelectHost(IHostCardState? host)
    {
        if (ReferenceEquals(_activeHost, host))
        {
            UpdateDisplay();
            return;
        }

        if (_activeHost is not null)
        {
            _activeHost.PropertyChanged -= OnActiveHostPropertyChanged;
        }

        _activeHost = host;
        if (_activeHost is not null)
        {
            _activeHost.PropertyChanged += OnActiveHostPropertyChanged;
        }

        UpdateDisplay();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(IAppShellBridge.AlertCount)
            or nameof(IAppShellBridge.OnlineCount)
            or nameof(IAppShellBridge.IsDarkTheme)
            or "")
        {
            Dispatcher.BeginInvoke(UpdateDisplay);
        }
    }

    private void OnHostsCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (_bridge.Hosts.Count == 0)
            {
                SelectHost(null);
                return;
            }

            if (_activeHost is null || !_bridge.Hosts.Contains(_activeHost))
            {
                SelectHostAtIndex(Math.Min(_hostIndex, _bridge.Hosts.Count - 1));
            }
            else
            {
                _hostIndex = _bridge.Hosts.IndexOf(_activeHost);
                UpdateDisplay();
            }
        });
    }

    private void OnActiveHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(UpdateDisplay);
    }

    private void UpdateDisplay()
    {
        int alertCount = _bridge.AlertCount;
        if (alertCount > 0)
        {
            AlertBadge.Visibility = Visibility.Visible;
            AlertCountText.Text = alertCount > 99 ? "99+" : alertCount.ToString();
        }
        else
        {
            AlertBadge.Visibility = Visibility.Collapsed;
        }

        if (_activeHost is null)
        {
            HostNameText.Text = "SSH Mon";
            IndexText.Text = "";
            CpuValueText.Text = "--%";
            MemValueText.Text = "--%";
            NetUpText.Text = "↑--";
            NetDownText.Text = "↓--";
            SetStatusColor("TextMutedBrush", "HoverBrush");
            PillSurface.ToolTip = "SSH Mon · 暂无监控主机（左键打开飞出中心）";
            return;
        }

        HostNameText.Text = _activeHost.DisplayName;
        IndexText.Text = _bridge.Hosts.Count > 1 ? $"{_hostIndex + 1}/{_bridge.Hosts.Count}" : "";

        CpuValueText.Text = FormatIntegerPercent(_activeHost.CpuPercent);
        MemValueText.Text = FormatIntegerPercent(_activeHost.MemoryPercent);
        NetUpText.Text = $"↑{StripArrow(_activeHost.NetworkUpText)}";
        NetDownText.Text = $"↓{StripArrow(_activeHost.NetworkDownText)}";

        if (_activeHost.HostKeyChanged)
        {
            SetStatusColor("CoralBrush", "CoralSoftBrush");
        }
        else if (_activeHost.HasAlert || _activeHost.IsConnecting)
        {
            SetStatusColor("CopperBrush", "CopperSoftBrush");
        }
        else if (_activeHost.IsOnline)
        {
            SetStatusColor("MintBrush", "MintSoftBrush");
        }
        else
        {
            SetStatusColor("TextMutedBrush", "HoverBrush");
        }

        CpuValueText.SetResourceReference(TextBlock.ForegroundProperty,
            _activeHost.CpuPercent >= _bridge.AlertRules.CpuThreshold ? "CopperBrush" : "TextPrimaryBrush");
        MemValueText.SetResourceReference(TextBlock.ForegroundProperty,
            _activeHost.MemoryPercent >= _bridge.AlertRules.MemoryThreshold ? "CopperBrush" : "TextPrimaryBrush");

        string statusHint = _activeHost.HasAlert
            ? $"告警：{_activeHost.AlertMessage}"
            : (_activeHost.IsOnline ? $"在线 · {_activeHost.RttText}" : "未连接");
        PillSurface.ToolTip = $"{_activeHost.DisplayName} ({statusHint})\n左键：飞出中心 · 滚轮：切换主机 · Shift+拖动：移动位置";
    }

    private void SetStatusColor(string dotBrushKey, string ringBrushKey)
    {
        StatusDot.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, dotBrushKey);
        PulseRing.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, ringBrushKey);
    }

    private static string FormatIntegerPercent(double? value)
    {
        if (!value.HasValue || !double.IsFinite(value.Value))
        {
            return "--%";
        }

        int rounded = (int)Math.Clamp(Math.Round(value.Value), 0, 100);
        return $"{rounded}%";
    }

    private static string StripArrow(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return "--";
        }

        return raw.Trim().TrimStart('↑', '↓', ' ');
    }

    private void OnPillMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            _isDragging = true;
            _hasManualPosition = true;
            try
            {
                DragMove();
            }
            catch
            {
                // Ignore if mouse button already released.
            }
            finally
            {
                _isDragging = false;
            }
            e.Handled = true;
        }
    }

    private void OnPillMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_isDragging)
        {
            return;
        }

        _bridge.ToggleFlyoutCenter();
        e.Handled = true;
    }

    private void OnPillMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (_bridge.Hosts.Count <= 1)
        {
            return;
        }

        StepHost(e.Delta < 0 ? 1 : -1);
        e.Handled = true;
    }

    private void OnPillMouseEnter(object sender, MouseEventArgs e)
    {
        _isHovered = true;
        _carouselTimer.Stop();
        PillSurface.SetResourceReference(Border.BorderBrushProperty, "MintBrush");
    }

    private void OnPillMouseLeave(object sender, MouseEventArgs e)
    {
        _isHovered = false;
        PillSurface.SetResourceReference(Border.BorderBrushProperty, "BorderBrushStrong");
        if (_carouselEnabled)
        {
            _carouselTimer.Start();
        }
    }

    private void OnMenuToggleFlyout(object sender, RoutedEventArgs e) => _bridge.ToggleFlyoutCenter();

    private void OnMenuOpenWorkspace(object sender, RoutedEventArgs e) => _bridge.OpenWorkspace(_activeHost?.Id);

    private void OnMenuNextHost(object sender, RoutedEventArgs e) => StepHost(1);

    private void OnMenuToggleCarousel(object sender, RoutedEventArgs e) => SetCarouselEnabled(MenuAutoRotate.IsChecked);

    private void OnMenuSetInterval(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem item && int.TryParse(item.Tag?.ToString(), out int seconds))
        {
            SetCarouselIntervalSeconds(seconds);
            SetCarouselEnabled(true);
        }
    }

    private void OnMenuResetPosition(object sender, RoutedEventArgs e) => PositionNearTaskbar();

    private void OnMenuHideCompanion(object sender, RoutedEventArgs e) => _bridge.TaskbarCompanionEnabled = false;

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _carouselTimer.Stop();
        _carouselTimer.Tick -= OnCarouselTick;
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged -= OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
        if (_activeHost is not null)
        {
            _activeHost.PropertyChanged -= OnActiveHostPropertyChanged;
            _activeHost = null;
        }
    }
}
