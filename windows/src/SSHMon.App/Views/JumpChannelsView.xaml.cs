using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;

namespace SSHMon.App.Views;

/// <summary>
/// Master-Detail Jump Channels (ProxyJump) management view featuring a responsive WPF Canvas/Path topology diagram,
/// explicit port validation, persisted-channel trust/credential security actions with inline confirmation,
/// reduced-motion-aware flow animations cleanly stopped on unload, and reload-safe event subscriptions.
/// </summary>
public partial class JumpChannelsView : UserControl
{
    private enum PendingSecurityAction
    {
        None,
        ResetTrust,
        ForgetCredentials,
        DeleteChannel
    }

    private readonly List<System.Windows.Shapes.Path> _animatedPaths = [];
    private IAppShellBridge? _bridge;
    private Guid? _selectedChannelId;
    private bool _isCreatingNew;
    private bool _suppressFormEvents;
    private PendingSecurityAction _pendingAction = PendingSecurityAction.None;
    private JumpChannel? _pendingTargetChannel;

    public JumpChannelsView()
    {
        _suppressFormEvents = true;
        try
        {
            InitializeComponent();
        }
        finally
        {
            _suppressFormEvents = false;
        }
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public JumpChannelsView(IAppShellBridge bridge) : this()
    {
        AttachBridge(bridge);
    }

    public void AttachBridge(IAppShellBridge bridge)
    {
        if (_bridge is not null)
        {
            _bridge.JumpChannels.CollectionChanged -= OnCollectionsChanged;
            _bridge.Hosts.CollectionChanged -= OnCollectionsChanged;
        }

        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        _bridge.JumpChannels.CollectionChanged += OnCollectionsChanged;
        _bridge.Hosts.CollectionChanged += OnCollectionsChanged;

        if (_bridge.JumpChannels.Count > 0)
        {
            SelectChannel(_bridge.JumpChannels[0]);
        }
        else
        {
            StartNewDraft();
        }

        RebuildJumpList();
    }

    private JumpChannel? GetSelectedPersistedChannel()
    {
        if (_bridge is null || _isCreatingNew || !_selectedChannelId.HasValue)
        {
            return null;
        }

        return _bridge.JumpChannels.FirstOrDefault(c => c.Id == _selectedChannelId.Value);
    }

    private void OnCollectionsChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (_bridge is null) return;
            if (!_isCreatingNew && (_selectedChannelId is null || _bridge.JumpChannels.All(c => c.Id != _selectedChannelId)))
            {
                if (_bridge.JumpChannels.Count > 0)
                {
                    SelectChannel(_bridge.JumpChannels[0]);
                }
                else
                {
                    StartNewDraft();
                }
            }
            else
            {
                UpdateGuardAndTopology();
            }

            RebuildJumpList();
        });
    }

    private void RebuildJumpList()
    {
        JumpListPanel.Children.Clear();
        if (_bridge is null) return;

        ChannelListCountText.Text = $"跳板列表 ({_bridge.JumpChannels.Count})";
        JumpListEmptyHint.Visibility = _bridge.JumpChannels.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        foreach (var ch in _bridge.JumpChannels)
        {
            bool isSelected = !_isCreatingNew && ch.Id == _selectedChannelId;
            int linkedCount = GetLinkedHosts(ch.Id).Count;

            var row = new Border
            {
                Margin = new Thickness(0, 0, 0, 5),
                Padding = new Thickness(8, 8, 10, 8),
                CornerRadius = new CornerRadius(6),
                BorderThickness = new Thickness(1),
                Cursor = Cursors.Hand
            };
            if (isSelected)
            {
                row.SetResourceReference(Border.BackgroundProperty, "SelectedBrush");
                row.SetResourceReference(Border.BorderBrushProperty, "BorderBrushStrong");
            }
            else
            {
                row.Background = Brushes.Transparent;
                row.BorderBrush = Brushes.Transparent;
                row.MouseEnter += (_, _) => row.SetResourceReference(Border.BackgroundProperty, "HoverBrush");
                row.MouseLeave += (_, _) => row.Background = Brushes.Transparent;
            }

            var capturedChannel = ch;
            row.MouseLeftButtonUp += (_, _) => SelectChannel(capturedChannel);

            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(6) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            // Mint 3px vertical pill on active item
            if (isSelected)
            {
                var pill = new Border
                {
                    Width = 3,
                    Height = 20,
                    CornerRadius = new CornerRadius(1.5),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    VerticalAlignment = VerticalAlignment.Center
                };
                pill.SetResourceReference(Border.BackgroundProperty, "MintBrush");
                Grid.SetColumn(pill, 0);
                grid.Children.Add(pill);
            }

            var info = new StackPanel { Margin = new Thickness(4, 0, 6, 0) };
            var name = new TextBlock
            {
                Text = ch.DisplayName,
                FontSize = 12.5,
                FontWeight = isSelected ? FontWeights.SemiBold : FontWeights.Medium,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            name.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");

            var endpoint = new TextBlock
            {
                Text = $"{ch.Username}@{ch.Host}:{ch.Port}",
                FontSize = 10.5,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0)
            };
            endpoint.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
            endpoint.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");

            info.Children.Add(name);
            info.Children.Add(endpoint);
            Grid.SetColumn(info, 1);
            grid.Children.Add(info);

            // Linked servers badge
            var badge = new Border
            {
                Padding = new Thickness(6, 2, 6, 2),
                CornerRadius = new CornerRadius(8),
                VerticalAlignment = VerticalAlignment.Center
            };
            badge.SetResourceReference(Border.BackgroundProperty, linkedCount > 0 ? "MintSoftBrush" : "CardElevatedBrush");
            var badgeText = new TextBlock
            {
                Text = $"{linkedCount} 台",
                FontSize = 10,
                FontWeight = FontWeights.SemiBold
            };
            badgeText.SetResourceReference(TextBlock.ForegroundProperty, linkedCount > 0 ? "MintBrush" : "TextMutedBrush");
            badge.Child = badgeText;
            Grid.SetColumn(badge, 2);
            grid.Children.Add(badge);

            row.Child = grid;
            JumpListPanel.Children.Add(row);
        }
    }

    private void SelectChannel(JumpChannel channel)
    {
        ClearPendingConfirmation();
        _isCreatingNew = false;
        _selectedChannelId = channel.Id;
        PopulateForm(channel, isDraft: false);
        TestResultBanner.Visibility = Visibility.Collapsed;
        ValidationMessageText.Visibility = Visibility.Collapsed;
        RebuildJumpList();
        UpdateGuardAndTopology();
    }

    private void StartNewDraft()
    {
        ClearPendingConfirmation();
        _isCreatingNew = true;
        _selectedChannelId = Guid.NewGuid();
        var draft = new JumpChannel
        {
            Id = _selectedChannelId.Value,
            Name = "",
            Host = "",
            Port = 22,
            Username = "ops",
            Authentication = SshAuthenticationMethod.Automatic
        };
        PopulateForm(draft, isDraft: true);
        TestResultBanner.Visibility = Visibility.Collapsed;
        ValidationMessageText.Visibility = Visibility.Collapsed;
        RebuildJumpList();
        UpdateGuardAndTopology();
    }

    private void PopulateForm(JumpChannel ch, bool isDraft)
    {
        _suppressFormEvents = true;
        try
        {
            FormHeaderText.Text = isDraft ? "新建跳板通道" : $"编辑跳板 · {ch.DisplayName}";
            FormDraftBadge.Text = isDraft ? "未保存草稿" : "";

            NameBox.Text = ch.Name;
            HostBox.Text = ch.Host;
            PortBox.Text = ch.Port.ToString();
            UsernameBox.Text = ch.Username;
            IdentityFileBox.Text = ch.IdentityFile;

            AuthCombo.SelectedIndex = ch.Authentication switch
            {
                SshAuthenticationMethod.Password => 1,
                SshAuthenticationMethod.PrivateKey => 2,
                _ => 0
            };
            IdentityFileRow.Visibility = ch.Authentication == SshAuthenticationMethod.PrivateKey
                ? Visibility.Visible
                : Visibility.Collapsed;
        }
        finally
        {
            _suppressFormEvents = false;
        }
    }

    private bool TryBuildDraftFromForm(out JumpChannel draft, out string? validationError)
    {
        string portText = PortBox.Text.Trim();
        if (!int.TryParse(portText, out int port) || port < 1 || port > 65535)
        {
            draft = new JumpChannel();
            validationError = "跳板端口必须为 1–65535 之间的整数。";
            return false;
        }

        var auth = AuthCombo.SelectedIndex switch
        {
            1 => SshAuthenticationMethod.Password,
            2 => SshAuthenticationMethod.PrivateKey,
            _ => SshAuthenticationMethod.Automatic
        };

        draft = new JumpChannel
        {
            Id = _selectedChannelId ?? Guid.NewGuid(),
            Name = NameBox.Text.Trim(),
            Host = HostBox.Text.Trim(),
            Port = port,
            Username = UsernameBox.Text.Trim(),
            Authentication = auth,
            IdentityFile = IdentityFileBox.Text.Trim()
        };

        validationError = draft.Validate();
        return validationError is null;
    }

    private JumpChannel BuildPreviewDraftFromForm()
    {
        int port = int.TryParse(PortBox.Text.Trim(), out int p) && p is >= 1 and <= 65535 ? p : 22;
        var auth = AuthCombo.SelectedIndex switch
        {
            1 => SshAuthenticationMethod.Password,
            2 => SshAuthenticationMethod.PrivateKey,
            _ => SshAuthenticationMethod.Automatic
        };

        return new JumpChannel
        {
            Id = _selectedChannelId ?? Guid.NewGuid(),
            Name = NameBox.Text.Trim(),
            Host = HostBox.Text.Trim(),
            Port = port,
            Username = UsernameBox.Text.Trim(),
            Authentication = auth,
            IdentityFile = IdentityFileBox.Text.Trim()
        };
    }

    private List<IHostCardState> GetLinkedHosts(Guid channelId)
    {
        if (_bridge is null) return [];
        return _bridge.Hosts.Where(h => h.Server.JumpChannelId == channelId).ToList();
    }

    private void UpdateGuardAndTopology()
    {
        var previewDraft = BuildPreviewDraftFromForm();
        var persisted = GetSelectedPersistedChannel();
        var linked = persisted is null ? [] : GetLinkedHosts(persisted.Id);

        TopologySubtitleText.Text = $"{linked.Count} 台关联内网服务器";

        bool hasPersisted = persisted is not null;
        BtnResetTrust.IsEnabled = hasPersisted;
        BtnForgetCreds.IsEnabled = hasPersisted;

        if (!hasPersisted)
        {
            BtnDeleteJump.IsEnabled = false;
            DeleteBlockedHint.Visibility = Visibility.Collapsed;
        }
        else if (linked.Count > 0)
        {
            BtnDeleteJump.IsEnabled = false;
            DeleteBlockedHint.Visibility = Visibility.Visible;
            string names = string.Join("、", linked.Take(3).Select(h => h.DisplayName));
            if (linked.Count > 3) names += $" 等 {linked.Count} 台";
            DeleteBlockedText.Text = $"当前有 {linked.Count} 台服务器正在使用此跳板（{names}），请先在服务器配置中解除关联后再删除。";
        }
        else
        {
            BtnDeleteJump.IsEnabled = true;
            DeleteBlockedHint.Visibility = Visibility.Collapsed;
        }

        RenderTopologyCanvas(previewDraft, linked);
    }

    private void OnTopologyCanvasSizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateGuardAndTopology();
    }

    private void StopTopologyAnimations()
    {
        foreach (var path in _animatedPaths)
        {
            path.BeginAnimation(Shape.StrokeDashOffsetProperty, null);
        }
        _animatedPaths.Clear();
    }

    private void RenderTopologyCanvas(JumpChannel jump, List<IHostCardState> linkedHosts)
    {
        StopTopologyAnimations();
        TopologyCanvas.Children.Clear();

        double w = TopologyCanvas.ActualWidth;
        double h = TopologyCanvas.ActualHeight;
        if (w < 160 || h < 80) return;

        // Responsive proportional layout that never clips even at 960px window width (~540px canvas width)
        double padX = Math.Clamp(w * 0.025, 8, 18);
        double usable = Math.Max(220, w - padX * 2);
        double targetGap = Math.Clamp(usable * 0.08, 20, 52);
        double nodesBudget = Math.Max(160, usable - targetGap * 2);

        double leftNodeW = Math.Clamp(nodesBudget * 0.28, 92, 150);
        double midNodeW = Math.Clamp(nodesBudget * 0.34, 108, 174);
        double rightNodeW = Math.Clamp(nodesBudget - leftNodeW - midNodeW, 108, 184);

        double actualGap = Math.Max(14, (w - padX * 2 - leftNodeW - midNodeW - rightNodeW) / 2.0);
        double leftX = padX;
        double midX = leftX + leftNodeW + actualGap;
        double rightX = midX + midNodeW + actualGap;
        double centerY = h / 2.0;

        bool allowMotion = !Win32WindowInterop.IsReducedMotionEnabled();

        // 1. Local Windows Node (Blue semantic)
        var localCard = BuildTopologyNode(
            "本机 Windows",
            Environment.MachineName,
            "BlueBrush",
            leftNodeW);
        Canvas.SetLeft(localCard, leftX);
        Canvas.SetTop(localCard, centerY - 26);

        // 2. Jump Host Node (Mint semantic)
        string jumpTitle = string.IsNullOrWhiteSpace(jump.DisplayName) ? "未命名跳板" : jump.DisplayName;
        string jumpSub = string.IsNullOrWhiteSpace(jump.Host) ? "等待填写地址" : $"{jump.Username}@{jump.Host}:{jump.Port}";
        var jumpCard = BuildTopologyNode(
            jumpTitle,
            jumpSub,
            "MintBrush",
            midNodeW);
        Canvas.SetLeft(jumpCard, midX);
        Canvas.SetTop(jumpCard, centerY - 26);

        // Link: Local -> Jump
        DrawCurvedArrow(
            new Point(leftX + leftNodeW, centerY),
            new Point(midX, centerY),
            "BlueBrush",
            animateFlow: allowMotion);

        // 3. Target Internal Servers (Copper / Mint semantic)
        if (linkedHosts.Count == 0)
        {
            var emptyNode = BuildTopologyNode(
                "暂未关联内网主机",
                "可在添加服务器时选择此跳板",
                "TextMutedBrush",
                rightNodeW,
                dashed: true);
            Canvas.SetLeft(emptyNode, rightX);
            Canvas.SetTop(emptyNode, centerY - 26);

            DrawCurvedArrow(
                new Point(midX + midNodeW, centerY),
                new Point(rightX, centerY),
                "TextMutedBrush",
                animateFlow: false);

            TopologyCanvas.Children.Add(emptyNode);
        }
        else
        {
            int visibleCount = Math.Min(linkedHosts.Count, 4);
            double nodeH = 34;
            double vGap = 7;
            double totalH = visibleCount * nodeH + (visibleCount - 1) * vGap;
            double startY = Math.Max(8, (h - totalH) / 2.0);

            for (int i = 0; i < visibleCount; i++)
            {
                var host = linkedHosts[i];
                double y = startY + i * (nodeH + vGap);
                double targetCenterY = y + nodeH / 2.0;

                bool isOverflowSlot = i == 3 && linkedHosts.Count > 4;
                string title = isOverflowSlot ? $"+{linkedHosts.Count - 3} 台更多内网主机" : host.DisplayName;
                string sub = isOverflowSlot
                    ? "点击左侧或工作台查看"
                    : $"{host.Server.Host}:{host.Server.Port}";
                string accent = isOverflowSlot ? "CopperBrush"
                    : host.HasAlert ? "CopperBrush"
                    : host.IsOnline ? "MintBrush" : "TextMutedBrush";

                DrawCurvedArrow(
                    new Point(midX + midNodeW, centerY),
                    new Point(rightX, targetCenterY),
                    accent,
                    animateFlow: allowMotion && host.IsOnline && !isOverflowSlot);

                var targetNode = BuildCompactTargetNode(title, sub, accent, rightNodeW, nodeH);
                Canvas.SetLeft(targetNode, rightX);
                Canvas.SetTop(targetNode, y);
                TopologyCanvas.Children.Add(targetNode);
            }
        }

        TopologyCanvas.Children.Add(localCard);
        TopologyCanvas.Children.Add(jumpCard);
    }

    private void DrawCurvedArrow(Point from, Point to, string brushKey, bool animateFlow)
    {
        double midX = (from.X + to.X) / 2.0;
        var fig = new PathFigure { StartPoint = from };
        fig.Segments.Add(new BezierSegment(
            new Point(midX, from.Y),
            new Point(midX, to.Y),
            new Point(to.X - 6, to.Y),
            true));

        var geo = new PathGeometry();
        geo.Figures.Add(fig);

        var path = new System.Windows.Shapes.Path
        {
            Data = geo,
            StrokeThickness = 1.6,
            StrokeDashArray = new DoubleCollection { 4, 3 }
        };
        path.SetResourceReference(Shape.StrokeProperty, brushKey);

        if (animateFlow)
        {
            var dashAnim = new DoubleAnimation
            {
                From = 14,
                To = 0,
                Duration = TimeSpan.FromMilliseconds(950),
                RepeatBehavior = RepeatBehavior.Forever
            };
            path.BeginAnimation(Shape.StrokeDashOffsetProperty, dashAnim);
            _animatedPaths.Add(path);
        }

        TopologyCanvas.Children.Add(path);

        // Arrowhead triangle at destination
        var arrow = new Polygon
        {
            Points = new PointCollection
            {
                new Point(to.X, to.Y),
                new Point(to.X - 7, to.Y - 4),
                new Point(to.X - 7, to.Y + 4)
            }
        };
        arrow.SetResourceReference(Shape.FillProperty, brushKey);
        TopologyCanvas.Children.Add(arrow);
    }

    private static Border BuildTopologyNode(string title, string subtitle, string accentKey, double width, bool dashed = false)
    {
        var border = new Border
        {
            Width = width,
            Height = 52,
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1.2),
            Padding = new Thickness(9, 7, 9, 7)
        };
        border.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        border.SetResourceReference(Border.BorderBrushProperty, accentKey);
        if (dashed)
        {
            border.Opacity = 0.72;
        }

        var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var dot = new Ellipse { Width = 7, Height = 7, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty, accentKey);
        Grid.SetColumn(dot, 0);
        top.Children.Add(dot);

        var t = new TextBlock { Text = title, FontSize = 11.5, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        t.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        Grid.SetColumn(t, 1);
        top.Children.Add(t);
        sp.Children.Add(top);

        var s = new TextBlock { Text = subtitle, FontSize = 10, Margin = new Thickness(13, 3, 0, 0), TextTrimming = TextTrimming.CharacterEllipsis };
        s.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        s.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        sp.Children.Add(s);

        border.Child = sp;
        return border;
    }

    private static Border BuildCompactTargetNode(string title, string subtitle, string accentKey, double width, double height)
    {
        var border = new Border
        {
            Width = width,
            Height = height,
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(8, 4, 8, 4)
        };
        border.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        border.SetResourceReference(Border.BorderBrushProperty, accentKey);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var dot = new Ellipse { Width = 6, Height = 6, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty, accentKey);
        Grid.SetColumn(dot, 0);
        grid.Children.Add(dot);

        var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var t = new TextBlock { Text = title, FontSize = 11, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        t.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        var s = new TextBlock { Text = subtitle, FontSize = 9.5, TextTrimming = TextTrimming.CharacterEllipsis };
        s.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        s.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        sp.Children.Add(t);
        sp.Children.Add(s);
        Grid.SetColumn(sp, 1);
        grid.Children.Add(sp);

        border.Child = grid;
        return border;
    }

    private void OnNewJumpClick(object sender, RoutedEventArgs e)
    {
        StartNewDraft();
        NameBox.Focus();
    }

    private void OnFieldEdited(object sender, TextChangedEventArgs e)
    {
        if (_suppressFormEvents) return;
        ValidationMessageText.Visibility = Visibility.Collapsed;
        UpdateGuardAndTopology();
    }

    private void OnAuthSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressFormEvents || IdentityFileRow is null) return;
        IdentityFileRow.Visibility = AuthCombo.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnBrowseKeyClick(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Title = "选择跳板 SSH 私钥文件",
            Filter = "私钥文件 (*)|*|PEM / KEY (*.pem;*.key)|*.pem;*.key"
        };

        string sshDir = System.IO.Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".ssh");
        if (Directory.Exists(sshDir))
        {
            dialog.InitialDirectory = sshDir;
        }

        var owner = Window.GetWindow(this);
        bool? picked = owner is not null ? dialog.ShowDialog(owner) : dialog.ShowDialog();
        if (picked == true)
        {
            IdentityFileBox.Text = dialog.FileName;
        }
    }

    private async void OnSaveJumpClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        if (!TryBuildDraftFromForm(out var draft, out string? validationError))
        {
            ValidationMessageText.Text = validationError ?? "跳板配置无效。";
            ValidationMessageText.Visibility = Visibility.Visible;
            return;
        }

        ValidationMessageText.Visibility = Visibility.Collapsed;
        BtnSaveJump.IsEnabled = false;
        try
        {
            await _bridge.SaveJumpChannelAsync(draft);
            _isCreatingNew = false;
            _selectedChannelId = draft.Id;
            FormHeaderText.Text = $"编辑跳板 · {draft.DisplayName}";
            FormDraftBadge.Text = "已保存";
            ClearPendingConfirmation();
            RebuildJumpList();
            UpdateGuardAndTopology();
        }
        catch (Exception ex)
        {
            ValidationMessageText.Text = $"保存跳板配置失败：{ex.Message}";
            ValidationMessageText.Visibility = Visibility.Visible;
        }
        finally
        {
            BtnSaveJump.IsEnabled = true;
        }
    }

    private async void OnTestJumpClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        if (!TryBuildDraftFromForm(out var draft, out string? validationError))
        {
            ShowTestResult(validationError ?? "请先修正跳板配置后再测试。", success: false);
            return;
        }

        BtnTestJump.IsEnabled = false;
        BtnTestJump.Content = "测试连接中...";
        try
        {
            var (success, message) = await _bridge.TestJumpChannelAsync(draft);
            ShowTestResult(message, success);
        }
        catch (Exception ex)
        {
            ShowTestResult($"跳板认证测试异常：{ex.Message}", success: false);
        }
        finally
        {
            BtnTestJump.Content = "立即测试跳板认证";
            BtnTestJump.IsEnabled = true;
        }
    }

    private void ShowTestResult(string message, bool success)
    {
        TestResultBanner.Visibility = Visibility.Visible;
        TestResultText.Text = (success ? "✓ " : "✕ ") + message;
        TestResultBanner.SetResourceReference(Border.BackgroundProperty, success ? "MintSoftBrush" : "CoralSoftBrush");
        TestResultBanner.SetResourceReference(Border.BorderBrushProperty, success ? "MintBrush" : "CoralBrush");
        TestResultText.SetResourceReference(TextBlock.ForegroundProperty, success ? "MintBrush" : "CoralBrush");
    }

    private void RequestInlineConfirmation(PendingSecurityAction action, JumpChannel channel, string prompt, string confirmLabel)
    {
        _pendingAction = action;
        _pendingTargetChannel = channel;
        ConfirmActionText.Text = prompt;
        BtnConfirmActionProceed.Content = confirmLabel;
        ConfirmActionBanner.Visibility = Visibility.Visible;
    }

    private void ClearPendingConfirmation()
    {
        _pendingAction = PendingSecurityAction.None;
        _pendingTargetChannel = null;
        if (ConfirmActionBanner is not null)
        {
            ConfirmActionBanner.Visibility = Visibility.Collapsed;
        }
    }

    private void OnResetTrustClick(object sender, RoutedEventArgs e)
    {
        var persisted = GetSelectedPersistedChannel();
        if (persisted is null) return;

        RequestInlineConfirmation(
            PendingSecurityAction.ResetTrust,
            persisted,
            $"确认重置已保存跳板「{persisted.DisplayName}」({persisted.Host}:{persisted.Port}) 的已知 SSH 主机指纹？下次连接将重新提示核对。",
            "确认重置");
    }

    private void OnForgetCredentialsClick(object sender, RoutedEventArgs e)
    {
        var persisted = GetSelectedPersistedChannel();
        if (persisted is null) return;

        RequestInlineConfirmation(
            PendingSecurityAction.ForgetCredentials,
            persisted,
            $"确认从 Windows 凭据管理器清除已保存跳板「{persisted.DisplayName}」({persisted.Username}@{persisted.Host}:{persisted.Port}) 的缓存密码与口令？",
            "确认清除");
    }

    private void OnDeleteJumpClick(object sender, RoutedEventArgs e)
    {
        var persisted = GetSelectedPersistedChannel();
        if (persisted is null) return;
        if (GetLinkedHosts(persisted.Id).Count > 0) return;

        RequestInlineConfirmation(
            PendingSecurityAction.DeleteChannel,
            persisted,
            $"确认永久删除跳板通道「{persisted.DisplayName}」({persisted.Host}:{persisted.Port})？此操作不可撤销。",
            "确认删除");
    }

    private void OnCancelConfirmActionClick(object sender, RoutedEventArgs e)
    {
        ClearPendingConfirmation();
    }

    private async void OnConfirmActionProceedClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null || _pendingTargetChannel is null || _pendingAction == PendingSecurityAction.None)
        {
            ClearPendingConfirmation();
            return;
        }

        var action = _pendingAction;
        var target = _pendingTargetChannel;
        BtnConfirmActionProceed.IsEnabled = false;
        try
        {
            switch (action)
            {
                case PendingSecurityAction.ResetTrust:
                    await _bridge.ResetJumpTrustAsync(target);
                    ShowTestResult($"已重置跳板 {target.Host}:{target.Port} 的已知主机指纹。", true);
                    break;
                case PendingSecurityAction.ForgetCredentials:
                    await _bridge.ForgetJumpCredentialsAsync(target);
                    ShowTestResult($"已从 Windows 凭据管理器清除跳板「{target.DisplayName}」的缓存凭据。", true);
                    break;
                case PendingSecurityAction.DeleteChannel:
                    if (GetLinkedHosts(target.Id).Count > 0)
                    {
                        ShowTestResult("该跳板仍有关联服务器，已取消删除。", false);
                    }
                    else
                    {
                        await _bridge.DeleteJumpChannelAsync(target.Id);
                        ShowTestResult($"已删除跳板「{target.DisplayName}」。", true);
                    }
                    break;
            }
        }
        catch (Exception ex)
        {
            ShowTestResult($"执行安全操作失败：{ex.Message}", false);
        }
        finally
        {
            BtnConfirmActionProceed.IsEnabled = true;
            ClearPendingConfirmation();
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.JumpChannels.CollectionChanged -= OnCollectionsChanged;
            _bridge.Hosts.CollectionChanged -= OnCollectionsChanged;
            _bridge.JumpChannels.CollectionChanged += OnCollectionsChanged;
            _bridge.Hosts.CollectionChanged += OnCollectionsChanged;

            if (!_isCreatingNew && (_selectedChannelId is null || _bridge.JumpChannels.All(c => c.Id != _selectedChannelId)))
            {
                if (_bridge.JumpChannels.Count > 0)
                {
                    SelectChannel(_bridge.JumpChannels[0]);
                }
                else
                {
                    StartNewDraft();
                }
            }
            else
            {
                RebuildJumpList();
                UpdateGuardAndTopology();
            }
        }
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        StopTopologyAnimations();
        ClearPendingConfirmation();
        if (_bridge is not null)
        {
            _bridge.JumpChannels.CollectionChanged -= OnCollectionsChanged;
            _bridge.Hosts.CollectionChanged -= OnCollectionsChanged;
        }
    }
}
