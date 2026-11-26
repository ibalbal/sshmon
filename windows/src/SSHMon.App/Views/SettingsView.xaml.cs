using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;
using SSHMon.Terminal.Controls;
using SSHMon.Terminal.State;

namespace SSHMon.App.Views;

/// <summary>
/// Flagship Win11 SettingsCard preferences view.
/// Features live terminal theme swatches (including Adaptive), terminal font family/size &amp; Alt-as-Meta,
/// Graphite Dark / Quartz Light / System appearance toggle, taskbar carousel controls,
/// terminal &amp; Windows integration switches, Plan A Cloud Sync, and macOS-compatible JSON backup/restore.
/// </summary>
public partial class SettingsView : UserControl
{
    private static readonly HashSet<string> RelevantBridgeProperties = new(StringComparer.Ordinal)
    {
        string.Empty,
        nameof(IAppShellBridge.SelectedTerminalThemeId),
        nameof(IAppShellBridge.TerminalFontFamily),
        nameof(IAppShellBridge.TerminalFontSize),
        nameof(IAppShellBridge.AltAsMetaKey),
        nameof(IAppShellBridge.ThemeMode),
        nameof(IAppShellBridge.IsDarkTheme),
        nameof(IAppShellBridge.CopyOnSelect),
        nameof(IAppShellBridge.RightClickPaste),
        nameof(IAppShellBridge.ConfirmMultilinePaste),
        nameof(IAppShellBridge.AllowOsc52Clipboard),
        nameof(IAppShellBridge.AutoReconnect),
        nameof(IAppShellBridge.AntiIdleEnabled),
        nameof(IAppShellBridge.SshDirectBypassTun),
        nameof(IAppShellBridge.TaskbarCompanionEnabled),
        nameof(IAppShellBridge.CarouselEnabled),
        nameof(IAppShellBridge.CarouselIntervalSeconds),
        nameof(IAppShellBridge.EdgeDrawerEnabled),
        nameof(IAppShellBridge.EdgeDrawerDockMode),
        nameof(IAppShellBridge.GlobalHotKeyEnabled),
        nameof(IAppShellBridge.LaunchAtStartup),
        nameof(IAppShellBridge.CloudSyncEnabled),
        nameof(IAppShellBridge.BackupStatusMessage)
    };

    private IAppShellBridge? _bridge;
    private readonly Dictionary<string, (Border Card, Border CheckBadge)> _themeSwatchCards = new(StringComparer.OrdinalIgnoreCase);
    private readonly DispatcherTimer _fontSizeDebounceTimer;
    private bool _suppressEvents;
    private bool _syncPending;
    private bool _isDraggingFontSize;
    private Border? _adaptivePreviewBox;
    private TextBlock? _adaptiveCmdText;
    private TextBlock? _adaptiveModeTag;

    public SettingsView()
    {
        _fontSizeDebounceTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromMilliseconds(180)
        };
        _fontSizeDebounceTimer.Tick += OnFontSizeDebounceTick;

        _suppressEvents = true;
        try
        {
            InitializeComponent();
            PopulateTerminalFontOptions();
            BuildTerminalThemeSwatches();
        }
        finally
        {
            _suppressEvents = false;
        }

        TerminalFontSizeSlider.AddHandler(Thumb.DragStartedEvent, new DragStartedEventHandler(OnFontSizeDragStarted));
        TerminalFontSizeSlider.AddHandler(Thumb.DragCompletedEvent, new DragCompletedEventHandler(OnFontSizeDragCompleted));
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public SettingsView(IAppShellBridge bridge) : this()
    {
        AttachBridge(bridge);
    }

    public void AttachBridge(IAppShellBridge bridge)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
        }

        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _bridge.PropertyChanged += OnBridgePropertyChanged;

        SyncFromBridge();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        string propName = e.PropertyName ?? string.Empty;
        if (!RelevantBridgeProperties.Contains(propName))
        {
            return;
        }

        if (_syncPending)
        {
            return;
        }

        _syncPending = true;
        Dispatcher.BeginInvoke(() =>
        {
            _syncPending = false;
            SyncFromBridge();
        }, DispatcherPriority.Background);
    }

    private void PopulateTerminalFontOptions()
    {
        TerminalFontCombo.Items.Clear();
        foreach (var opt in NativeTerminalFontResolver.GetAvailableFontOptions())
        {
            TerminalFontCombo.Items.Add(new ComboBoxItem
            {
                Content = opt.DisplayName,
                Tag = opt.Id
            });
        }
    }

    private void BuildTerminalThemeSwatches()
    {
        TerminalThemesGrid.Children.Clear();
        _themeSwatchCards.Clear();
        _adaptivePreviewBox = null;
        _adaptiveCmdText = null;
        _adaptiveModeTag = null;

        bool isAppDark = _bridge?.IsDarkTheme ?? true;

        foreach (var theme in TerminalThemes.All)
        {
            bool isAdaptive = string.Equals(theme.Id, TerminalThemes.AdaptiveThemeId, StringComparison.OrdinalIgnoreCase);
            var previewTheme = isAdaptive ? TerminalThemes.Resolve(theme.Id, isAppDark) : theme;

            var card = new Border
            {
                Width = 196,
                Margin = new Thickness(0, 0, 10, 10),
                Padding = new Thickness(10, 9, 10, 9),
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(1.5),
                Cursor = Cursors.Hand
            };
            card.SetResourceReference(Border.BackgroundProperty, "CardElevatedBrush");
            card.SetResourceReference(Border.BorderBrushProperty, "BorderBrushSubtle");

            var stack = new StackPanel();

            // Live Terminal Preview Box using actual theme palette colors + dynamic subtle border
            var previewBox = new Border
            {
                Height = 56,
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(9, 7, 9, 7),
                Background = new SolidColorBrush(previewTheme.BackgroundColor),
                BorderThickness = new Thickness(1)
            };
            previewBox.SetResourceReference(Border.BorderBrushProperty, "BorderBrushSubtle");

            var previewStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };

            // Top mini prompt line with real ANSI green/blue/yellow dots
            var topLine = new Grid();
            topLine.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            topLine.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var dotsPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(previewTheme.AnsiPalette[2])), Margin = new Thickness(0, 0, 4, 0) });
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(previewTheme.AnsiPalette[4])), Margin = new Thickness(0, 0, 4, 0) });
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(previewTheme.AnsiPalette[3])), Margin = new Thickness(0, 0, 4, 0) });
            Grid.SetColumn(dotsPanel, 0);
            topLine.Children.Add(dotsPanel);

            var modeTag = new TextBlock
            {
                Text = isAdaptive ? "AUTO" : (theme.IsDark ? "DARK" : "LIGHT"),
                FontSize = 8.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(previewTheme.ForegroundColor),
                Opacity = 0.68
            };
            Grid.SetColumn(modeTag, 1);
            topLine.Children.Add(modeTag);
            previewStack.Children.Add(topLine);

            // Mock CLI line
            var cliLine = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 10, 0, 0), VerticalAlignment = VerticalAlignment.Center };
            var promptTxt = new TextBlock
            {
                Text = "ops@prod",
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(TerminalTheme.ToMediaColor(previewTheme.AnsiPalette[2]))
            };
            promptTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            cliLine.Children.Add(promptTxt);

            var cmdTxt = new TextBlock
            {
                Text = " ~ $ top ",
                FontSize = 10,
                Foreground = new SolidColorBrush(previewTheme.ForegroundColor)
            };
            cmdTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            cliLine.Children.Add(cmdTxt);
            cliLine.Children.Add(new Border
            {
                Width = 6,
                Height = 11,
                CornerRadius = new CornerRadius(1),
                Background = new SolidColorBrush(previewTheme.CursorColor),
                VerticalAlignment = VerticalAlignment.Center
            });
            previewStack.Children.Add(cliLine);

            previewBox.Child = previewStack;
            stack.Children.Add(previewBox);

            if (isAdaptive)
            {
                _adaptivePreviewBox = previewBox;
                _adaptiveCmdText = cmdTxt;
                _adaptiveModeTag = modeTag;
            }

            // Footer: theme title + selected Mint badge (2-column Grid so long names never collide with badge)
            var footer = new Grid { Margin = new Thickness(0, 7, 0, 0) };
            footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var nameTxt = new TextBlock
            {
                Text = theme.Name,
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 0, 6, 0)
            };
            nameTxt.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            Grid.SetColumn(nameTxt, 0);
            footer.Children.Add(nameTxt);

            var checkBadge = new Border
            {
                Visibility = Visibility.Collapsed,
                VerticalAlignment = VerticalAlignment.Center,
                Padding = new Thickness(6, 1, 6, 1),
                CornerRadius = new CornerRadius(8)
            };
            checkBadge.SetResourceReference(Border.BackgroundProperty, "MintSoftBrush");
            var checkTxt = new TextBlock { Text = "✓ 当前", FontSize = 9.5, FontWeight = FontWeights.Bold };
            checkTxt.SetResourceReference(TextBlock.ForegroundProperty, "MintBrush");
            checkBadge.Child = checkTxt;
            Grid.SetColumn(checkBadge, 1);
            footer.Children.Add(checkBadge);

            stack.Children.Add(footer);
            card.Child = stack;

            string capturedId = theme.Id;
            card.MouseLeftButtonUp += (_, _) =>
            {
                if (_bridge is null) return;
                _bridge.SelectedTerminalThemeId = capturedId;
                HighlightSelectedTerminalTheme(capturedId);
            };

            _themeSwatchCards[theme.Id] = (card, checkBadge);
            TerminalThemesGrid.Children.Add(card);
        }
    }

    private void UpdateAdaptivePreviewColors()
    {
        if (_adaptivePreviewBox is null) return;
        var resolved = TerminalThemes.Resolve(TerminalThemes.AdaptiveThemeId, _bridge?.IsDarkTheme ?? true);
        _adaptivePreviewBox.Background = new SolidColorBrush(resolved.BackgroundColor);
        if (_adaptiveCmdText is not null)
        {
            _adaptiveCmdText.Foreground = new SolidColorBrush(resolved.ForegroundColor);
        }
        if (_adaptiveModeTag is not null)
        {
            _adaptiveModeTag.Foreground = new SolidColorBrush(resolved.ForegroundColor);
        }
    }

    private void SyncFromBridge()
    {
        if (_bridge is null) return;

        _suppressEvents = true;
        try
        {
            UpdateAdaptivePreviewColors();
            HighlightSelectedTerminalTheme(_bridge.SelectedTerminalThemeId);

            ThemeDarkRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.Dark;
            ThemeLightRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.Light;
            ThemeSystemRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.System;

            SyncTerminalFontCombo(_bridge.TerminalFontFamily);

            if (!_isDraggingFontSize && !_fontSizeDebounceTimer.IsEnabled)
            {
                double clampedSize = Math.Clamp(Math.Round(_bridge.TerminalFontSize), 11, 22);
                TerminalFontSizeSlider.Value = clampedSize;
                TerminalFontSizeText.Text = $"{clampedSize:0} pt";
            }

            CopyOnSelectToggle.IsChecked = _bridge.CopyOnSelect;
            RightClickPasteToggle.IsChecked = _bridge.RightClickPaste;
            ConfirmMultilineToggle.IsChecked = _bridge.ConfirmMultilinePaste;
            Osc52Toggle.IsChecked = _bridge.AllowOsc52Clipboard;
            AltAsMetaKeyToggle.IsChecked = _bridge.AltAsMetaKey;
            AutoReconnectToggle.IsChecked = _bridge.AutoReconnect;
            AntiIdleToggle.IsChecked = _bridge.AntiIdleEnabled;
            SshDirectBypassTunToggle.IsChecked = _bridge.SshDirectBypassTun;

            TaskbarCompanionToggle.IsChecked = _bridge.TaskbarCompanionEnabled;
            CarouselEnabledToggle.IsChecked = _bridge.CarouselEnabled;
            SyncCarouselIntervalRadios(_bridge.CarouselIntervalSeconds, _bridge.CarouselEnabled);

            EdgeDrawerToggle.IsChecked = _bridge.EdgeDrawerEnabled;
            DockOuterRightRadio.IsChecked = _bridge.EdgeDrawerDockMode == "OuterRight";
            DockOuterLeftRadio.IsChecked = _bridge.EdgeDrawerDockMode == "OuterLeft";
            DockPrimaryRightRadio.IsChecked = _bridge.EdgeDrawerDockMode == "PrimaryRight";
            GlobalHotKeyToggle.IsChecked = _bridge.GlobalHotKeyEnabled;
            LaunchAtStartupToggle.IsChecked = _bridge.LaunchAtStartup;
            CloudSyncToggle.IsChecked = _bridge.CloudSyncEnabled;

            UpdateCloudSyncBadge(_bridge.CloudSyncEnabled);
            UpdateBackupStatusBanner(_bridge.BackupStatusMessage);
        }
        finally
        {
            _suppressEvents = false;
        }
    }

    private void SyncTerminalFontCombo(string? fontFamilyId)
    {
        if (TerminalFontCombo.IsKeyboardFocusWithin)
        {
            return;
        }

        string normalized = string.IsNullOrWhiteSpace(fontFamilyId)
            ? NativeTerminalFontResolver.AutoFontId
            : fontFamilyId.Trim();

        ComboBoxItem? match = null;
        foreach (object item in TerminalFontCombo.Items)
        {
            if (item is ComboBoxItem cbi
                && string.Equals(cbi.Tag?.ToString(), normalized, StringComparison.OrdinalIgnoreCase))
            {
                match = cbi;
                break;
            }
        }

        if (match is not null)
        {
            TerminalFontCombo.SelectedItem = match;
        }
        else
        {
            TerminalFontCombo.SelectedItem = null;
            TerminalFontCombo.Text = normalized;
        }
    }

    private void SyncCarouselIntervalRadios(int seconds, bool carouselEnabled)
    {
        CarouselInterval5Radio.IsChecked = seconds == 5;
        CarouselInterval10Radio.IsChecked = seconds == 10;
        CarouselInterval15Radio.IsChecked = seconds == 15;
        CarouselInterval30Radio.IsChecked = seconds == 30;
        CarouselIntervalRow.IsEnabled = carouselEnabled;
        CarouselIntervalRow.Opacity = carouselEnabled ? 1.0 : 0.55;
    }

    private void UpdateCloudSyncBadge(bool enabled)
    {
        CloudSyncBadgeText.Text = enabled ? "已开启" : "已暂停";
        CloudSyncBadge.SetResourceReference(Border.BackgroundProperty, enabled ? "MintSoftBrush" : "CardElevatedBrush");
        CloudSyncBadgeText.SetResourceReference(TextBlock.ForegroundProperty, enabled ? "MintBrush" : "TextMutedBrush");
    }

    private void UpdateBackupStatusBanner(string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            BackupStatusBanner.Visibility = Visibility.Collapsed;
            return;
        }

        bool isError = message.Contains("失败", StringComparison.Ordinal)
            || message.Contains("异常", StringComparison.Ordinal)
            || message.Contains("损坏", StringComparison.Ordinal)
            || message.Contains("错误", StringComparison.Ordinal)
            || message.Contains("受保护", StringComparison.Ordinal);

        BackupStatusBanner.Visibility = Visibility.Visible;
        BackupStatusText.Text = message;
        BackupStatusBanner.SetResourceReference(Border.BackgroundProperty, isError ? "CoralSoftBrush" : "CardElevatedBrush");
        BackupStatusBanner.SetResourceReference(Border.BorderBrushProperty, isError ? "CoralBrush" : "BorderBrushSubtle");
        BackupStatusText.SetResourceReference(TextBlock.ForegroundProperty, isError ? "CoralBrush" : "MintBrush");
    }

    private void HighlightSelectedTerminalTheme(string? selectedId)
    {
        var resolved = TerminalThemes.GetById(selectedId);
        foreach (var (id, pair) in _themeSwatchCards)
        {
            bool active = string.Equals(id, resolved.Id, StringComparison.OrdinalIgnoreCase);
            pair.Card.SetResourceReference(Border.BorderBrushProperty, active ? "MintBrush" : "BorderBrushSubtle");
            pair.Card.BorderThickness = new Thickness(active ? 2 : 1);
            pair.CheckBadge.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private void OnThemeRadioClick(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;

        AppThemeMode mode = ThemeLightRadio.IsChecked == true
            ? AppThemeMode.Light
            : ThemeSystemRadio.IsChecked == true
                ? AppThemeMode.System
                : AppThemeMode.Dark;

        // Setting ThemeMode applies and persists the theme cleanly via a single path
        _bridge.ThemeMode = mode;
    }

    private void OnTerminalFontSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;
        if (TerminalFontCombo.SelectedItem is ComboBoxItem item && item.Tag is string fontId)
        {
            _bridge.TerminalFontFamily = fontId;
        }
    }

    private void CommitCustomTerminalFontText()
    {
        if (_suppressEvents || _bridge is null) return;
        if (TerminalFontCombo.SelectedItem is ComboBoxItem selected && selected.Tag is string tagId)
        {
            _bridge.TerminalFontFamily = tagId;
            return;
        }

        string raw = (TerminalFontCombo.Text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(raw) || raw.StartsWith("自动适配", StringComparison.Ordinal))
        {
            _bridge.TerminalFontFamily = NativeTerminalFontResolver.AutoFontId;
        }
        else
        {
            _bridge.TerminalFontFamily = raw;
        }
    }

    private void OnTerminalFontLostFocus(object sender, KeyboardFocusChangedEventArgs e)
    {
        CommitCustomTerminalFontText();
    }

    private void OnTerminalFontKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            CommitCustomTerminalFontText();
            e.Handled = true;
        }
    }

    private void OnFontSizeDragStarted(object sender, DragStartedEventArgs e)
    {
        _isDraggingFontSize = true;
    }

    private void OnFontSizeDragCompleted(object sender, DragCompletedEventArgs e)
    {
        _isDraggingFontSize = false;
        FlushTerminalFontSize();
    }

    private void OnTerminalFontSizeChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (!IsLoaded) return;

        double rounded = Math.Clamp(Math.Round(TerminalFontSizeSlider.Value), 11, 22);
        TerminalFontSizeText.Text = $"{rounded:0} pt";

        if (_suppressEvents || _bridge is null) return;

        if (!_isDraggingFontSize)
        {
            _fontSizeDebounceTimer.Stop();
            _fontSizeDebounceTimer.Start();
        }
    }

    private void OnFontSizeDebounceTick(object? sender, EventArgs e)
    {
        FlushTerminalFontSize();
    }

    private void FlushTerminalFontSize()
    {
        _fontSizeDebounceTimer.Stop();
        if (_bridge is null) return;
        double rounded = Math.Clamp(Math.Round(TerminalFontSizeSlider.Value), 11, 22);
        _bridge.TerminalFontSize = rounded;
    }

    private void OnBehaviorToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;

        if (ReferenceEquals(sender, CopyOnSelectToggle))
        {
            _bridge.CopyOnSelect = CopyOnSelectToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, RightClickPasteToggle))
        {
            _bridge.RightClickPaste = RightClickPasteToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, ConfirmMultilineToggle))
        {
            _bridge.ConfirmMultilinePaste = ConfirmMultilineToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, Osc52Toggle))
        {
            _bridge.AllowOsc52Clipboard = Osc52Toggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, AltAsMetaKeyToggle))
        {
            _bridge.AltAsMetaKey = AltAsMetaKeyToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, AutoReconnectToggle))
        {
            _bridge.AutoReconnect = AutoReconnectToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, AntiIdleToggle))
        {
            _bridge.AntiIdleEnabled = AntiIdleToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, SshDirectBypassTunToggle))
        {
            _bridge.SshDirectBypassTun = SshDirectBypassTunToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, TaskbarCompanionToggle))
        {
            _bridge.TaskbarCompanionEnabled = TaskbarCompanionToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, CarouselEnabledToggle))
        {
            bool enabled = CarouselEnabledToggle.IsChecked == true;
            _bridge.CarouselEnabled = enabled;
            SyncCarouselIntervalRadios(_bridge.CarouselIntervalSeconds, enabled);
        }
        else if (ReferenceEquals(sender, EdgeDrawerToggle))
        {
            _bridge.EdgeDrawerEnabled = EdgeDrawerToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, GlobalHotKeyToggle))
        {
            _bridge.GlobalHotKeyEnabled = GlobalHotKeyToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, LaunchAtStartupToggle))
        {
            _bridge.LaunchAtStartup = LaunchAtStartupToggle.IsChecked == true;
        }
        else if (ReferenceEquals(sender, CloudSyncToggle))
        {
            bool enabled = CloudSyncToggle.IsChecked == true;
            _bridge.CloudSyncEnabled = enabled;
            UpdateCloudSyncBadge(enabled);
        }
    }

    private void OnCarouselIntervalClick(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;
        if (sender is RadioButton rb && int.TryParse(rb.Tag?.ToString(), out int seconds))
        {
            _bridge.CarouselIntervalSeconds = seconds;
        }
    }

    private void OnResetPositionsClick(object sender, RoutedEventArgs e)
    {
        _bridge?.ResetAllWindowPositions();
    }

    private void OnEdgeDockModeClick(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;

        string mode = DockOuterLeftRadio.IsChecked == true
            ? "OuterLeft"
            : DockPrimaryRightRadio.IsChecked == true
                ? "PrimaryRight"
                : "OuterRight";

        _bridge.EdgeDrawerDockMode = mode;
    }

    private void OnExportConfigClick(object sender, RoutedEventArgs e)
    {
        _bridge?.ExportConfigurationInteractive();
    }

    private void OnImportConfigClick(object sender, RoutedEventArgs e)
    {
        _bridge?.ImportConfigurationInteractive();
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.PropertyChanged += OnBridgePropertyChanged;
            SyncFromBridge();
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (_fontSizeDebounceTimer.IsEnabled)
        {
            FlushTerminalFontSize();
        }
        _fontSizeDebounceTimer.Stop();

        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
        }
    }
}
