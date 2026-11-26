using System;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Shapes;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Windows;

/// <summary>
/// Standalone floating precision instrument widget for a single monitored host.
/// Supports instant toggle between 258px Instrument Card (3 resource gauges + net/temp/alert + 60s SparklineChart)
/// and 220x34px Micro Pill, frameless drag, topmost pin, opacity cycling, and Win32 WS_EX_TRANSPARENT click-through.
/// </summary>
public partial class DetachedWidgetWindow : Window
{
    private static readonly double[] OpacitySteps = [1.0, 0.90, 0.80, 0.70];

    private readonly IAppShellBridge _bridge;
    private readonly IHostCardState _host;
    private int _opacityStepIndex;
    private bool _isMicroMode;
    private bool _isClickThrough;

    public Guid HostId => _host.Id;

    public bool IsMicroMode
    {
        get => _isMicroMode;
        set
        {
            if (_isMicroMode == value) return;
            _isMicroMode = value;
            ApplyModeLayout();
        }
    }

    public bool IsClickThrough => _isClickThrough;

    public DetachedWidgetWindow(IAppShellBridge bridge, IHostCardState host)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _host = host ?? throw new ArgumentNullException(nameof(host));
        InitializeComponent();

        SourceInitialized += OnSourceInitialized;
        Loaded += OnLoaded;
        Closed += OnWindowClosed;

        _host.PropertyChanged += OnHostPropertyChanged;
        _bridge.PropertyChanged += OnBridgePropertyChanged;

        UpdateTelemetry();
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        Win32WindowInterop.SetFloatingToolWindow(this, noActivate: false);
        if (_bridge.ClickThroughEnabled)
        {
            SetClickThrough(true);
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (double.IsNaN(Left) || double.IsNaN(Top) || (Left == 0 && Top == 0))
        {
            ResetPosition(0);
        }
    }

    public void ResetPosition(int cascadeIndex = 0)
    {
        var workArea = SystemParameters.WorkArea;
        double offset = (cascadeIndex % 6) * 28;
        Left = Math.Max(workArea.Left + 24, workArea.Right - Width - 36 - offset);
        Top = Math.Max(workArea.Top + 24, workArea.Top + 48 + offset);
    }

    public void SetClickThrough(bool enabled)
    {
        _isClickThrough = enabled;
        Win32WindowInterop.SetClickThrough(this, enabled);
        ClickThroughBadge.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
        BtnClickThrough.SetResourceReference(Control.ForegroundProperty, enabled ? "MintBrush" : "TextSecondaryBrush");
        if (enabled && Opacity > 0.92)
        {
            Opacity = 0.88;
        }
        else if (!enabled)
        {
            Opacity = OpacitySteps[_opacityStepIndex];
        }
    }

    private void ApplyModeLayout()
    {
        if (_isMicroMode)
        {
            CardRoot.Visibility = Visibility.Collapsed;
            MicroRoot.Visibility = Visibility.Visible;
            Width = 220;
            Height = 34;
            SizeToContent = SizeToContent.Manual;
        }
        else
        {
            MicroRoot.Visibility = Visibility.Collapsed;
            CardRoot.Visibility = Visibility.Visible;
            Width = 258;
            SizeToContent = SizeToContent.Height;
        }
    }

    private void OnHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(UpdateTelemetry);
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(IAppShellBridge.ClickThroughEnabled))
        {
            Dispatcher.BeginInvoke(() => SetClickThrough(_bridge.ClickThroughEnabled));
        }
    }

    private void UpdateTelemetry()
    {
        string statusBrush = _host.HostKeyChanged ? "CoralBrush"
            : _host.HasAlert || _host.IsConnecting ? "CopperBrush"
            : _host.IsOnline ? "MintBrush" : "TextMutedBrush";

        CardStatusDot.SetResourceReference(Shape.FillProperty, statusBrush);
        MicroStatusDot.SetResourceReference(Shape.FillProperty, statusBrush);

        CardHostName.Text = _host.DisplayName;
        MicroHostName.Text = _host.DisplayName;
        CardRttText.Text = _host.RttText ?? string.Empty;

        // CPU / MEM / DISK values & progress bars (card bar track inner width is ~60px)
        const double maxBarWidth = 60.0;
        CardCpuText.Text = FormatPercent(_host.CpuPercent, _host.CpuText);
        CardMemText.Text = FormatPercent(_host.MemoryPercent, _host.MemoryText);
        CardDiskText.Text = FormatPercent(_host.DiskPercent, _host.DiskText);

        CardCpuBar.Width = ComputeBarWidth(_host.CpuPercent, maxBarWidth);
        CardMemBar.Width = ComputeBarWidth(_host.MemoryPercent, maxBarWidth);
        CardDiskBar.Width = ComputeBarWidth(_host.DiskPercent, maxBarWidth);

        string cpuColor = _host.CpuPercent >= _bridge.AlertRules.CpuThreshold ? "CopperBrush" : "MintBrush";
        string memColor = _host.MemoryPercent >= _bridge.AlertRules.MemoryThreshold ? "CopperBrush" : "BlueBrush";
        string diskColor = _host.DiskPercent >= _bridge.AlertRules.DiskThreshold ? "CoralBrush" : "CopperBrush";

        CardCpuText.SetResourceReference(TextBlock.ForegroundProperty, cpuColor);
        CardCpuBar.SetResourceReference(Border.BackgroundProperty, cpuColor);
        CardMemText.SetResourceReference(TextBlock.ForegroundProperty, memColor);
        CardMemBar.SetResourceReference(Border.BackgroundProperty, memColor);
        CardDiskText.SetResourceReference(TextBlock.ForegroundProperty, diskColor);
        CardDiskBar.SetResourceReference(Border.BackgroundProperty, diskColor);

        // Micro pill telemetry
        MicroCpuText.Text = $"C {FormatIntegerPercent(_host.CpuPercent)}";
        MicroMemText.Text = $"M {FormatIntegerPercent(_host.MemoryPercent)}";

        // Network & Temperature
        CardNetUp.Text = $"↑ {StripArrow(_host.NetworkUpText)}";
        CardNetDown.Text = $"↓ {StripArrow(_host.NetworkDownText)}";

        if (_host.TemperatureCelsius.HasValue && double.IsFinite(_host.TemperatureCelsius.Value))
        {
            CardTempText.Text = $"{_host.TemperatureCelsius.Value:F0}°C";
            CardTempText.SetResourceReference(TextBlock.ForegroundProperty,
                _host.TemperatureCelsius.Value >= 80 ? "CopperBrush" : "TextSecondaryBrush");
        }
        else
        {
            CardTempText.Text = _host.IsOnline ? "正常" : "离线";
            CardTempText.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        }

        CardLoadText.Text = string.IsNullOrWhiteSpace(_host.LoadText) ? "" : $"Load {_host.LoadText}";

        // Alert banner
        if (_host.HasAlert && !string.IsNullOrWhiteSpace(_host.AlertMessage))
        {
            CardAlertBanner.Visibility = Visibility.Visible;
            CardAlertText.Text = $"⚠ {_host.AlertMessage}";
            CardRoot.SetResourceReference(Border.BorderBrushProperty, "CopperBrush");
        }
        else
        {
            CardAlertBanner.Visibility = Visibility.Collapsed;
            CardRoot.SetResourceReference(Border.BorderBrushProperty, "BorderBrushStrong");
        }

        // 60s Sparkline
        CpuSparkline.PrimaryValues = _host.CpuHistory60s;
        CpuSparkline.InvalidateVisual();

        // Topmost visual cue
        BtnTopmost.SetResourceReference(Control.ForegroundProperty, Topmost ? "MintBrush" : "TextMutedBrush");
    }

    private static double ComputeBarWidth(double? pct, double maxWidth)
    {
        if (!pct.HasValue || !double.IsFinite(pct.Value)) return 0;
        return Math.Clamp(pct.Value, 0, 100) / 100.0 * maxWidth;
    }

    private static string FormatPercent(double? pct, string? fallback)
    {
        if (pct.HasValue && double.IsFinite(pct.Value))
        {
            return $"{Math.Clamp(Math.Round(pct.Value), 0, 100):F0}%";
        }

        return string.IsNullOrWhiteSpace(fallback) ? "--%" : fallback;
    }

    private static string FormatIntegerPercent(double? pct)
    {
        if (!pct.HasValue || !double.IsFinite(pct.Value)) return "--%";
        return $"{(int)Math.Clamp(Math.Round(pct.Value), 0, 100)}%";
    }

    private static string StripArrow(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "--";
        return raw.Trim().TrimStart('↑', '↓', ' ');
    }

    private void OnDragSurfaceMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (_isClickThrough) return;
        if (e.OriginalSource is DependencyObject dep && IsInsideButton(dep))
        {
            return;
        }

        try
        {
            DragMove();
        }
        catch
        {
            // Ignore drag cancellation.
        }
    }

    private static bool IsInsideButton(DependencyObject source)
    {
        DependencyObject? current = source;
        while (current is not null)
        {
            if (current is Button)
            {
                return true;
            }
            current = System.Windows.Media.VisualTreeHelper.GetParent(current);
        }
        return false;
    }

    private void OnToggleModeClick(object sender, RoutedEventArgs e)
    {
        IsMicroMode = !IsMicroMode;
    }

    private void OnToggleTopmostClick(object sender, RoutedEventArgs e)
    {
        Topmost = !Topmost;
        BtnTopmost.SetResourceReference(Control.ForegroundProperty, Topmost ? "MintBrush" : "TextMutedBrush");
    }

    private void OnCycleOpacityClick(object sender, RoutedEventArgs e)
    {
        _opacityStepIndex = (_opacityStepIndex + 1) % OpacitySteps.Length;
        double val = OpacitySteps[_opacityStepIndex];
        Opacity = val;
        OpacityHintText.Text = $"{(int)Math.Round(val * 100)}%";
    }

    private void OnToggleClickThroughClick(object sender, RoutedEventArgs e)
    {
        SetClickThrough(!_isClickThrough);
    }

    private void OnOpenTerminalClick(object sender, RoutedEventArgs e)
    {
        _bridge.OpenWorkspace(_host.Id, openSftp: false);
    }

    private void OnOpenSftpClick(object sender, RoutedEventArgs e)
    {
        _bridge.OpenWorkspace(_host.Id, openSftp: true);
    }

    private void OnCloseWidgetClick(object sender, RoutedEventArgs e)
    {
        Close();
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _host.PropertyChanged -= OnHostPropertyChanged;
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
    }
}
