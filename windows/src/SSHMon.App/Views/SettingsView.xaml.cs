using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;
using SSHMon.Terminal.State;

namespace SSHMon.App.Views;

/// <summary>
/// Flagship Win11 SettingsCard preferences view.
/// Features 7 live terminal theme swatch cards, Graphite Dark / Quartz Light / System appearance toggle,
/// terminal &amp; Windows integration switches, Plan A Cloud Sync, and macOS-compatible JSON backup/restore.
/// </summary>
public partial class SettingsView : UserControl
{
    private IAppShellBridge? _bridge;
    private readonly Dictionary<string, (Border Card, Border CheckBadge)> _themeSwatchCards = new(StringComparer.OrdinalIgnoreCase);
    private bool _suppressEvents;

    public SettingsView()
    {
        _suppressEvents = true;
        try
        {
            InitializeComponent();
            BuildTerminalThemeSwatches();
        }
        finally
        {
            _suppressEvents = false;
        }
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
        Dispatcher.BeginInvoke(SyncFromBridge);
    }

    private void BuildTerminalThemeSwatches()
    {
        TerminalThemesGrid.Children.Clear();
        _themeSwatchCards.Clear();

        foreach (var theme in TerminalThemes.All)
        {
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

            // Live Terminal Preview Box using actual theme palette colors
            var previewBox = new Border
            {
                Height = 56,
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(9, 7, 9, 7),
                Background = new SolidColorBrush(theme.BackgroundColor),
                BorderBrush = new SolidColorBrush(Color.FromArgb(40, 255, 255, 255)),
                BorderThickness = new Thickness(1)
            };

            var previewStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };

            // Top mini prompt line with real ANSI green/blue/yellow dots
            var topLine = new Grid();
            var dotsPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(theme.AnsiPalette[2])), Margin = new Thickness(0, 0, 4, 0) }); // Green
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(theme.AnsiPalette[4])), Margin = new Thickness(0, 0, 4, 0) }); // Blue
            dotsPanel.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(TerminalTheme.ToMediaColor(theme.AnsiPalette[3])), Margin = new Thickness(0, 0, 4, 0) }); // Copper/Yellow
            topLine.Children.Add(dotsPanel);

            var modeTag = new TextBlock
            {
                Text = theme.IsDark ? "DARK" : "LIGHT",
                FontSize = 8.5,
                FontWeight = FontWeights.SemiBold,
                HorizontalAlignment = HorizontalAlignment.Right,
                Foreground = new SolidColorBrush(theme.ForegroundColor),
                Opacity = 0.62
            };
            topLine.Children.Add(modeTag);
            previewStack.Children.Add(topLine);

            // Mock CLI line
            var cliLine = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 10, 0, 0), VerticalAlignment = VerticalAlignment.Center };
            var promptTxt = new TextBlock
            {
                Text = "ops@prod",
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(TerminalTheme.ToMediaColor(theme.AnsiPalette[2]))
            };
            promptTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            cliLine.Children.Add(promptTxt);

            var cmdTxt = new TextBlock
            {
                Text = " ~ $ top ",
                FontSize = 10,
                Foreground = new SolidColorBrush(theme.ForegroundColor)
            };
            cmdTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            cliLine.Children.Add(cmdTxt);
            cliLine.Children.Add(new Border
            {
                Width = 6,
                Height = 11,
                CornerRadius = new CornerRadius(1),
                Background = new SolidColorBrush(theme.CursorColor),
                VerticalAlignment = VerticalAlignment.Center
            });
            previewStack.Children.Add(cliLine);

            previewBox.Child = previewStack;
            stack.Children.Add(previewBox);

            // Footer: theme title + selected Mint badge
            var footer = new Grid { Margin = new Thickness(0, 7, 0, 0) };
            var nameTxt = new TextBlock
            {
                Text = theme.Name,
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            nameTxt.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
            footer.Children.Add(nameTxt);

            var checkBadge = new Border
            {
                Visibility = Visibility.Collapsed,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
                Padding = new Thickness(6, 1, 6, 1),
                CornerRadius = new CornerRadius(8)
            };
            checkBadge.SetResourceReference(Border.BackgroundProperty, "MintSoftBrush");
            var checkTxt = new TextBlock { Text = "✓ 当前", FontSize = 9.5, FontWeight = FontWeights.Bold };
            checkTxt.SetResourceReference(TextBlock.ForegroundProperty, "MintBrush");
            checkBadge.Child = checkTxt;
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

    private void SyncFromBridge()
    {
        if (_bridge is null) return;

        _suppressEvents = true;
        try
        {
            HighlightSelectedTerminalTheme(_bridge.SelectedTerminalThemeId);

            ThemeDarkRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.Dark;
            ThemeLightRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.Light;
            ThemeSystemRadio.IsChecked = _bridge.ThemeMode == AppThemeMode.System;

            CopyOnSelectToggle.IsChecked = _bridge.CopyOnSelect;
            RightClickPasteToggle.IsChecked = _bridge.RightClickPaste;
            ConfirmMultilineToggle.IsChecked = _bridge.ConfirmMultilinePaste;
            Osc52Toggle.IsChecked = _bridge.AllowOsc52Clipboard;
            AutoReconnectToggle.IsChecked = _bridge.AutoReconnect;
            AntiIdleToggle.IsChecked = _bridge.AntiIdleEnabled;
            SshDirectBypassTunToggle.IsChecked = _bridge.SshDirectBypassTun;
            TaskbarCompanionToggle.IsChecked = _bridge.TaskbarCompanionEnabled;
            EdgeDrawerToggle.IsChecked = _bridge.EdgeDrawerEnabled;
            DockOuterRightRadio.IsChecked = _bridge.EdgeDrawerDockMode == "OuterRight";
            DockOuterLeftRadio.IsChecked = _bridge.EdgeDrawerDockMode == "OuterLeft";
            DockPrimaryRightRadio.IsChecked = _bridge.EdgeDrawerDockMode == "PrimaryRight";
            GlobalHotKeyToggle.IsChecked = _bridge.GlobalHotKeyEnabled;
            LaunchAtStartupToggle.IsChecked = _bridge.LaunchAtStartup;
            CloudSyncToggle.IsChecked = _bridge.CloudSyncEnabled;

            CloudSyncBadgeText.Text = _bridge.CloudSyncEnabled ? "已开启" : "已暂停";
            CloudSyncBadge.SetResourceReference(Border.BackgroundProperty, _bridge.CloudSyncEnabled ? "MintSoftBrush" : "CardElevatedBrush");
            CloudSyncBadgeText.SetResourceReference(TextBlock.ForegroundProperty, _bridge.CloudSyncEnabled ? "MintBrush" : "TextMutedBrush");

            if (!string.IsNullOrWhiteSpace(_bridge.BackupStatusMessage))
            {
                BackupStatusBanner.Visibility = Visibility.Visible;
                BackupStatusText.Text = _bridge.BackupStatusMessage;
            }
            else
            {
                BackupStatusBanner.Visibility = Visibility.Collapsed;
            }
        }
        finally
        {
            _suppressEvents = false;
        }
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

        _bridge.ThemeMode = mode;
        _bridge.ApplyTheme(mode);
    }

    private void OnBehaviorToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressEvents || _bridge is null) return;

        _bridge.CopyOnSelect = CopyOnSelectToggle.IsChecked == true;
        _bridge.RightClickPaste = RightClickPasteToggle.IsChecked == true;
        _bridge.ConfirmMultilinePaste = ConfirmMultilineToggle.IsChecked == true;
        _bridge.AllowOsc52Clipboard = Osc52Toggle.IsChecked == true;
        _bridge.AutoReconnect = AutoReconnectToggle.IsChecked == true;
        _bridge.AntiIdleEnabled = AntiIdleToggle.IsChecked == true;
        _bridge.SshDirectBypassTun = SshDirectBypassTunToggle.IsChecked == true;
        _bridge.TaskbarCompanionEnabled = TaskbarCompanionToggle.IsChecked == true;
        _bridge.EdgeDrawerEnabled = EdgeDrawerToggle.IsChecked == true;
        _bridge.GlobalHotKeyEnabled = GlobalHotKeyToggle.IsChecked == true;
        _bridge.LaunchAtStartup = LaunchAtStartupToggle.IsChecked == true;
        _bridge.CloudSyncEnabled = CloudSyncToggle.IsChecked == true;

        CloudSyncBadgeText.Text = _bridge.CloudSyncEnabled ? "已开启" : "已暂停";
        CloudSyncBadge.SetResourceReference(Border.BackgroundProperty, _bridge.CloudSyncEnabled ? "MintSoftBrush" : "CardElevatedBrush");
        CloudSyncBadgeText.SetResourceReference(TextBlock.ForegroundProperty, _bridge.CloudSyncEnabled ? "MintBrush" : "TextMutedBrush");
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
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
        }
    }
}
