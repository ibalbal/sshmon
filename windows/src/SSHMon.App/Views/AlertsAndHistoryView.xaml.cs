using System;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Threading;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;

namespace SSHMon.App.Views;

/// <summary>
/// Alerts &amp; History administration view with 3 visual 5%-hysteresis threshold cards,
/// decoupled master/toast toggles, debounced slider persistence, SQLite WAL storage card
/// with Explorer error feedback, data-bound event timeline, and reload-safe subscriptions.
/// </summary>
public partial class AlertsAndHistoryView : UserControl
{
    private const string DefaultHistoryPathFallback = @"%APPDATA%\SSHMon\history.sqlite";

    private readonly DispatcherTimer _sliderSaveTimer;
    private IAppShellBridge? _bridge;
    private bool _suppressSync;
    private bool _isDraggingSlider;
    private bool _hasPendingThresholdSave;

    public AlertsAndHistoryView()
    {
        _sliderSaveTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(250)
        };
        _sliderSaveTimer.Tick += OnSliderSaveTimerTick;

        _suppressSync = true;
        try
        {
            InitializeComponent();
        }
        finally
        {
            _suppressSync = false;
        }

        ThresholdCardsGrid.AddHandler(Thumb.DragStartedEvent, new DragStartedEventHandler(OnThresholdSliderDragStarted));
        ThresholdCardsGrid.AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler(OnThresholdSliderDragCompleted));

        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public AlertsAndHistoryView(IAppShellBridge bridge) : this()
    {
        AttachBridge(bridge);
    }

    public void AttachBridge(IAppShellBridge bridge)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.AlertEvents.CollectionChanged -= OnAlertEventsChanged;
        }

        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _bridge.PropertyChanged += OnBridgePropertyChanged;
        _bridge.AlertEvents.CollectionChanged += OnAlertEventsChanged;
        AlertTimelineList.ItemsSource = _bridge.AlertEvents;

        SyncRulesFromBridge();
        SyncStorageInfo();
        UpdateTimelineSummary();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(IAppShellBridge.AlertRules)
            or nameof(IAppShellBridge.HistoryDatabasePath)
            or nameof(IAppShellBridge.HistoryStatusSummary)
            or "")
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (e.PropertyName is nameof(IAppShellBridge.AlertRules) or "")
                {
                    SyncRulesFromBridge();
                }

                if (e.PropertyName is nameof(IAppShellBridge.HistoryDatabasePath)
                    or nameof(IAppShellBridge.HistoryStatusSummary)
                    or "")
                {
                    SyncStorageInfo();
                }
            });
        }
    }

    private void OnAlertEventsChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(UpdateTimelineSummary);
    }

    private void SyncRulesFromBridge()
    {
        if (_bridge is null) return;
        var rules = _bridge.AlertRules;

        _suppressSync = true;
        try
        {
            MasterAlertToggle.IsChecked = rules.Enabled;
            ToastEnabledToggle.IsChecked = rules.ToastNotificationsEnabled;
            ThresholdCardsGrid.Opacity = rules.Enabled ? 1.0 : 0.55;

            CpuAlertToggle.IsChecked = rules.CpuEnabled;
            MemAlertToggle.IsChecked = rules.MemoryEnabled;
            DiskAlertToggle.IsChecked = rules.DiskEnabled;

            if (!_isDraggingSlider && !_hasPendingThresholdSave)
            {
                CpuSlider.Value = Math.Clamp(Math.Round(rules.CpuThreshold), 20, 100);
                MemSlider.Value = Math.Clamp(Math.Round(rules.MemoryThreshold), 20, 100);
                DiskSlider.Value = Math.Clamp(Math.Round(rules.DiskThreshold), 20, 100);

                UpdateBandVisual(CpuSlider.Value, CpuThresholdText, CpuRecoveryText, CpuNormalCol, CpuHysteresisCol, CpuAlertCol);
                UpdateBandVisual(MemSlider.Value, MemThresholdText, MemRecoveryText, MemNormalCol, MemHysteresisCol, MemAlertCol);
                UpdateBandVisual(DiskSlider.Value, DiskThresholdText, DiskRecoveryText, DiskNormalCol, DiskHysteresisCol, DiskAlertCol);
            }

            ConsecutiveSamplesText.Text = $"{rules.ConsecutiveSamples} 次";
            int cooldownMin = Math.Max(1, (int)Math.Round(rules.CooldownSeconds / 60.0));
            CooldownMinutesText.Text = $"{cooldownMin} 分钟";
        }
        finally
        {
            _suppressSync = false;
        }
    }

    private void SyncStorageInfo()
    {
        if (_bridge is null) return;
        HistorySummaryText.Text = string.IsNullOrWhiteSpace(_bridge.HistoryStatusSummary)
            ? "SQLite WAL 本地时序存储就绪"
            : _bridge.HistoryStatusSummary;
        HistoryPathText.Text = string.IsNullOrWhiteSpace(_bridge.HistoryDatabasePath)
            ? DefaultHistoryPathFallback
            : _bridge.HistoryDatabasePath;
    }

    private static void UpdateBandVisual(
        double threshold,
        TextBlock thresholdLabel,
        TextBlock recoveryLabel,
        ColumnDefinition normalCol,
        ColumnDefinition hysteresisCol,
        ColumnDefinition alertCol)
    {
        int t = (int)Math.Clamp(Math.Round(threshold), 20, 100);
        int recovery = Math.Max(0, t - 5);
        int hysteresisWidth = t - recovery;
        int alertWidth = Math.Max(0, 100 - t);

        thresholdLabel.Text = $"{t}%";
        recoveryLabel.Text = $"恢复 ≤ {recovery}%";

        normalCol.Width = new GridLength(Math.Max(0.1, recovery), GridUnitType.Star);
        hysteresisCol.Width = new GridLength(Math.Max(0.1, hysteresisWidth), GridUnitType.Star);
        alertCol.Width = new GridLength(Math.Max(0.01, alertWidth), GridUnitType.Star);
    }

    private void UpdateTimelineSummary()
    {
        if (_bridge is null) return;

        var events = _bridge.AlertEvents;
        TimelineTotalText.Text = $"共 {events.Count} 条记录";

        int activeCount = events.Count(e => !e.IsResolved);
        if (activeCount > 0)
        {
            TimelineActivePill.Visibility = Visibility.Visible;
            TimelineActiveText.Text = $"{activeCount} 持续中";
        }
        else
        {
            TimelineActivePill.Visibility = Visibility.Collapsed;
        }

        TimelineEmptyState.Visibility = events.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ApplyAlertRulesUpdate(Func<AlertRulesConfig, AlertRulesConfig> updater)
    {
        if (_bridge is null) return;
        var next = updater(_bridge.AlertRules).Sanitize();
        _bridge.ReplaceAlertRules(next);
    }

    private void OnMasterAlertToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressSync || _bridge is null) return;
        bool enabled = MasterAlertToggle.IsChecked == true;
        ThresholdCardsGrid.Opacity = enabled ? 1.0 : 0.55;
        ApplyAlertRulesUpdate(r => r with { Enabled = enabled });
    }

    private void OnToastToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressSync || _bridge is null) return;
        bool toastEnabled = ToastEnabledToggle.IsChecked == true;
        ApplyAlertRulesUpdate(r => r with { ToastNotificationsEnabled = toastEnabled });
    }

    private void OnThresholdToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressSync || _bridge is null) return;
        bool cpu = CpuAlertToggle.IsChecked == true;
        bool mem = MemAlertToggle.IsChecked == true;
        bool disk = DiskAlertToggle.IsChecked == true;
        ApplyAlertRulesUpdate(r => r with
        {
            CpuEnabled = cpu,
            MemoryEnabled = mem,
            DiskEnabled = disk
        });
    }

    private void OnThresholdSliderDragStarted(object sender, DragStartedEventArgs e)
    {
        _isDraggingSlider = true;
        _sliderSaveTimer.Stop();
    }

    private void OnThresholdSliderDragCompleted(object sender, DragCompletedEventArgs e)
    {
        _isDraggingSlider = false;
        if (_hasPendingThresholdSave)
        {
            FlushPendingThresholdSave();
        }
    }

    private void OnThresholdSliderChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (!IsLoaded) return;

        UpdateBandVisual(CpuSlider.Value, CpuThresholdText, CpuRecoveryText, CpuNormalCol, CpuHysteresisCol, CpuAlertCol);
        UpdateBandVisual(MemSlider.Value, MemThresholdText, MemRecoveryText, MemNormalCol, MemHysteresisCol, MemAlertCol);
        UpdateBandVisual(DiskSlider.Value, DiskThresholdText, DiskRecoveryText, DiskNormalCol, DiskHysteresisCol, DiskAlertCol);

        if (_suppressSync || _bridge is null) return;

        _hasPendingThresholdSave = true;
        if (!_isDraggingSlider)
        {
            _sliderSaveTimer.Stop();
            _sliderSaveTimer.Start();
        }
    }

    private void OnSliderSaveTimerTick(object? sender, EventArgs e)
    {
        FlushPendingThresholdSave();
    }

    private void FlushPendingThresholdSave()
    {
        _sliderSaveTimer.Stop();
        if (!_hasPendingThresholdSave || _bridge is null)
        {
            _hasPendingThresholdSave = false;
            return;
        }

        _hasPendingThresholdSave = false;
        double cpu = Math.Round(CpuSlider.Value);
        double mem = Math.Round(MemSlider.Value);
        double disk = Math.Round(DiskSlider.Value);

        ApplyAlertRulesUpdate(r => r with
        {
            CpuThreshold = cpu,
            MemoryThreshold = mem,
            DiskThreshold = disk
        });
    }

    private void OnSamplesDecClick(object sender, RoutedEventArgs e) => StepConsecutiveSamples(-1);

    private void OnSamplesIncClick(object sender, RoutedEventArgs e) => StepConsecutiveSamples(1);

    private void StepConsecutiveSamples(int delta)
    {
        if (_bridge is null) return;
        int next = Math.Clamp(_bridge.AlertRules.ConsecutiveSamples + delta, 1, 30);
        ConsecutiveSamplesText.Text = $"{next} 次";
        ApplyAlertRulesUpdate(r => r with { ConsecutiveSamples = next });
    }

    private void OnCooldownDecClick(object sender, RoutedEventArgs e) => StepCooldownMinutes(-1);

    private void OnCooldownIncClick(object sender, RoutedEventArgs e) => StepCooldownMinutes(1);

    private void StepCooldownMinutes(int delta)
    {
        if (_bridge is null) return;
        int currentMin = Math.Max(1, (int)Math.Round(_bridge.AlertRules.CooldownSeconds / 60.0));
        int nextMin = Math.Clamp(currentMin + delta, 1, 60);
        CooldownMinutesText.Text = $"{nextMin} 分钟";
        ApplyAlertRulesUpdate(r => r with { CooldownSeconds = nextMin * 60.0 });
    }

    private void OnSendTestToastClick(object sender, RoutedEventArgs e)
    {
        _bridge?.SendTestToastNotification();
    }

    private void OnOpenHistoryFolderClick(object sender, RoutedEventArgs e)
    {
        HistoryNoticeBanner.Visibility = Visibility.Collapsed;
        string path = _bridge?.HistoryDatabasePath ?? string.Empty;
        try
        {
            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
                return;
            }

            string? dir = string.IsNullOrWhiteSpace(path) ? null : System.IO.Path.GetDirectoryName(path);
            if (string.IsNullOrWhiteSpace(dir))
            {
                dir = System.IO.Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                    "SSHMon");
            }

            Directory.CreateDirectory(dir);
            Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            HistoryNoticeText.Text = $"无法打开历史存储目录：{ex.Message}";
            HistoryNoticeBanner.Visibility = Visibility.Visible;
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.AlertEvents.CollectionChanged -= OnAlertEventsChanged;
            _bridge.PropertyChanged += OnBridgePropertyChanged;
            _bridge.AlertEvents.CollectionChanged += OnAlertEventsChanged;
            AlertTimelineList.ItemsSource = _bridge.AlertEvents;

            SyncRulesFromBridge();
            SyncStorageInfo();
            UpdateTimelineSummary();
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (_hasPendingThresholdSave)
        {
            FlushPendingThresholdSave();
        }
        _sliderSaveTimer.Stop();

        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.AlertEvents.CollectionChanged -= OnAlertEventsChanged;
        }
    }
}

public sealed class LocalTimestampConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture) =>
        value is DateTimeOffset dto
            ? dto.LocalDateTime.ToString("MM-dd HH:mm:ss", CultureInfo.InvariantCulture)
            : string.Empty;

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture) =>
        Binding.DoNothing;
}
