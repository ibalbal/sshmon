using System;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Media3D;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.Core.Persistence;

namespace SSHMon.App.Windows;

/// <summary>
/// Standalone floating precision instrument widget for a single monitored host.
/// Supports unclipped drop shadows (12px root margin), toggle between 258px Instrument Card
/// and 236x34px Micro Pill, star-column proportional progress bars, safe drag &amp; persistence,
/// coalesced telemetry updates, topmost pin, opacity cycling, and Win32 WS_EX_TRANSPARENT click-through.
/// </summary>
public partial class DetachedWidgetWindow : Window
{
    private const double ShadowPadTotal = 24.0; // 12px margin on each side
    private const double CardOuterWidth = 258.0 + ShadowPadTotal;
    private const double MicroOuterWidth = 236.0 + ShadowPadTotal;
    private const double MicroOuterHeight = 34.0 + ShadowPadTotal;

    private static readonly double[] OpacitySteps = [1.0, 0.90, 0.80, 0.70];

    private readonly IAppShellBridge _bridge;
    private readonly IHostCardState _host;
    private int _opacityStepIndex;
    private bool _isMicroMode;
    private bool _isClickThrough;
    private bool _telemetryUpdatePending;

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
        SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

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
        SyncOpacityStepFromCurrentOpacity();
        if (double.IsNaN(Left) || double.IsNaN(Top) || (Left == 0 && Top == 0))
        {
            ResetPosition(0);
        }
        else
        {
            Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        }

        UpdateOuterBorders();
        UpdateStatusHintText();
        BtnTopmost.SetResourceReference(Control.ForegroundProperty, Topmost ? "MintBrush" : "TextMutedBrush");
    }

    private void OnDisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(() => Win32WindowInterop.EnsureWindowOnVisibleScreen(this));
    }

    public void ResetPosition(int cascadeIndex = 0)
    {
        var workArea = SystemParameters.WorkArea;
        double offset = (cascadeIndex % 6) * 28;
        Left = Math.Max(workArea.Left + 12, workArea.Right - Width - 24 - offset);
        Top = Math.Max(workArea.Top + 12, workArea.Top + 36 + offset);
    }

    public void SetClickThrough(bool enabled)
    {
        _isClickThrough = enabled;
        Win32WindowInterop.SetClickThrough(this, enabled);
        ClickThroughBadge.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
        BtnClickThrough.SetResourceReference(Control.ForegroundProperty, enabled ? "BlueBrush" : "TextSecondaryBrush");

        if (enabled && Opacity > 0.92)
        {
            Opacity = 0.88;
        }
        else if (!enabled)
        {
            Opacity = OpacitySteps[_opacityStepIndex];
        }

        UpdateOuterBorders();
        UpdateStatusHintText();
    }

    private void ApplyModeLayout()
    {
        if (_isMicroMode)
        {
            CardRoot.Visibility = Visibility.Collapsed;
            MicroRoot.Visibility = Visibility.Visible;
            Width = MicroOuterWidth;
            Height = MicroOuterHeight;
            SizeToContent = SizeToContent.Manual;
        }
        else
        {
            MicroRoot.Visibility = Visibility.Collapsed;
            CardRoot.Visibility = Visibility.Visible;
            Width = CardOuterWidth;
            ClearValue(HeightProperty);
            SizeToContent = SizeToContent.Height;
        }
    }

    private void SyncOpacityStepFromCurrentOpacity()
    {
        double current = double.IsFinite(Opacity) ? Opacity : 1.0;
        int bestIndex = 0;
        double bestDelta = double.MaxValue;
        for (int i = 0; i < OpacitySteps.Length; i++)
        {
            double delta = Math.Abs(OpacitySteps[i] - current);
            if (delta < bestDelta)
            {
                bestDelta = delta;
                bestIndex = i;
            }
        }

        _opacityStepIndex = bestIndex;
    }

    private void PersistPlacement()
    {
        if (!IsLoaded || _bridge.IsDemoMode)
        {
            return;
        }

        double savedOpacity = _isClickThrough ? OpacitySteps[_opacityStepIndex] : Opacity;
        _bridge.SaveDetachedWidgetPlacement(HostId, new DetachedWidgetPlacement
        {
            Left = double.IsFinite(Left) ? Left : null,
            Top = double.IsFinite(Top) ? Top : null,
            IsMicroMode = _isMicroMode,
            Opacity = double.IsFinite(savedOpacity) ? savedOpacity : 0.96,
            Topmost = Topmost
        });
    }

    private void OnHostPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        ScheduleTelemetryUpdate();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(IAppShellBridge.ClickThroughEnabled))
        {
            Dispatcher.BeginInvoke(() => SetClickThrough(_bridge.ClickThroughEnabled));
        }
        else if (e.PropertyName is nameof(IAppShellBridge.AlertRules) or nameof(IAppShellBridge.IsDarkTheme))
        {
            ScheduleTelemetryUpdate();
        }
    }

    private void ScheduleTelemetryUpdate()
    {
        if (_telemetryUpdatePending)
        {
            return;
        }

        _telemetryUpdatePending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _telemetryUpdatePending = false;
            UpdateTelemetry();
        }, DispatcherPriority.Background);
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
        CardRttText.SetResourceReference(TextBlock.ForegroundProperty, _host.RttTone switch
        {
            "mint" => "MintBrush",
            "copper" => "CopperBrush",
            "coral" => "CoralBrush",
            _ => "TextMutedBrush"
        });

        // CPU / MEM / DISK values & star-column proportional progress bars
        CardCpuText.Text = FormatPercent(_host.CpuPercent, _host.CpuText);
        CardMemText.Text = FormatPercent(_host.MemoryPercent, _host.MemoryText);
        CardDiskText.Text = FormatPercent(_host.DiskPercent, _host.DiskText);

        SetProgressBarRatio(CardCpuFillCol, CardCpuRemCol, _host.CpuPercent);
        SetProgressBarRatio(CardMemFillCol, CardMemRemCol, _host.MemoryPercent);
        SetProgressBarRatio(CardDiskFillCol, CardDiskRemCol, _host.DiskPercent);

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

        // Network & Temperature ("--" when temperature is unavailable)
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
            CardTempText.Text = "--";
            CardTempText.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        }

        // LoadText already carries the "Load " prefix (avoid duplicate "Load Load")
        CardLoadText.Text = FormatLoadText(_host.LoadText);

        // Alert banner
        if (_host.HasAlert && !string.IsNullOrWhiteSpace(_host.AlertMessage))
        {
            CardAlertBanner.Visibility = Visibility.Visible;
            CardAlertText.Text = _host.AlertMessage;
        }
        else
        {
            CardAlertBanner.Visibility = Visibility.Collapsed;
        }

        UpdateOuterBorders();

        // 60s Sparkline
        CpuSparkline.PrimaryValues = _host.CpuHistory60s;
        CpuSparkline.InvalidateVisual();

        // Topmost visual cue
        BtnTopmost.SetResourceReference(Control.ForegroundProperty, Topmost ? "MintBrush" : "TextMutedBrush");
    }

    private void UpdateOuterBorders()
    {
        string borderKey = _isClickThrough
            ? "BlueBrush"
            : _host.HostKeyChanged
                ? "CoralBrush"
                : _host.HasAlert
                    ? "CopperBrush"
                    : "BorderBrushStrong";

        CardRoot.SetResourceReference(Border.BorderBrushProperty, borderKey);
        MicroRoot.SetResourceReference(Border.BorderBrushProperty, borderKey);
    }

    private void UpdateStatusHintText()
    {
        int pct = (int)Math.Round((double.IsFinite(Opacity) ? Opacity : 1.0) * 100);
        if (_isClickThrough)
        {
            OpacityHintText.Text = $"穿透 · {pct}% (托盘恢复)";
            OpacityHintText.SetResourceReference(TextBlock.ForegroundProperty, "BlueBrush");
        }
        else
        {
            OpacityHintText.Text = $"{pct}%";
            OpacityHintText.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        }
    }

    private static void SetProgressBarRatio(ColumnDefinition fillCol, ColumnDefinition remCol, double? percent)
    {
        double pct = percent.HasValue && double.IsFinite(percent.Value)
            ? Math.Clamp(percent.Value, 0.0, 100.0)
            : 0.0;
        fillCol.Width = new GridLength(pct, GridUnitType.Star);
        remCol.Width = new GridLength(Math.Max(0.0, 100.0 - pct), GridUnitType.Star);
    }

    private static string FormatLoadText(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return string.Empty;
        }

        string trimmed = raw.Trim();
        return trimmed.StartsWith("Load", StringComparison.OrdinalIgnoreCase)
            ? trimmed
            : $"Load {trimmed}";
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

        Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        PersistPlacement();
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

    private void OnToggleModeClick(object sender, RoutedEventArgs e)
    {
        IsMicroMode = !IsMicroMode;
        Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
        PersistPlacement();
    }

    private void OnToggleTopmostClick(object sender, RoutedEventArgs e)
    {
        Topmost = !Topmost;
        BtnTopmost.SetResourceReference(Control.ForegroundProperty, Topmost ? "MintBrush" : "TextMutedBrush");
        PersistPlacement();
    }

    private void OnCycleOpacityClick(object sender, RoutedEventArgs e)
    {
        _opacityStepIndex = (_opacityStepIndex + 1) % OpacitySteps.Length;
        double val = OpacitySteps[_opacityStepIndex];
        Opacity = val;
        UpdateStatusHintText();
        PersistPlacement();
    }

    private void OnToggleClickThroughClick(object sender, RoutedEventArgs e)
    {
        SetClickThrough(!_isClickThrough);
        PersistPlacement();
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
        SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
    }
}
