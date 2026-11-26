using System;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using SSHMon.App.ViewModels;
using SSHMon.Core.Mesh;
using SSHMon.Core.Security;

namespace SSHMon.App.Views;

/// <summary>
/// Flagship Win11 SettingsCard Mesh network management view.
/// Features local node hero / login card, 3 Pivot sub-tabs (Devices, Windows Hello Policy, Shares &amp; Grants).
/// </summary>
public partial class MeshNetworkView : UserControl
{
    private IAppShellBridge? _bridge;
    private bool _policyUnlocked;
    private bool _suppressNetPrefClicks;
    private string? _latestGeneratedCode;
    private string? _latestGeneratedDeepLink;

    public MeshNetworkView()
    {
        InitializeComponent();
        AuthDeviceNameBox.Text = Environment.MachineName;
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    public MeshNetworkView(IAppShellBridge bridge) : this()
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

        if (_bridge.IsDemoMode)
        {
            _policyUnlocked = true;
        }

        RefreshAll();
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(IAppShellBridge.MeshStatus)
            or nameof(IAppShellBridge.PreventSleepEnabled)
            or nameof(IAppShellBridge.IsDemoMode)
            or "")
        {
            Dispatcher.BeginInvoke(RefreshAll);
        }
    }

    private void RefreshAll()
    {
        if (_bridge is null) return;

        var status = _bridge.MeshStatus;
        bool loggedIn = status is { LoggedIn: true };

        LoggedInHeroCard.Visibility = loggedIn ? Visibility.Visible : Visibility.Collapsed;
        LoggedOutAuthCard.Visibility = loggedIn ? Visibility.Collapsed : Visibility.Visible;

        if (loggedIn && status is not null)
        {
            HeroNodeName.Text = string.IsNullOrWhiteSpace(Environment.MachineName) ? status.SelfNodeId : Environment.MachineName;
            HeroSignalBadge.Text = status.SignalConnected ? "已接入信令网络" : "信令重连中";
            HeroStatusDot.SetResourceReference(Shape.FillProperty, status.SignalConnected ? "MintBrush" : "CopperBrush");
            HeroPulseRing.SetResourceReference(Shape.FillProperty, status.SignalConnected ? "MintSoftBrush" : "CopperSoftBrush");

            HeroNatText.Text = status.SelfNatType.GetDisplayTitle();
            HeroUserText.Text = status.User?.Username ?? "-";
            HeroNodeIdText.Text = string.IsNullOrWhiteSpace(status.SelfNodeId) ? "-" : status.SelfNodeId;
            HeroVersionText.Text = string.IsNullOrWhiteSpace(status.Version) ? "sshmon-netd" : $"v{status.Version}";
            HeroUdpRelayBadge.Visibility = status.UdpRelayActive ? Visibility.Visible : Visibility.Collapsed;

            if (!string.IsNullOrWhiteSpace(status.PortMapStatus))
            {
                HeroPortMapText.Text = status.PortMapStatus;
                HeroPortMapPill.Visibility = Visibility.Visible;
            }
            else
            {
                HeroPortMapPill.Visibility = Visibility.Collapsed;
            }
        }
        else if (status is not null && !string.IsNullOrWhiteSpace(status.ServerUrl))
        {
            AuthServerUrlBox.Text = status.ServerUrl;
        }

        SyncPolicyControls(status);
        RebuildPeersList(status);
        RebuildSharesAndGrants(status);
    }

    private void SyncPolicyControls(MeshDaemonStatus? status)
    {
        var policy = status?.SelfPolicy ?? new MeshNodeSelfPolicy();

        PolicyMetricsToggle.IsChecked = policy.AllowHostMetrics;
        PolicyPtyToggle.IsChecked = policy.AllowHostPty;
        PolicyConnectorToggle.IsChecked = policy.ActAsConnector;
        PolicyPreventSleepToggle.IsChecked = _bridge?.PreventSleepEnabled == true;

        int modeIndex = policy.SubnetPolicy.Mode switch
        {
            MeshSubnetMode.LanAuto => 1,
            MeshSubnetMode.CustomList => 2,
            _ => 0
        };
        SubnetModeCombo.SelectedIndex = modeIndex;
        SubnetRulesBox.Text = MeshSubnetPolicy.FormatRules(policy.SubnetPolicy.AllowedRules);

        var netPrefs = status?.NetPrefs ?? new MeshNetPreferences();
        _suppressNetPrefClicks = true;
        try
        {
            NetPrefBypassTunToggle.IsChecked = netPrefs.BypassTun;
            NetPrefPortMapToggle.IsChecked = netPrefs.EnablePortMap;
            NetPrefPublicStunToggle.IsChecked = netPrefs.EnablePublicStun;
            NetPrefDirectOnlyToggle.IsChecked = netPrefs.DirectOnly;
        }
        finally
        {
            _suppressNetPrefClicks = false;
        }

        ApplyPolicyLockVisuals();
    }

    private void ApplyPolicyLockVisuals()
    {
        bool unlocked = _policyUnlocked;

        HelloStatusPillText.Text = unlocked ? "已通过验证" : "已锁定";
        HelloStatusPillText.SetResourceReference(TextBlock.ForegroundProperty, unlocked ? "MintBrush" : "CopperBrush");
        BtnUnlockHello.Content = unlocked ? "重新锁定" : "验证身份并解锁";

        PolicyMetricsToggle.IsEnabled = unlocked;
        PolicyPtyToggle.IsEnabled = unlocked;
        PolicyConnectorToggle.IsEnabled = unlocked;
        SubnetModeCombo.IsEnabled = unlocked && PolicyConnectorToggle.IsChecked == true;
        SubnetRulesBox.IsEnabled = unlocked && PolicyConnectorToggle.IsChecked == true && SubnetModeCombo.SelectedIndex == 2;
        BtnSavePolicy.IsEnabled = unlocked;
    }

    private void RebuildPeersList(MeshDaemonStatus? status)
    {
        PeersListPanel.Children.Clear();
        var peers = status?.Peers;
        if (peers is null || peers.Count == 0)
        {
            PeersSectionHeader.Text = "组网设备列表 (0)";
            PeersEmptyCard.Visibility = Visibility.Visible;
            return;
        }

        PeersEmptyCard.Visibility = Visibility.Collapsed;
        int onlineCount = peers.Count(p => p.Node.Online);
        PeersSectionHeader.Text = $"组网设备列表 ({onlineCount}/{peers.Count} 在线)";

        foreach (var peer in peers)
        {
            PeersListPanel.Children.Add(BuildPeerRowCard(peer));
        }
    }

    private Border BuildPeerRowCard(MeshPeerRuntimeStatus peer)
    {
        var card = new Border
        {
            Margin = new Thickness(0, 0, 0, 9),
            Padding = new Thickness(16, 13, 16, 13)
        };
        card.SetResourceReference(StyleProperty, "SettingsCardStyle");

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Left details
        var left = new StackPanel();
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var dot = new Ellipse { Width = 8, Height = 8, Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty,
            peer.KeyConflict ? "CoralBrush"
            : !peer.Node.Online ? "TextMutedBrush"
            : peer.LinkType == MeshLinkType.Direct ? "MintBrush" : "CopperBrush");
        titleRow.Children.Add(dot);

        var nameText = new TextBlock
        {
            Text = peer.Node.DisplayName,
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        };
        nameText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        titleRow.Children.Add(nameText);

        if (!string.IsNullOrWhiteSpace(peer.Node.OsType))
        {
            titleRow.Children.Add(CreatePillBadge(peer.Node.OsType, "CardElevatedBrush", "TextSecondaryBrush"));
        }

        if (peer.Node.IsSharedWithMe)
        {
            titleRow.Children.Add(CreatePillBadge($"共享自 {peer.Node.OwnerUsername}", "BlueSoftBrush", "BlueBrush"));
        }

        if (peer.KeyConflict)
        {
            titleRow.Children.Add(CreatePillBadge("⚠ 公钥冲突", "CoralSoftBrush", "CoralBrush"));
        }

        left.Children.Add(titleRow);

        // Link status & capability badges row
        var tagsRow = new WrapPanel { Margin = new Thickness(16, 7, 0, 0) };

        string linkLabel = peer.LinkType switch
        {
            MeshLinkType.Direct => peer.RttMillis > 0 ? $"P2P 直连 · {peer.RttMillis}ms" : "P2P 直连",
            MeshLinkType.Relay => peer.RttMillis > 0 ? $"中继 Relay · {peer.RttMillis}ms" : "中继 Relay",
            _ => peer.Node.Online ? "待建立通道" : "离线"
        };
        string linkBg = peer.LinkType == MeshLinkType.Direct ? "MintSoftBrush"
            : peer.LinkType == MeshLinkType.Relay ? "CopperSoftBrush" : "CardElevatedBrush";
        string linkFg = peer.LinkType == MeshLinkType.Direct ? "MintBrush"
            : peer.LinkType == MeshLinkType.Relay ? "CopperBrush" : "TextMutedBrush";

        tagsRow.Children.Add(CreatePillBadge(linkLabel, linkBg, linkFg, first: true));

        if (peer.Node.AllowHostMetrics)
        {
            tagsRow.Children.Add(CreatePillBadge("指标采集", "CardElevatedBrush", "TextSecondaryBrush"));
        }
        if (peer.Node.AllowHostPty)
        {
            tagsRow.Children.Add(CreatePillBadge("免 sshd 终端", "MintSoftBrush", "MintBrush"));
        }
        if (peer.Node.CanActAsSubnetEntry)
        {
            tagsRow.Children.Add(CreatePillBadge("内网入口", "BlueSoftBrush", "BlueBrush"));
        }

        left.Children.Add(tagsRow);
        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        // Right action buttons
        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        if (peer.LinkType == MeshLinkType.Relay && peer.Node.Online)
        {
            var btnUpgrade = new Button { Content = "升级直连", Margin = new Thickness(0, 0, 6, 0), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
            btnUpgrade.SetResourceReference(StyleProperty, "OutlineButtonStyle");
            btnUpgrade.SetResourceReference(ForegroundProperty, "MintBrush");
            btnUpgrade.ToolTip = "立即触发 P2P 并发打洞，成功后 0ms 无感热切至直连";
            btnUpgrade.Click += async (_, _) =>
            {
                if (_bridge is null) return;
                btnUpgrade.IsEnabled = false;
                btnUpgrade.Content = "打洞中...";
                try
                {
                    var (ok, msg) = await _bridge.UpgradeMeshPeerDirectAsync(peer.Id);
                    ShowFeedback(msg, ok);
                }
                finally
                {
                    btnUpgrade.Content = "升级直连";
                    btnUpgrade.IsEnabled = true;
                }
            };
            actions.Children.Add(btnUpgrade);
        }

        var btnPing = new Button { Content = "测速", Margin = new Thickness(0, 0, 6, 0), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
        btnPing.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnPing.Click += async (_, _) =>
        {
            if (_bridge is null) return;
            btnPing.IsEnabled = false;
            btnPing.Content = "测速中...";
            try
            {
                var (ok, msg) = await _bridge.PingMeshPeerAsync(peer.Id);
                ShowFeedback(msg, ok);
            }
            finally
            {
                btnPing.Content = "测速";
                btnPing.IsEnabled = true;
            }
        };

        var btnAddSelf = new Button { Content = "加入监控", Margin = new Thickness(0, 0, 6, 0), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
        btnAddSelf.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnAddSelf.Click += (_, _) =>
        {
            _bridge?.AddPeerSelfAsServer(peer);
            ShowFeedback($"已将对端节点「{peer.Node.DisplayName}」加入监控列表。", true);
        };

        var btnSubnet = new Button
        {
            Content = "经此连内网",
            Padding = new Thickness(10, 5, 10, 5),
            FontSize = 11.5,
            IsEnabled = peer.Node.CanActAsSubnetEntry,
            ToolTip = peer.Node.CanActAsSubnetEntry ? "经由此节点添加局域网内的 SSH 服务器" : "对端未开启内网连接器权限"
        };
        btnSubnet.SetResourceReference(StyleProperty, "AccentButtonStyle");
        btnSubnet.Click += (_, _) => _bridge?.BeginAddServerViaPeer(peer.Id);

        actions.Children.Add(btnPing);
        actions.Children.Add(btnAddSelf);
        actions.Children.Add(btnSubnet);

        Grid.SetColumn(actions, 1);
        grid.Children.Add(actions);

        card.Child = grid;
        return card;
    }

    private void RebuildSharesAndGrants(MeshDaemonStatus? status)
    {
        MySharesPanel.Children.Clear();
        ReceivedGrantsPanel.Children.Clear();

        var myShares = status?.MyShares;
        if (myShares is null || myShares.Count == 0)
        {
            MySharesPanel.Children.Add(CreateEmptyInlineNotice("暂无发出的共享码。"));
        }
        else
        {
            foreach (var share in myShares)
            {
                MySharesPanel.Children.Add(BuildShareRow(share, status?.ServerUrl));
            }
        }

        var grants = status?.ReceivedGrants;
        if (grants is null || grants.Count == 0)
        {
            ReceivedGrantsPanel.Children.Add(CreateEmptyInlineNotice("暂无收到的他人授权。"));
        }
        else
        {
            foreach (var grant in grants)
            {
                ReceivedGrantsPanel.Children.Add(BuildGrantRow(grant));
            }
        }
    }

    private Border BuildShareRow(MeshShareCodeInfo share, string? serverUrl)
    {
        var card = new Border { Margin = new Thickness(0, 0, 0, 8), Padding = new Thickness(14, 11, 14, 11) };
        card.SetResourceReference(StyleProperty, "SettingsCardStyle");

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var left = new StackPanel();
        var top = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var codeTxt = new TextBlock { Text = share.Code, FontSize = 14, FontWeight = FontWeights.Bold };
        codeTxt.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        codeTxt.SetResourceReference(TextBlock.ForegroundProperty, "MintBrush");
        top.Children.Add(codeTxt);

        top.Children.Add(CreatePillBadge($"已用 {share.UsedCount}/{share.MaxUses}", "CardElevatedBrush", "TextSecondaryBrush"));
        if (share.AllowHostMetrics) top.Children.Add(CreatePillBadge("指标", "CardElevatedBrush", "TextSecondaryBrush"));
        if (share.AllowHostPty) top.Children.Add(CreatePillBadge("终端", "MintSoftBrush", "MintBrush"));
        if (share.SubnetPolicy.Mode != MeshSubnetMode.None) top.Children.Add(CreatePillBadge("内网", "BlueSoftBrush", "BlueBrush"));

        left.Children.Add(top);

        string deepLink = string.IsNullOrWhiteSpace(share.ShareUrl)
            ? BuildDeepLink(share.Code, serverUrl)
            : share.ShareUrl;
        var sub = new TextBlock
        {
            Text = $"{share.NodeName} · {deepLink}",
            FontSize = 11,
            Margin = new Thickness(0, 4, 0, 0),
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        sub.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        left.Children.Add(sub);

        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var btnCopy = new Button { Content = "复制深链", Margin = new Thickness(0, 0, 6, 0), Padding = new Thickness(9, 4, 9, 4), FontSize = 11 };
        btnCopy.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnCopy.Click += (_, _) =>
        {
            Clipboard.SetText(deepLink);
            ShowFeedback($"已复制深链：{deepLink}", true);
        };

        var btnRevoke = new Button { Content = "吊销", Padding = new Thickness(9, 4, 9, 4), FontSize = 11 };
        btnRevoke.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnRevoke.SetResourceReference(Control.ForegroundProperty, "CoralBrush");
        btnRevoke.Click += async (_, _) =>
        {
            if (_bridge is null) return;
            var (ok, msg) = await _bridge.RevokeMeshShareOrGrantAsync(share.Id, isGrant: false);
            ShowFeedback(msg, ok);
        };

        actions.Children.Add(btnCopy);
        actions.Children.Add(btnRevoke);
        Grid.SetColumn(actions, 1);
        grid.Children.Add(actions);

        card.Child = grid;
        return card;
    }

    private Border BuildGrantRow(MeshShareGrantInfo grant)
    {
        var card = new Border { Margin = new Thickness(0, 0, 0, 8), Padding = new Thickness(14, 11, 14, 11) };
        card.SetResourceReference(StyleProperty, "SettingsCardStyle");

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var left = new StackPanel();
        var top = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        var name = new TextBlock { Text = string.IsNullOrWhiteSpace(grant.NodeName) ? grant.NodeId : grant.NodeName, FontSize = 13, FontWeight = FontWeights.SemiBold };
        name.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        top.Children.Add(name);

        top.Children.Add(CreatePillBadge($"来自 {grant.OwnerUsername}", "BlueSoftBrush", "BlueBrush"));
        if (grant.AllowHostPty) top.Children.Add(CreatePillBadge("免 sshd 终端", "MintSoftBrush", "MintBrush"));
        left.Children.Add(top);

        var meta = new TextBlock { Text = $"授权码 {grant.Code} · 节点 {grant.NodeId}", FontSize = 11, Margin = new Thickness(0, 4, 0, 0) };
        meta.SetResourceReference(TextBlock.FontFamilyProperty, "MonoFont");
        meta.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        left.Children.Add(meta);

        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        var btnRevoke = new Button { Content = "移除授权", Padding = new Thickness(9, 4, 9, 4), FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
        btnRevoke.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnRevoke.SetResourceReference(Control.ForegroundProperty, "CoralBrush");
        btnRevoke.Click += async (_, _) =>
        {
            if (_bridge is null) return;
            var (ok, msg) = await _bridge.RevokeMeshShareOrGrantAsync(grant.Id, isGrant: true);
            ShowFeedback(msg, ok);
        };
        Grid.SetColumn(btnRevoke, 1);
        grid.Children.Add(btnRevoke);

        card.Child = grid;
        return card;
    }

    private static Border CreatePillBadge(string text, string bgKey, string fgKey, bool first = false)
    {
        var border = new Border
        {
            Margin = new Thickness(first ? 0 : 6, 0, 0, 3),
            Padding = new Thickness(7, 2, 7, 2),
            CornerRadius = new CornerRadius(5)
        };
        border.SetResourceReference(Border.BackgroundProperty, bgKey);

        var tb = new TextBlock { Text = text, FontSize = 10.5, FontWeight = FontWeights.SemiBold };
        tb.SetResourceReference(TextBlock.ForegroundProperty, fgKey);
        border.Child = tb;
        return border;
    }

    private static Border CreateEmptyInlineNotice(string message)
    {
        var b = new Border { Padding = new Thickness(14, 14, 14, 14) };
        b.SetResourceReference(StyleProperty, "SettingsCardStyle");
        var tb = new TextBlock { Text = message, FontSize = 12 };
        tb.SetResourceReference(TextBlock.ForegroundProperty, "TextMutedBrush");
        b.Child = tb;
        return b;
    }

    private static string BuildDeepLink(string code, string? serverUrl)
    {
        string cleanServer = string.IsNullOrWhiteSpace(serverUrl) ? "https://mesh.sshmon.app" : serverUrl.Trim();
        return $"sshmon://share/{code}?server={Uri.EscapeDataString(cleanServer)}";
    }

    private void ShowFeedback(string message, bool isSuccess)
    {
        FeedbackBanner.Visibility = Visibility.Visible;
        FeedbackText.Text = message;
        FeedbackBanner.SetResourceReference(Border.BackgroundProperty, isSuccess ? "MintSoftBrush" : "CoralSoftBrush");
        FeedbackBanner.SetResourceReference(Border.BorderBrushProperty, isSuccess ? "MintBrush" : "CoralBrush");
        FeedbackText.SetResourceReference(TextBlock.ForegroundProperty, isSuccess ? "MintBrush" : "CoralBrush");
    }

    private void OnDismissFeedbackClick(object sender, RoutedEventArgs e)
    {
        FeedbackBanner.Visibility = Visibility.Collapsed;
    }

    private void OnPivotChanged(object sender, RoutedEventArgs e)
    {
        if (TabDevicesPanel is null) return;
        TabDevicesPanel.Visibility = PivotDevices.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        TabPolicyPanel.Visibility = PivotPolicy.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        TabSharesPanel.Visibility = PivotShares.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnAuthModeChanged(object sender, RoutedEventArgs e)
    {
        if (AuthSubmitBtn is null) return;
        AuthSubmitBtn.Content = AuthModeRegister.IsChecked == true ? "注册并加入组网" : "登录并加入组网";
    }

    private async void OnAuthSubmitClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        string serverUrl = AuthServerUrlBox.Text.Trim();
        string username = AuthUsernameBox.Text.Trim();
        string password = AuthPasswordBox.Password;
        string? totp = string.IsNullOrWhiteSpace(AuthTotpBox.Text) ? null : AuthTotpBox.Text.Trim();
        string deviceName = string.IsNullOrWhiteSpace(AuthDeviceNameBox.Text) ? Environment.MachineName : AuthDeviceNameBox.Text.Trim();
        bool isRegister = AuthModeRegister.IsChecked == true;

        if (string.IsNullOrWhiteSpace(username) || string.IsNullOrWhiteSpace(password))
        {
            ShowFeedback("请输入用户名和密码。", false);
            return;
        }

        AuthSubmitBtn.IsEnabled = false;
        try
        {
            var (ok, msg) = await _bridge.LoginMeshAsync(serverUrl, username, password, totp, deviceName, isRegister);
            ShowFeedback(msg, ok);
            if (ok)
            {
                AuthPasswordBox.Clear();
            }
        }
        finally
        {
            AuthSubmitBtn.IsEnabled = true;
        }
    }

    private async void OnRefreshMeshClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        await _bridge.RefreshMeshStatusAsync();
        RefreshAll();
    }

    private async void OnLogoutClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        await _bridge.LogoutMeshAsync();
        ShowFeedback("已退出组网账号。", true);
    }

    private void OnJumpToRedeemClick(object sender, RoutedEventArgs e)
    {
        PivotShares.IsChecked = true;
        RedeemInputBox.Focus();
    }

    private void OnQuickCreateShareClick(object sender, RoutedEventArgs e)
    {
        PivotShares.IsChecked = true;
        OnCreateShareClick(sender, e);
    }

    private async void OnVerifyWindowsHelloClick(object sender, RoutedEventArgs e)
    {
        if (_policyUnlocked)
        {
            _policyUnlocked = false;
            ApplyPolicyLockVisuals();
            return;
        }

        if (_bridge?.IsDemoMode == true)
        {
            _policyUnlocked = true;
            ApplyPolicyLockVisuals();
            ShowFeedback("演示模式已解锁本机授信策略编辑。", true);
            return;
        }

        BtnUnlockHello.IsEnabled = false;
        BtnUnlockHello.Content = "等待验证...";
        try
        {
            var verifier = new WindowsHelloVerifier();
            bool verified = await verifier.VerifyOwnerAsync("验证你的 Windows 账户以修改 SSH Mon 本机授信与远程终端策略。");
            if (verified)
            {
                _policyUnlocked = true;
                ShowFeedback("Windows Hello 身份验证成功，已解锁本机授信策略。", true);
            }
            else
            {
                ShowFeedback("身份验证未完成或已取消，本机授信策略保持锁定。", false);
            }
        }
        finally
        {
            BtnUnlockHello.IsEnabled = true;
            ApplyPolicyLockVisuals();
        }
    }

    private void OnConnectorToggleChanged(object sender, RoutedEventArgs e)
    {
        if (!IsLoaded) return;
        ApplyPolicyLockVisuals();
    }

    private void OnSubnetModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!IsLoaded) return;
        ApplyPolicyLockVisuals();
    }

    private void OnPolicyPreventSleepClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        _bridge.PreventSleepEnabled = PolicyPreventSleepToggle.IsChecked == true;
    }

    private async void OnNetPrefsToggleClick(object sender, RoutedEventArgs e)
    {
        if (_suppressNetPrefClicks || _bridge is null) return;

        var current = _bridge.MeshStatus?.NetPrefs ?? new MeshNetPreferences();
        var updated = current with
        {
            BypassTun = NetPrefBypassTunToggle.IsChecked == true,
            EnablePortMap = NetPrefPortMapToggle.IsChecked == true,
            EnablePublicStun = NetPrefPublicStunToggle.IsChecked == true,
            DirectOnly = NetPrefDirectOnlyToggle.IsChecked == true
        };

        var (ok, msg) = await _bridge.UpdateMeshNetPreferencesAsync(updated);
        ShowFeedback(msg, ok);
    }

    private async void OnSavePolicyClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null || !_policyUnlocked) return;

        bool actAsConnector = PolicyConnectorToggle.IsChecked == true;
        var subnetMode = !actAsConnector ? MeshSubnetMode.None : SubnetModeCombo.SelectedIndex switch
        {
            1 => MeshSubnetMode.LanAuto,
            2 => MeshSubnetMode.CustomList,
            _ => MeshSubnetMode.None
        };

        var policy = new MeshNodeSelfPolicy
        {
            AllowHostMetrics = PolicyMetricsToggle.IsChecked == true,
            AllowHostPty = PolicyPtyToggle.IsChecked == true,
            ActAsConnector = actAsConnector,
            SubnetPolicy = new MeshSubnetPolicy
            {
                Mode = subnetMode,
                AllowedRules = MeshSubnetPolicy.ParseRules(SubnetRulesBox.Text)
            }
        };

        BtnSavePolicy.IsEnabled = false;
        try
        {
            var (ok, msg) = await _bridge.UpdateMeshSelfPolicyAsync(policy);
            ShowFeedback(msg, ok);
        }
        finally
        {
            BtnSavePolicy.IsEnabled = _policyUnlocked;
        }
    }

    private async void OnCreateShareClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        int maxUses = int.TryParse(ShareMaxUsesBox.Text, out int parsed) ? Math.Clamp(parsed, 1, 100) : 1;
        var (ok, msg, code) = await _bridge.CreateMeshShareAsync(
            allowMetrics: ShareAllowMetrics.IsChecked == true,
            allowPty: ShareAllowPty.IsChecked == true,
            allowSubnet: ShareAllowSubnet.IsChecked == true,
            maxUses: maxUses);

        ShowFeedback(msg, ok);
        if (ok && !string.IsNullOrWhiteSpace(code))
        {
            _latestGeneratedCode = code;
            _latestGeneratedDeepLink = BuildDeepLink(code, _bridge.MeshStatus?.ServerUrl);
            GeneratedShareCodeText.Text = code;
            GeneratedShareCard.Visibility = Visibility.Visible;
        }
    }

    private void OnCopyGeneratedCodeClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_latestGeneratedCode)) return;
        Clipboard.SetText(_latestGeneratedCode);
        ShowFeedback($"已复制共享码：{_latestGeneratedCode}", true);
    }

    private void OnCopyGeneratedDeepLinkClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_latestGeneratedDeepLink)) return;
        Clipboard.SetText(_latestGeneratedDeepLink);
        ShowFeedback($"已复制深链：{_latestGeneratedDeepLink}", true);
    }

    private async void OnRedeemShareClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        string raw = RedeemInputBox.Text.Trim();
        var parsed = MeshShareLinkParser.Parse(raw);
        if (parsed is null)
        {
            ShowFeedback("无效的共享码格式，请输入如 SM-8K2P-9X4A 或 sshmon://share/...", false);
            return;
        }

        string serverUrl = parsed.ServerUrl ?? _bridge.MeshStatus?.ServerUrl ?? "https://mesh.sshmon.app";
        var (ok, msg) = await _bridge.RedeemMeshShareAsync(serverUrl, parsed.Code);
        ShowFeedback(msg, ok);
        if (ok)
        {
            RedeemInputBox.Clear();
        }
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_bridge is not null)
        {
            _bridge.PropertyChanged -= OnBridgePropertyChanged;
            _bridge.PropertyChanged += OnBridgePropertyChanged;
            RefreshAll();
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
