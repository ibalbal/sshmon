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
/// Native-feeling Windows 11 taskbar companion pill (28-32px height).
/// Docks cleanly along the bottom taskbar with fixed tabular metric slots (zero width jitter),
/// direct click-vs-drag positioning with persistence, persisted auto-carousel (paused when hidden or hovered),
/// coalesced property updates, and multi-monitor display change clamping.
/// </summary>
public partial class TaskbarCompanionWindow : Window
{
    private const double DragThresholdDip = 4.0;

    private readonly IAppShellBridge _bridge;
    private readonly DispatcherTimer _carouselTimer;
    private IHostCardState? _activeHost;
    private int _hostIndex;
    private bool _carouselEnabled;
    private int _carouselIntervalSeconds;
    private int _lastAlertCount;
    private bool _isHovered;
    private bool _hasManualPosition;
    private bool _pointerDown;
    private bool _dragMoved;
    private bool _isDragging;
    private bool _updatePending;
    private Point _dragStartScreen;

    public TaskbarCompanionWindow(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _carouselEnabled = _bridge.CarouselEnabled;
        _carouselIntervalSeconds = Math.Clamp(_bridge.CarouselIntervalSeconds, 2, 60);

        InitializeComponent();

        _carouselTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromSeconds(_carouselIntervalSeconds)
        };
        _carouselTimer.Tick += OnCarouselTick;

        SourceInitialized += OnSourceInitialized;
        Loaded += OnLoaded;
        IsVisibleChanged += OnWindowIsVisibleChanged;
        SizeChanged += OnWindowSizeChanged;
        Closed += OnWindowClosed;

        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.Hosts.CollectionChanged += OnHostsCollectionChanged;
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

        SyncCarouselMenuChecks();
        SelectHostAtIndex(0);
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: true);
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        var settings = _bridge.GetSettingsSnapshot();
        if (settings.TaskbarCompanionLeft is double savedLeft && settings.TaskbarCompanionTop is double savedTop
            && double.IsFinite(savedLeft) && double.IsFinite(savedTop))
        {
            _hasManualPosition = true;
            Left = savedLeft;
            Top = savedTop;
            Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        }
        else
        {
            PositionNearTaskbar();
        }

        UpdateDisplay();
        UpdateCarouselTimerState();
    }

    private void OnWindowIsVisibleChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        UpdateCarouselTimerState();
        if (IsVisible)
        {
            ScheduleDisplayUpdate();
        }
        else
        {
            PulseRing.BeginAnimation(OpacityProperty, null);
        }
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!IsLoaded)
        {
            return;
        }

        if (_hasManualPosition)
        {
            Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        }
        else if (Math.Abs(e.NewSize.Width - e.PreviousSize.Width) > 0.5)
        {
            PositionNearTaskbar();
        }
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (_hasManualPosition)
            {
                Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
            }
            else
            {
                PositionNearTaskbar();
            }
        });
    }

    public void PositionNearTaskbar()
    {
        _hasManualPosition = false;
        var workArea = SystemParameters.WorkArea;
        double w = ActualWidth > 0 ? ActualWidth : MinWidth;
        double h = ActualHeight > 0 ? ActualHeight : Height;

        // Dock cleanly in the bottom-right corner ABOVE the Windows taskbar so it never covers taskbar icons.
        Left = Math.Max(workArea.Left + 12, workArea.Right - w - 16);
        Top = Math.Max(workArea.Top + 12, workArea.Bottom - h - 12);
    }

    public void SetCarouselIntervalSeconds(int seconds)
    {
        int clamped = Math.Clamp(seconds, 2, 60);
        _carouselIntervalSeconds = clamped;
        _carouselTimer.Interval = TimeSpan.FromSeconds(clamped);
        SyncCarouselMenuChecks();
    }

    public void SetCarouselEnabled(bool enabled)
    {
        _carouselEnabled = enabled;
        SyncCarouselMenuChecks();
        UpdateCarouselTimerState();
    }

    private void SyncCarouselMenuChecks()
    {
        MenuAutoRotate.IsChecked = _carouselEnabled;
        MenuInterval3.IsChecked = _carouselIntervalSeconds == 3;
        MenuInterval5.IsChecked = _carouselIntervalSeconds == 5;
        MenuInterval10.IsChecked = _carouselIntervalSeconds == 10;
        MenuInterval15.IsChecked = _carouselIntervalSeconds == 15;
        MenuInterval30.IsChecked = _carouselIntervalSeconds == 30;
        MenuInterval60.IsChecked = _carouselIntervalSeconds == 60;
    }

    private void UpdateCarouselTimerState()
    {
        if (_carouselEnabled && !_isHovered && IsVisible && IsLoaded)
        {
            if (!_carouselTimer.IsEnabled)
            {
                _carouselTimer.Start();
            }
        }
        else if (_carouselTimer.IsEnabled)
        {
            _carouselTimer.Stop();
        }
    }

    private void TriggerOneShotAlertHighlight()
    {
        if (!IsVisible || Win32WindowInterop.IsReducedMotionEnabled())
        {
            return;
        }

        PulseRing.BeginAnimation(OpacityProperty, null);
        var anim = new DoubleAnimation
        {
            From = 0.25,
            To = 0.95,
            Duration = TimeSpan.FromMilliseconds(380),
            AutoReverse = true,
            RepeatBehavior = new RepeatBehavior(1)
        };
        anim.Completed += (_, _) =>
        {
            PulseRing.BeginAnimation(OpacityProperty, null);
            PulseRing.Opacity = 0.55;
        };
        PulseRing.BeginAnimation(OpacityProperty, anim);
    }

    private void OnCarouselTick(object? sender, EventArgs e)
    {
        if (!_carouselEnabled || _isHovered || !IsVisible || _bridge.Hosts.Count <= 1)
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
            ScheduleDisplayUpdate();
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

        ScheduleDisplayUpdate();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(IAppShellBridge.CarouselEnabled))
        {
            Dispatcher.BeginInvoke(() => SetCarouselEnabled(_bridge.CarouselEnabled));
            return;
        }

        if (e.PropertyName == nameof(IAppShellBridge.CarouselIntervalSeconds))
        {
            Dispatcher.BeginInvoke(() => SetCarouselIntervalSeconds(_bridge.CarouselIntervalSeconds));
            return;
        }

        if (e.PropertyName is nameof(IAppShellBridge.AlertCount)
            or nameof(IAppShellBridge.OnlineCount)
            or nameof(IAppShellBridge.AlertRules)
            or nameof(IAppShellBridge.IsDarkTheme)
            or "")
        {
            ScheduleDisplayUpdate();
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
                ScheduleDisplayUpdate();
            }
        });
    }

    private void OnActiveHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!IsVisible)
        {
            return;
        }

        ScheduleDisplayUpdate();
    }

    private void ScheduleDisplayUpdate()
    {
        if (_updatePending)
        {
            return;
        }

        _updatePending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _updatePending = false;
            UpdateDisplay();
        }, DispatcherPriority.Background);
    }

    private void UpdateDisplay()
    {
        int alertCount = _bridge.AlertCount;
        bool alertIncreased = alertCount > _lastAlertCount;
        _lastAlertCount = alertCount;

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
            SetStatusColor("TextMutedBrush", "HoverBrush", ringOpacity: 0.0);
            CpuValueText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            MemValueText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            PillSurface.ToolTip = "SSH Mon · 暂无监控主机（左键打开飞出中心 · 拖动可调整位置）";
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
            SetStatusColor("CoralBrush", "CoralSoftBrush", ringOpacity: 0.72);
        }
        else if (_activeHost.HasAlert || _activeHost.IsConnecting)
        {
            SetStatusColor("CopperBrush", "CopperSoftBrush", ringOpacity: 0.65);
        }
        else if (_activeHost.IsOnline)
        {
            SetStatusColor("MintBrush", "MintSoftBrush", ringOpacity: 0.45);
        }
        else
        {
            SetStatusColor("TextMutedBrush", "HoverBrush", ringOpacity: 0.0);
        }

        if (alertIncreased)
        {
            TriggerOneShotAlertHighlight();
        }

        CpuValueText.SetResourceReference(TextBlock.ForegroundProperty,
            _activeHost.CpuPercent >= _bridge.AlertRules.CpuThreshold ? "CopperBrush" : "TextPrimaryBrush");
        MemValueText.SetResourceReference(TextBlock.ForegroundProperty,
            _activeHost.MemoryPercent >= _bridge.AlertRules.MemoryThreshold ? "CopperBrush" : "TextPrimaryBrush");

        string statusHint = _activeHost.HostKeyChanged
            ? "主机指纹变更"
            : _activeHost.HasAlert
                ? $"告警：{_activeHost.AlertMessage}"
                : (_activeHost.IsOnline ? $"在线 · {_activeHost.RttText}" : "未连接");
        PillSurface.ToolTip = $"{_activeHost.DisplayName} ({statusHint})\n左键：飞出中心 · 拖动：移动位置 · 滚轮：切换主机 · 右键：更多设置";
    }

    private void SetStatusColor(string dotBrushKey, string ringBrushKey, double ringOpacity)
    {
        StatusDot.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, dotBrushKey);
        PulseRing.SetResourceReference(System.Windows.Shapes.Shape.FillProperty, ringBrushKey);
        PulseRing.Opacity = ringOpacity;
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

    private void ExecuteDragMoveAndPersist()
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
            _pointerDown = false;
        }

        Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        if (double.IsFinite(Left) && double.IsFinite(Top))
        {
            _bridge.SaveTaskbarCompanionPosition(Left, Top);
        }
    }

    private void OnPillMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            _dragMoved = true;
            ExecuteDragMoveAndPersist();
            e.Handled = true;
            return;
        }

        _pointerDown = true;
        _dragMoved = false;
        _dragStartScreen = PointToScreen(e.GetPosition(this));
        PillSurface.CaptureMouse();
        e.Handled = true;
    }

    private void OnPillMouseMove(object sender, MouseEventArgs e)
    {
        if (!_pointerDown || _isDragging || e.LeftButton != MouseButtonState.Pressed)
        {
            return;
        }

        Point currentScreen = PointToScreen(e.GetPosition(this));
        var dpi = VisualTreeHelper.GetDpi(this);
        double scaleX = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        double scaleY = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;
        double dx = (currentScreen.X - _dragStartScreen.X) / scaleX;
        double dy = (currentScreen.Y - _dragStartScreen.Y) / scaleY;

        if (Math.Abs(dx) > DragThresholdDip || Math.Abs(dy) > DragThresholdDip)
        {
            _dragMoved = true;
            if (PillSurface.IsMouseCaptured)
            {
                PillSurface.ReleaseMouseCapture();
            }

            ExecuteDragMoveAndPersist();
        }
    }

    private void OnPillMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        bool wasClick = _pointerDown && !_dragMoved && !_isDragging;
        _pointerDown = false;
        _dragMoved = false;

        if (PillSurface.IsMouseCaptured)
        {
            PillSurface.ReleaseMouseCapture();
        }

        if (wasClick)
        {
            _bridge.ToggleFlyoutCenter();
            e.Handled = true;
        }
    }

    private void OnPillLostMouseCapture(object sender, MouseEventArgs e)
    {
        if (!_isDragging)
        {
            _pointerDown = false;
            _dragMoved = false;
        }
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
        UpdateCarouselTimerState();
        PillSurface.SetResourceReference(Border.BorderBrushProperty, "MintBrush");
    }

    private void OnPillMouseLeave(object sender, MouseEventArgs e)
    {
        _isHovered = false;
        PillSurface.SetResourceReference(Border.BorderBrushProperty, "BorderBrushStrong");
        UpdateCarouselTimerState();
    }

    private void OnMenuToggleFlyout(object sender, RoutedEventArgs e) => _bridge.ToggleFlyoutCenter();

    private void OnMenuOpenWorkspace(object sender, RoutedEventArgs e) => _bridge.OpenWorkspace(_activeHost?.Id);

    private void OnMenuNextHost(object sender, RoutedEventArgs e) => StepHost(1);

    private void OnMenuToggleCarousel(object sender, RoutedEventArgs e)
    {
        bool enabled = MenuAutoRotate.IsChecked;
        _bridge.CarouselEnabled = enabled;
        SetCarouselEnabled(enabled);
    }

    private void OnMenuSetInterval(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem item && int.TryParse(item.Tag?.ToString(), out int seconds))
        {
            _bridge.CarouselIntervalSeconds = seconds;
            _bridge.CarouselEnabled = true;
            SetCarouselIntervalSeconds(seconds);
            SetCarouselEnabled(true);
        }
    }

    private void OnMenuResetPosition(object sender, RoutedEventArgs e)
    {
        _bridge.SaveTaskbarCompanionPosition(null, null);
        PositionNearTaskbar();
    }

    private void OnMenuHideCompanion(object sender, RoutedEventArgs e) => _bridge.TaskbarCompanionEnabled = false;

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        PulseRing.BeginAnimation(OpacityProperty, null);
        _carouselTimer.Stop();
        _carouselTimer.Tick -= OnCarouselTick;
        IsVisibleChanged -= OnWindowIsVisibleChanged;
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
