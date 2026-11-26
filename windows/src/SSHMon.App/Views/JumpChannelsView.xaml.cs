using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using Microsoft.Win32;
using SSHMon.App.ViewModels;
using SSHMon.Core.Models;

namespace SSHMon.App.Views;

/// <summary>
/// Master-Detail Jump Channels (ProxyJump) management view featuring a dynamic WPF Canvas/Path topology diagram,
/// live independent auth test, host-key trust reset, credential cleanup, and guarded deletion.
/// </summary>
public partial class JumpChannelsView : UserControl
{
    private IAppShellBridge? _bridge;
    private Guid? _selectedChannelId;
    private bool _isCreatingNew;
    private bool _suppressFormEvents;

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
            }

            if (!isSelected)
            {
                row.MouseEnter += (_, _) => row.SetResourceReference(Border.BackgroundProperty, "HoverBrush");
                row.MouseLeave += (_, _) => row.Background = Brushes.Transparent;
            }

            row.MouseLeftButtonUp += (_, _) => SelectChannel(ch);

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

    private JumpChannel BuildDraftFromForm()
    {
        int port = int.TryParse(PortBox.Text.Trim(), out int p) ? p : 22;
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
        var draft = BuildDraftFromForm();
        var linked = _isCreatingNew ? [] : GetLinkedHosts(draft.Id);

        TopologySubtitleText.Text = $"{linked.Count} 台关联内网服务器";

        BtnResetTrust.IsEnabled = !_isCreatingNew;
        BtnForgetCreds.IsEnabled = !_isCreatingNew;

        if (_isCreatingNew)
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
            DeleteBlockedText.Text = $"⚠ 当前有 {linked.Count} 台服务器正在使用此跳板（{names}），请先在服务器配置中解除关联后再删除。";
        }
        else
        {
            BtnDeleteJump.IsEnabled = true;
            DeleteBlockedHint.Visibility = Visibility.Collapsed;
        }

        RenderTopologyCanvas(draft, linked);
    }

    private void OnTopologyCanvasSizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateGuardAndTopology();
    }

    private void RenderTopologyCanvas(JumpChannel jump, List<IHostCardState> linkedHosts)
    {
        TopologyCanvas.Children.Clear();
        double w = TopologyCanvas.ActualWidth;
        double h = TopologyCanvas.ActualHeight;
        if (w < 120 || h < 80) return;

        double leftNodeW = 148;
        double midNodeW = 172;
        double rightNodeW = 176;

        double leftX = 18;
        double rightX = Math.Max(leftX + leftNodeW + midNodeW + 72, w - rightNodeW - 18);
        double midX = (leftX + leftNodeW + rightX - midNodeW) / 2.0;
        double centerY = h / 2.0;

        // 1. Local Windows Node (Blue semantic)
        var localCard = BuildTopologyNode(
            "本机 Windows",
            Environment.MachineName,
            "BlueBrush",
            "BlueSoftBrush",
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
            "MintSoftBrush",
            midNodeW);
        Canvas.SetLeft(jumpCard, midX);
        Canvas.SetTop(jumpCard, centerY - 26);

        // Animated link: Local -> Jump
        DrawCurvedArrow(
            new Point(leftX + leftNodeW, centerY),
            new Point(midX, centerY),
            "BlueBrush",
            animateFlow: true);

        // 3. Target Internal Servers (Copper / Mint semantic)
        if (linkedHosts.Count == 0)
        {
            var emptyNode = BuildTopologyNode(
                "暂未关联内网主机",
                "可在添加服务器时选择此跳板",
                "TextMutedBrush",
                "CardElevatedBrush",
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
            double gap = 7;
            double totalH = visibleCount * nodeH + (visibleCount - 1) * gap;
            double startY = Math.Max(8, (h - totalH) / 2.0);

            for (int i = 0; i < visibleCount; i++)
            {
                var host = linkedHosts[i];
                double y = startY + i * (nodeH + gap);
                double targetCenterY = y + nodeH / 2.0;

                bool isOverflowSlot = i == 3 && linkedHosts.Count > 4;
                string title = isOverflowSlot ? $"+{linkedHosts.Count - 3} 台更多内网主机" : host.DisplayName;
                string sub = isOverflowSlot
                    ? "点击左侧或工作台查看"
                    : $"{host.Server.Host}:{host.Server.Port}";
                string accent = isOverflowSlot ? "CopperBrush"
                    : host.HasAlert ? "CopperBrush"
                    : host.IsOnline ? "MintBrush" : "TextMutedBrush";
                string soft = isOverflowSlot ? "CopperSoftBrush"
                    : host.HasAlert ? "CopperSoftBrush"
                    : host.IsOnline ? "MintSoftBrush" : "CardElevatedBrush";

                DrawCurvedArrow(
                    new Point(midX + midNodeW, centerY),
                    new Point(rightX, targetCenterY),
                    accent,
                    animateFlow: host.IsOnline && !isOverflowSlot);

                var targetNode = BuildCompactTargetNode(title, sub, accent, soft, rightNodeW, nodeH);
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

        var path = new Path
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

    private static Border BuildTopologyNode(string title, string subtitle, string accentKey, string softKey, double width, bool dashed = false)
    {
        var border = new Border
        {
            Width = width,
            Height = 52,
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1.2),
            Padding = new Thickness(10, 7, 10, 7)
        };
        border.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        border.SetResourceReference(Border.BorderBrushProperty, accentKey);
        if (dashed)
        {
            border.Opacity = 0.72;
        }

        var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var top = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var dot = new Ellipse { Width = 7, Height = 7, Margin = new Thickness(0, 0, 6, 0) };
        dot.SetResourceReference(Shape.FillProperty, accentKey);
        top.Children.Add(dot);

        var t = new TextBlock { Text = title, FontSize = 11.5, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = width - 34 };
        t.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        top.Children.Add(t);
        sp.Children.Add(top);

        var s = new TextBlock { Text = subtitle, FontSize = 10, Margin = new Thickness(13, 3, 0, 0), TextTrimming = TextTrimming.CharacterEllipsis };
        s.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        s.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        sp.Children.Add(s);

        border.Child = sp;
        return border;
    }

    private static Border BuildCompactTargetNode(string title, string subtitle, string accentKey, string softKey, double width, double height)
    {
        var border = new Border
        {
            Width = width,
            Height = height,
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(9, 4, 9, 4)
        };
        border.SetResourceReference(Border.BackgroundProperty, "CardBrush");
        border.SetResourceReference(Border.BorderBrushProperty, accentKey);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var dot = new Ellipse { Width = 6, Height = 6, Margin = new Thickness(0, 0, 7, 0), VerticalAlignment = VerticalAlignment.Center };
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
        if (dialog.ShowDialog() == true)
        {
            IdentityFileBox.Text = dialog.FileName;
        }
    }

    private async void OnSaveJumpClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        var draft = BuildDraftFromForm();
        string? validationError = draft.Validate();
        if (validationError is not null)
        {
            ValidationMessageText.Text = validationError;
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
            RebuildJumpList();
            UpdateGuardAndTopology();
        }
        finally
        {
            BtnSaveJump.IsEnabled = true;
        }
    }

    private async void OnTestJumpClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        var draft = BuildDraftFromForm();
        string? validationError = draft.Validate();
        if (validationError is not null)
        {
            ShowTestResult(validationError, success: false);
            return;
        }

        BtnTestJump.IsEnabled = false;
        BtnTestJump.Content = "测试连接中...";
        try
        {
            var (success, message) = await _bridge.TestJumpChannelAsync(draft);
            ShowTestResult(message, success);
        }
        finally
        {
            BtnTestJump.Content = "▶ 立即测试跳板认证";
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

    private async void OnResetTrustClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null || _isCreatingNew) return;
        var draft = BuildDraftFromForm();
        await _bridge.ResetJumpTrustAsync(draft);
        ShowTestResult($"已重置跳板 {draft.Host}:{draft.Port} 的已知主机指纹。", true);
    }

    private async void OnForgetCredentialsClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null || _isCreatingNew) return;
        var draft = BuildDraftFromForm();
        await _bridge.ForgetJumpCredentialsAsync(draft);
        ShowTestResult($"已从 Windows 凭据管理器清除跳板「{draft.DisplayName}」的缓存密码。", true);
    }

    private async void OnDeleteJumpClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null || _isCreatingNew || !_selectedChannelId.HasValue) return;
        if (GetLinkedHosts(_selectedChannelId.Value).Count > 0) return;

        await _bridge.DeleteJumpChannelAsync(_selectedChannelId.Value);
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.JumpChannels.CollectionChanged -= OnCollectionsChanged;
            _bridge.Hosts.CollectionChanged -= OnCollectionsChanged;
        }
    }
}
