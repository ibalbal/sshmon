using System;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Shapes;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Views;

/// <summary>
/// Alerts &amp; History administration view with 3 visual 5%-hysteresis threshold cards,
/// alert suppression &amp; Windows Toast test controls, SQLite WAL storage card, and live event timeline.
/// </summary>
public partial class AlertsAndHistoryView : UserControl
{
    private IAppShellBridge? _bridge;
    private bool _suppressSync;

    public AlertsAndHistoryView()
    {
        _suppressSync = true;
        try
        {
            InitializeComponent();
        }
        finally
        {
            _suppressSync = false;
        }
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

        SyncRulesFromBridge();
        SyncStorageInfo();
        RebuildTimeline();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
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

    private void OnAlertEventsChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(RebuildTimeline);
    }

    private void SyncRulesFromBridge()
    {
        if (_bridge is null) return;
        var rules = _bridge.AlertRules;

        _suppressSync = true;
        try
        {
            MasterAlertToggle.IsChecked = rules.Enabled;
            ToastEnabledToggle.IsChecked = rules.Enabled;

            CpuAlertToggle.IsChecked = rules.CpuEnabled;
            MemAlertToggle.IsChecked = rules.MemoryEnabled;
            DiskAlertToggle.IsChecked = rules.DiskEnabled;

            CpuSlider.Value = Math.Clamp(Math.Round(rules.CpuThreshold), 20, 100);
            MemSlider.Value = Math.Clamp(Math.Round(rules.MemoryThreshold), 20, 100);
            DiskSlider.Value = Math.Clamp(Math.Round(rules.DiskThreshold), 20, 100);

            UpdateBandVisual(CpuSlider.Value, CpuThresholdText, CpuRecoveryText, CpuNormalCol, CpuHysteresisCol, CpuAlertCol);
            UpdateBandVisual(MemSlider.Value, MemThresholdText, MemRecoveryText, MemNormalCol, MemHysteresisCol, MemAlertCol);
            UpdateBandVisual(DiskSlider.Value, DiskThresholdText, DiskRecoveryText, DiskNormalCol, DiskHysteresisCol, DiskAlertCol);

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
            ? "%LOCALAPPDATA%\\SSHMon\\history.db"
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

    private void RebuildTimeline()
    {
        AlertTimelinePanel.Children.Clear();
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

        if (events.Count == 0)
        {
            TimelineEmptyState.Visibility = Visibility.Visible;
            return;
        }

        TimelineEmptyState.Visibility = Visibility.Collapsed;

        for (int i = 0; i < events.Count; i++)
        {
            var item = events[i];
            bool isLast = i == events.Count - 1;
            AlertTimelinePanel.Children.Add(BuildTimelineRow(item, isLast));
        }
    }

    private static Grid BuildTimelineRow(AlertTimelineItem item, bool isLast)
    {
        var row = new Grid { Margin = new Thickness(0, 0, 0, isLast ? 0 : 8) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(22) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Left timeline rail & dot
        var railGrid = new Grid();
        if (!isLast)
        {
            var line = new Border
            {
                Width = 1.5,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 14, 0, -10)
            };
            line.SetResourceReference(Border.BackgroundProperty, "BorderBrushSubtle");
            railGrid.Children.Add(line);
        }

        var dot = new Ellipse
        {
            Width = 8,
            Height = 8,
            VerticalAlignment = VerticalAlignment.Top,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 6, 0, 0)
        };
        dot.SetResourceReference(Shape.FillProperty, item.IsResolved ? "MintBrush" : "CopperBrush");
        railGrid.Children.Add(dot);

        Grid.SetColumn(railGrid, 0);
        row.Children.Add(railGrid);

        // Middle content
        var content = new StackPanel { Margin = new Thickness(6, 0, 12, 4) };
        var topLine = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var hostTxt = new TextBlock
        {
            Text = item.HostName,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold
        };
        hostTxt.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        topLine.Children.Add(hostTxt);

        var timeTxt = new TextBlock
        {
            Text = item.Timestamp.LocalDateTime.ToString("MM-dd HH:mm:ss"),
            FontSize = 10.5,
            Margin = new Thickness(8, 1, 0, 0)
        };
        timeTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        timeTxt.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        topLine.Children.Add(timeTxt);

        content.Children.Add(topLine);

        var msgTxt = new TextBlock
        {
            Text = item.Message,
            FontSize = 11.5,
            Margin = new Thickness(0, 3, 0, 0),
            TextWrapping = TextWrapping.Wrap
        };
        msgTxt.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
        content.Children.Add(msgTxt);

        Grid.SetColumn(content, 1);
        row.Children.Add(content);

        // Right semantic status badge
        var statusPill = new Border
        {
            Padding = new Thickness(8, 2.5, 8, 2.5),
            CornerRadius = new CornerRadius(10),
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 2, 0, 0)
        };
        statusPill.SetResourceReference(Border.BackgroundProperty, item.IsResolved ? "MintSoftBrush" : "CopperSoftBrush");

        var statusTxt = new TextBlock
        {
            Text = item.IsResolved ? "已恢复" : "持续中",
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold
        };
        statusTxt.SetResourceReference(TextBlock.ForegroundProperty, item.IsResolved ? "MintBrush" : "CopperBrush");
        statusPill.Child = statusTxt;

        Grid.SetColumn(statusPill, 2);
        row.Children.Add(statusPill);

        return row;
    }

    private void ApplyAlertRulesUpdate(Func<SSHMon.Core.Models.AlertRulesConfig, SSHMon.Core.Models.AlertRulesConfig> updater)
    {
        if (_bridge is null) return;
        var next = updater(_bridge.AlertRules).Sanitize();
        if (_bridge is AppViewModel avm)
        {
            avm.ReplaceAlertRules(next);
        }
        else
        {
            _bridge.UpdateAlertRules(_ => { });
        }
    }

    private void OnMasterAlertToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressSync || _bridge is null) return;
        bool enabled = MasterAlertToggle.IsChecked == true;
        ToastEnabledToggle.IsChecked = enabled;
        ApplyAlertRulesUpdate(r => r with { Enabled = enabled });
    }

    private void OnToastToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressSync || _bridge is null) return;
        bool enabled = ToastEnabledToggle.IsChecked == true;
        MasterAlertToggle.IsChecked = enabled;
        ApplyAlertRulesUpdate(r => r with { Enabled = enabled });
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

    private void OnThresholdSliderChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (!IsLoaded) return;

        UpdateBandVisual(CpuSlider.Value, CpuThresholdText, CpuRecoveryText, CpuNormalCol, CpuHysteresisCol, CpuAlertCol);
        UpdateBandVisual(MemSlider.Value, MemThresholdText, MemRecoveryText, MemNormalCol, MemHysteresisCol, MemAlertCol);
        UpdateBandVisual(DiskSlider.Value, DiskThresholdText, DiskRecoveryText, DiskNormalCol, DiskHysteresisCol, DiskAlertCol);

        if (_suppressSync || _bridge is null) return;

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
                dir = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "SSHMon");
            }
            Directory.CreateDirectory(dir);
            Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
        }
        catch
        {
            // Ignore shell open errors on restricted environments.
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.AlertEvents.CollectionChanged -= OnAlertEventsChanged;
        }
    }
}
