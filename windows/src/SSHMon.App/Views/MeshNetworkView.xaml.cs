using System;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using SSHMon.App.ViewModels;
using SSHMon.Core.Mesh;

namespace SSHMon.App.Views;

/// <summary>
/// Flagship Win11 SettingsCard Mesh network management view.
/// Features local node hero / login card with quick URL presets &amp; Enter submit,
/// 3 Pivot sub-tabs (Devices with key-conflict trust &amp; pending-node approval,
/// single-pass Windows Hello policy editor protected against 3s poll overwrites,
/// and Shares &amp; Grants with high-risk PTY callout).
/// </summary>
public partial class MeshNetworkView : UserControl
{
    private IAppShellBridge? _bridge;
    private bool _policyDirty;
    private bool _suppressPolicySync;
    private bool _suppressNetPrefClicks;
    private bool _suppressAuthUrlTrack;
    private bool _authUrlEditedByUser;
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
        else
        {
            _policyDirty = false;
            if (status is not null
                && !string.IsNullOrWhiteSpace(status.ServerUrl)
                && !AuthServerUrlBox.IsKeyboardFocused
                && !_authUrlEditedByUser)
            {
                _suppressAuthUrlTrack = true;
                try
                {
                    AuthServerUrlBox.Text = status.ServerUrl;
                }
                finally
                {
                    _suppressAuthUrlTrack = false;
                }
            }
        }

        SyncPolicyControls(status);
        RebuildPeersList(status);
        RebuildSharesAndGrants(status);
    }

    private void SyncPolicyControls(MeshDaemonStatus? status, bool forceOverwritePolicy = false)
    {
        bool canOverwritePolicy = forceOverwritePolicy
            || (!_policyDirty
                && !SubnetRulesBox.IsKeyboardFocused
                && !SubnetModeCombo.IsDropDownOpen);

        if (canOverwritePolicy)
        {
            var policy = status?.SelfPolicy ?? new MeshNodeSelfPolicy();
            _suppressPolicySync = true;
            try
            {
                PolicyMetricsToggle.IsChecked = policy.AllowHostMetrics;
                PolicyPtyToggle.IsChecked = policy.AllowHostPty;
                PolicyConnectorToggle.IsChecked = policy.ActAsConnector;

                int modeIndex = policy.SubnetPolicy.Mode switch
                {
                    MeshSubnetMode.LanAuto => 1,
                    MeshSubnetMode.CustomList => 2,
                    _ => 0
                };
                SubnetModeCombo.SelectedIndex = modeIndex;
                SubnetRulesBox.Text = MeshSubnetPolicy.FormatRules(policy.SubnetPolicy.AllowedRules);
            }
            finally
            {
                _suppressPolicySync = false;
            }
        }

        PolicyPreventSleepToggle.IsChecked = _bridge?.PreventSleepEnabled == true;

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

        ApplyPolicyInputStates();
    }

    private void ApplyPolicyInputStates()
    {
        bool connectorOn = PolicyConnectorToggle.IsChecked == true;
        SubnetModeCombo.IsEnabled = connectorOn;
        SubnetRulesBox.IsEnabled = connectorOn && SubnetModeCombo.SelectedIndex == 2;
        PolicyDirtyHint.Visibility = _policyDirty ? Visibility.Visible : Visibility.Collapsed;
        BtnDiscardPolicy.Visibility = _policyDirty ? Visibility.Visible : Visibility.Collapsed;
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
        var left = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        var titleRow = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };

        var nameCluster = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 3) };
        var dot = new Ellipse { Width = 8, Height = 8, Margin = new Thickness(0, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
        dot.SetResourceReference(Shape.FillProperty,
            peer.KeyConflict ? "CoralBrush"
            : peer.Node.PendingApproval ? "CopperBrush"
            : !peer.Node.Online ? "TextMutedBrush"
            : peer.LinkType == MeshLinkType.Direct ? "MintBrush" : "CopperBrush");
        nameCluster.Children.Add(dot);

        var nameText = new TextBlock
        {
            Text = peer.Node.DisplayName,
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        };
        nameText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        nameCluster.Children.Add(nameText);
        titleRow.Children.Add(nameCluster);

        if (!string.IsNullOrWhiteSpace(peer.Node.OsType))
        {
            titleRow.Children.Add(CreatePillBadge(peer.Node.OsType, "CardElevatedBrush", "TextSecondaryBrush", first: true));
        }

        if (peer.Node.IsSharedWithMe)
        {
            titleRow.Children.Add(CreatePillBadge($"共享自 {peer.Node.OwnerUsername}", "BlueSoftBrush", "BlueBrush"));
        }

        if (peer.KeyConflict)
        {
            titleRow.Children.Add(CreatePillBadge("公钥冲突已阻断", "CoralSoftBrush", "CoralBrush"));
        }

        if (peer.Node.PendingApproval)
        {
            titleRow.Children.Add(CreatePillBadge("待审批隔离", "CopperSoftBrush", "CopperBrush"));
        }

        left.Children.Add(titleRow);

        // Link status & capability badges row
        var tagsRow = new WrapPanel { Margin = new Thickness(16, 6, 0, 0) };

        string linkLabel = peer.KeyConflict
            ? "公钥变更阻断"
            : peer.Node.PendingApproval
                ? "等待管理员审批"
                : peer.LinkType switch
                {
                    MeshLinkType.Direct => peer.RttMillis > 0 ? $"P2P 直连 · {peer.RttMillis}ms" : "P2P 直连",
                    MeshLinkType.Relay => peer.RttMillis > 0 ? $"中继 Relay · {peer.RttMillis}ms" : "中继 Relay",
                    _ => peer.Node.Online ? "待建立通道" : "离线"
                };
        string linkBg = peer.KeyConflict ? "CoralSoftBrush"
            : peer.Node.PendingApproval ? "CopperSoftBrush"
            : peer.LinkType == MeshLinkType.Direct ? "MintSoftBrush"
            : peer.LinkType == MeshLinkType.Relay ? "CopperSoftBrush" : "CardElevatedBrush";
        string linkFg = peer.KeyConflict ? "CoralBrush"
            : peer.Node.PendingApproval ? "CopperBrush"
            : peer.LinkType == MeshLinkType.Direct ? "MintBrush"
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
        var actions = new WrapPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Right };

        if (peer.KeyConflict)
        {
            var btnTrustKey = new Button
            {
                Content = "重新信任公钥",
                Margin = new Thickness(0, 0, 6, 3),
                Padding = new Thickness(10, 5, 10, 5),
                FontSize = 11.5,
                ToolTip = "验证本机 Windows 身份并重新信任该节点变更后的公钥"
            };
            btnTrustKey.SetResourceReference(StyleProperty, "OutlineButtonStyle");
            btnTrustKey.SetResourceReference(Control.ForegroundProperty, "CopperBrush");
            btnTrustKey.Click += async (_, _) =>
            {
                if (_bridge is null) return;
                btnTrustKey.IsEnabled = false;
                btnTrustKey.Content = "验证中...";
                try
                {
                    var (ok, msg) = await _bridge.TrustMeshPeerKeyAsync(peer.Node.Id);
                    ShowFeedback(msg, ok);
                }
                catch (Exception ex)
                {
                    ShowFeedback($"重新信任公钥失败：{ex.Message}", false);
                }
                finally
                {
                    btnTrustKey.Content = "重新信任公钥";
                    btnTrustKey.IsEnabled = true;
                }
            };
            actions.Children.Add(btnTrustKey);
        }

        if (peer.Node.PendingApproval)
        {
            var btnApprove = new Button
            {
                Content = "批准入网",
                Margin = new Thickness(0, 0, 6, 3),
                Padding = new Thickness(10, 5, 10, 5),
                FontSize = 11.5
            };
            btnApprove.SetResourceReference(StyleProperty, "AccentButtonStyle");
            btnApprove.Click += async (_, _) =>
            {
                if (_bridge is null) return;
                btnApprove.IsEnabled = false;
                try
                {
                    var (ok, msg) = await _bridge.ApproveMeshNodeAsync(peer.Node.Id, approved: true);
                    ShowFeedback(msg, ok);
                }
                catch (Exception ex)
                {
                    ShowFeedback($"批准入网失败：{ex.Message}", false);
                }
                finally
                {
                    btnApprove.IsEnabled = true;
                }
            };

            var btnReject = new Button
            {
                Content = "拒绝",
                Margin = new Thickness(0, 0, 6, 3),
                Padding = new Thickness(10, 5, 10, 5),
                FontSize = 11.5
            };
            btnReject.SetResourceReference(StyleProperty, "OutlineButtonStyle");
            btnReject.SetResourceReference(Control.ForegroundProperty, "CoralBrush");
            btnReject.Click += async (_, _) =>
            {
                if (_bridge is null) return;
                btnReject.IsEnabled = false;
                try
                {
                    var (ok, msg) = await _bridge.ApproveMeshNodeAsync(peer.Node.Id, approved: false);
                    ShowFeedback(msg, ok);
                }
                catch (Exception ex)
                {
                    ShowFeedback($"拒绝节点失败：{ex.Message}", false);
                }
                finally
                {
                    btnReject.IsEnabled = true;
                }
            };

            actions.Children.Add(btnApprove);
            actions.Children.Add(btnReject);
        }
        else
        {
            if (peer.LinkType == MeshLinkType.Relay && peer.Node.Online && !peer.KeyConflict)
            {
                var btnUpgrade = new Button { Content = "升级直连", Margin = new Thickness(0, 0, 6, 3), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
                btnUpgrade.SetResourceReference(StyleProperty, "OutlineButtonStyle");
                btnUpgrade.SetResourceReference(Control.ForegroundProperty, "MintBrush");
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
                    catch (Exception ex)
                    {
                        ShowFeedback($"直连打洞失败：{ex.Message}", false);
                    }
                    finally
                    {
                        btnUpgrade.Content = "升级直连";
                        btnUpgrade.IsEnabled = true;
                    }
                };
                actions.Children.Add(btnUpgrade);
            }

            var btnPing = new Button { Content = "测速", Margin = new Thickness(0, 0, 6, 3), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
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
                catch (Exception ex)
                {
                    ShowFeedback($"节点测速失败：{ex.Message}", false);
                }
                finally
                {
                    btnPing.Content = "测速";
                    btnPing.IsEnabled = true;
                }
            };

            var btnAddSelf = new Button { Content = "加入监控", Margin = new Thickness(0, 0, 6, 3), Padding = new Thickness(10, 5, 10, 5), FontSize = 11.5 };
            btnAddSelf.SetResourceReference(StyleProperty, "OutlineButtonStyle");
            btnAddSelf.Click += async (_, _) =>
            {
                if (_bridge is null) return;
                btnAddSelf.IsEnabled = false;
                try
                {
                    var (ok, msg) = await _bridge.AddPeerSelfAsServerAsync(peer);
                    ShowFeedback(msg, ok);
                }
                catch (Exception ex)
                {
                    ShowFeedback($"加入监控失败：{ex.Message}", false);
                }
                finally
                {
                    btnAddSelf.IsEnabled = true;
                }
            };

            var btnSubnet = new Button
            {
                Content = "经此连内网",
                Margin = new Thickness(0, 0, 0, 3),
                Padding = new Thickness(10, 5, 10, 5),
                FontSize = 11.5,
                IsEnabled = peer.Node.CanActAsSubnetEntry && !peer.KeyConflict,
                ToolTip = peer.Node.CanActAsSubnetEntry ? "经由此节点添加局域网内的 SSH 服务器" : "对端未开启内网连接器权限"
            };
            btnSubnet.SetResourceReference(StyleProperty, "AccentButtonStyle");
            btnSubnet.Click += (_, _) => _bridge?.BeginAddServerViaPeer(peer.Id);

            actions.Children.Add(btnPing);
            actions.Children.Add(btnAddSelf);
            actions.Children.Add(btnSubnet);
        }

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

        var left = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        var top = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };

        var codeTxt = new TextBlock { Text = share.Code, FontSize = 14, FontWeight = FontWeights.Bold, Margin = new Thickness(0, 0, 4, 2) };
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
        btnCopy.Click += (_, _) => TryCopyToClipboard(deepLink, $"已复制深链：{deepLink}");

        var btnRevoke = new Button { Content = "吊销", Padding = new Thickness(9, 4, 9, 4), FontSize = 11 };
        btnRevoke.SetResourceReference(StyleProperty, "OutlineButtonStyle");
        btnRevoke.SetResourceReference(Control.ForegroundProperty, "CoralBrush");
        btnRevoke.Click += async (_, _) =>
        {
            if (_bridge is null) return;
            btnRevoke.IsEnabled = false;
            try
            {
                var (ok, msg) = await _bridge.RevokeMeshShareOrGrantAsync(share.Id, isGrant: false);
                ShowFeedback(msg, ok);
            }
            catch (Exception ex)
            {
                ShowFeedback($"吊销共享码失败：{ex.Message}", false);
            }
            finally
            {
                btnRevoke.IsEnabled = true;
            }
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

        var left = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        var top = new WrapPanel { VerticalAlignment = VerticalAlignment.Center };

        var name = new TextBlock { Text = string.IsNullOrWhiteSpace(grant.NodeName) ? grant.NodeId : grant.NodeName, FontSize = 13, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 4, 2) };
        name.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        top.Children.Add(name);

        top.Children.Add(CreatePillBadge($"来自 {grant.OwnerUsername}", "BlueSoftBrush", "BlueBrush"));
        if (grant.AllowHostPty) top.Children.Add(CreatePillBadge("免 sshd 终端", "MintSoftBrush", "MintBrush"));
        left.Children.Add(top);

        var meta = new TextBlock { Text = $"授权码 {grant.Code} · 节点 {grant.NodeId}", FontSize = 11, Margin = new Thickness(0, 4, 0, 0), TextTrimming = TextTrimming.CharacterEllipsis };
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
            btnRevoke.IsEnabled = false;
            try
            {
                var (ok, msg) = await _bridge.RevokeMeshShareOrGrantAsync(grant.Id, isGrant: true);
                ShowFeedback(msg, ok);
            }
            catch (Exception ex)
            {
                ShowFeedback($"移除授权失败：{ex.Message}", false);
            }
            finally
            {
                btnRevoke.IsEnabled = true;
            }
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
        string cleanServer = string.IsNullOrWhiteSpace(serverUrl) ? MeshDaemonController.DefaultServerUrl : serverUrl.Trim();
        return $"sshmon://share/{code}?server={Uri.EscapeDataString(cleanServer)}";
    }

    private void TryCopyToClipboard(string text, string successMessage)
    {
        try
        {
            Clipboard.SetText(text);
            ShowFeedback(successMessage, true);
        }
        catch (Exception ex)
        {
            ShowFeedback($"写入剪贴板失败（可能被其他程序占用）：{ex.Message}", false);
        }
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

    private void OnAuthServerUrlChanged(object sender, TextChangedEventArgs e)
    {
        if (_suppressAuthUrlTrack || !IsLoaded) return;
        _authUrlEditedByUser = true;
    }

    private void OnPresetDefaultServerUrlClick(object sender, RoutedEventArgs e)
    {
        _authUrlEditedByUser = true;
        AuthServerUrlBox.Text = MeshDaemonController.DefaultServerUrl;
        AuthServerUrlBox.Focus();
        AuthServerUrlBox.CaretIndex = AuthServerUrlBox.Text.Length;
    }

    private void OnPresetLocalServerUrlClick(object sender, RoutedEventArgs e)
    {
        _authUrlEditedByUser = true;
        AuthServerUrlBox.Text = MeshDaemonController.LocalDevServerUrl;
        AuthServerUrlBox.Focus();
        AuthServerUrlBox.CaretIndex = AuthServerUrlBox.Text.Length;
    }

    private void OnAuthInputKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && AuthSubmitBtn.IsEnabled)
        {
            e.Handled = true;
            OnAuthSubmitClick(AuthSubmitBtn, new RoutedEventArgs());
        }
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
                _authUrlEditedByUser = false;
            }
        }
        catch (Exception ex)
        {
            ShowFeedback($"认证请求异常：{ex.Message}", false);
        }
        finally
        {
            AuthSubmitBtn.IsEnabled = true;
        }
    }

    private async void OnRefreshMeshClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        try
        {
            await _bridge.RefreshMeshStatusAsync();
            RefreshAll();
        }
        catch (Exception ex)
        {
            ShowFeedback($"刷新组网状态失败：{ex.Message}", false);
        }
    }

    private async void OnLogoutClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;
        try
        {
            _policyDirty = false;
            await _bridge.LogoutMeshAsync();
            ShowFeedback("已退出组网账号。", true);
        }
        catch (Exception ex)
        {
            ShowFeedback($"退出组网账号失败：{ex.Message}", false);
        }
    }

    private void OnJumpToRedeemClick(object sender, RoutedEventArgs e)
    {
        PivotShares.IsChecked = true;
        RedeemInputBox.Focus();
    }

    private void OnQuickCreateShareClick(object sender, RoutedEventArgs e)
    {
        // Navigate to and focus the Shares tab so the user explicitly reviews permissions before generating
        PivotShares.IsChecked = true;
        ShareMaxUsesBox.Focus();
        ShareMaxUsesBox.SelectAll();
    }

    private void OnPolicyFieldModified(object sender, RoutedEventArgs e)
    {
        if (_suppressPolicySync || !IsLoaded) return;
        _policyDirty = true;
        ApplyPolicyInputStates();
    }

    private void OnConnectorToggleChanged(object sender, RoutedEventArgs e)
    {
        if (_suppressPolicySync || !IsLoaded) return;
        _policyDirty = true;
        ApplyPolicyInputStates();
    }

    private void OnSubnetModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressPolicySync || !IsLoaded) return;
        _policyDirty = true;
        ApplyPolicyInputStates();
    }

    private void OnSubnetRulesTextChanged(object sender, TextChangedEventArgs e)
    {
        if (_suppressPolicySync || !IsLoaded) return;
        _policyDirty = true;
        ApplyPolicyInputStates();
    }

    private void OnDiscardPolicyClick(object sender, RoutedEventArgs e)
    {
        _policyDirty = false;
        SyncPolicyControls(_bridge?.MeshStatus, forceOverwritePolicy: true);
        ShowFeedback("已放弃未保存的本地策略修改。", true);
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

        try
        {
            var (ok, msg) = await _bridge.UpdateMeshNetPreferencesAsync(updated);
            ShowFeedback(msg, ok);
        }
        catch (Exception ex)
        {
            ShowFeedback($"更新网络偏好失败：{ex.Message}", false);
        }
    }

    private async void OnSavePolicyClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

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
        BtnSavePolicy.Content = "保存并验证中...";
        try
        {
            // MeshDaemonController automatically triggers single-pass Windows Hello when enabling PTY/Connector
            var (ok, msg) = await _bridge.UpdateMeshSelfPolicyAsync(policy);
            if (ok)
            {
                _policyDirty = false;
                SyncPolicyControls(_bridge.MeshStatus, forceOverwritePolicy: true);
            }
            ShowFeedback(msg, ok);
        }
        catch (Exception ex)
        {
            ShowFeedback($"保存本机授信策略失败：{ex.Message}", false);
        }
        finally
        {
            BtnSavePolicy.Content = "保存本机授信策略";
            BtnSavePolicy.IsEnabled = true;
            ApplyPolicyInputStates();
        }
    }

    private void OnShareAllowPtyChanged(object sender, RoutedEventArgs e)
    {
        if (SharePtyWarningBanner is null) return;
        SharePtyWarningBanner.Visibility = ShareAllowPty.IsChecked == true
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    private async void OnCreateShareClick(object sender, RoutedEventArgs e)
    {
        if (_bridge is null) return;

        int maxUses = int.TryParse(ShareMaxUsesBox.Text, out int parsed) ? Math.Clamp(parsed, 1, 100) : 1;
        BtnCreateShare.IsEnabled = false;
        try
        {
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
        catch (Exception ex)
        {
            ShowFeedback($"生成共享码失败：{ex.Message}", false);
        }
        finally
        {
            BtnCreateShare.IsEnabled = true;
        }
    }

    private void OnCopyGeneratedCodeClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_latestGeneratedCode)) return;
        TryCopyToClipboard(_latestGeneratedCode, $"已复制共享码：{_latestGeneratedCode}");
    }

    private void OnCopyGeneratedDeepLinkClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrWhiteSpace(_latestGeneratedDeepLink)) return;
        TryCopyToClipboard(_latestGeneratedDeepLink, $"已复制深链：{_latestGeneratedDeepLink}");
    }

    private void OnRedeemInputKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && BtnRedeemShare.IsEnabled)
        {
            e.Handled = true;
            OnRedeemShareClick(BtnRedeemShare, new RoutedEventArgs());
        }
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

        BtnRedeemShare.IsEnabled = false;
        try
        {
            string serverUrl = parsed.ServerUrl ?? _bridge.MeshStatus?.ServerUrl ?? MeshDaemonController.DefaultServerUrl;
            var (ok, msg) = await _bridge.RedeemMeshShareAsync(serverUrl, parsed.Code);
            ShowFeedback(msg, ok);
            if (ok)
            {
                RedeemInputBox.Clear();
            }
        }
        catch (Exception ex)
        {
            ShowFeedback($"兑换共享码失败：{ex.Message}", false);
        }
        finally
        {
            BtnRedeemShare.IsEnabled = true;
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
