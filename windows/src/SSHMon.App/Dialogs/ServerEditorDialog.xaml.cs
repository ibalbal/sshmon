using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Input;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;

namespace SSHMon.App.Dialogs;

public partial class ServerEditorDialog : Window
{
    private sealed class MeshPeerChoice
    {
        public string NodeId { get; }
        public string Label { get; }

        public MeshPeerChoice(MeshPeerRuntimeStatus peer)
        {
            NodeId = peer.Node.Id;
            string statusText = peer.Node.Online ? "在线" : "离线";
            string display = peer.Node.DisplayName;
            Label = string.Equals(display, NodeId, StringComparison.Ordinal)
                ? $"{NodeId} ({statusText})"
                : $"{display} ({statusText})";
        }

        public override string ToString() => Label;
    }

    private readonly Guid _editingId;
    private readonly List<JumpChannel> _jumpChannels;
    private readonly List<MeshPeerChoice> _meshPeerChoices;
    private bool _rememberedDirectUsesSshConfig = true;
    private bool _updatingSshConfigToggle;

    public ServerDefinition? ResultServer { get; private set; }
    public string? ResultPassword { get; private set; }
    public bool RememberPassword => RememberPasswordCheck.IsChecked == true;
    public bool ConnectNow => ConnectNowCheck.IsChecked == true;
    public bool CompactWidget => CompactWidgetCheck.IsChecked == true;

    public ServerEditorDialog(
        ServerDefinition? existing,
        IEnumerable<JumpChannel> jumpChannels,
        IEnumerable<MeshPeerRuntimeStatus>? meshPeers = null,
        string? preselectedPeerNodeId = null,
        bool isDarkTheme = true,
        bool? initialCompactWidget = null)
    {
        InitializeComponent();
        ApplyScreenClampedMaxHeight();

        _editingId = existing?.Id ?? Guid.NewGuid();
        _jumpChannels = jumpChannels.ToList();
        _meshPeerChoices = (meshPeers ?? Array.Empty<MeshPeerRuntimeStatus>())
            .Where(p => p is not null && !string.IsNullOrWhiteSpace(p.Node.Id))
            .Select(p => new MeshPeerChoice(p))
            .ToList();

        SourceInitialized += (_, _) => Win32WindowInterop.ApplyWindows11Chrome(this, isDarkTheme);
        Loaded += (_, _) =>
        {
            ApplyScreenClampedMaxHeight();
            Win32WindowInterop.EnsureWindowOnVisibleScreen(this);
            NameInput.Focus();
            NameInput.CaretIndex = NameInput.Text.Length;
        };

        JumpChannelCombo.ItemsSource = _jumpChannels;
        foreach (var choice in _meshPeerChoices)
        {
            MeshPeerCombo.Items.Add(choice);
        }

        CompactWidgetCheck.IsChecked = initialCompactWidget ?? false;

        if (existing is not null)
        {
            HeaderTitleText.Text = $"编辑服务器 · {existing.DisplayName}";
            NameInput.Text = existing.Name;
            HostInput.Text = existing.Host;
            PortInput.Text = existing.Port.ToString();
            UsernameInput.Text = existing.Username;
            PrivateKeyPathInput.Text = existing.PrivateKeyPath;
            TimeoutInput.Text = existing.ConnectionTimeoutSeconds.ToString();
            _rememberedDirectUsesSshConfig = existing.UsesSshConfig;
            UsesSshConfigCheck.IsChecked = existing.UsesSshConfig;
            ConnectNowCheck.IsChecked = false;
            TunBypassPolicyCombo.SelectedIndex = existing.TunBypassPolicy switch
            {
                SshTunBypassPolicy.Bypass => 1,
                SshTunBypassPolicy.FollowSystem => 2,
                _ => 0
            };

            if (existing.JumpChannelId is Guid jid)
            {
                RouteJumpRadio.IsChecked = true;
                JumpChannelCombo.SelectedItem = _jumpChannels.FirstOrDefault(j => j.Id == jid);
            }
            else if (!string.IsNullOrWhiteSpace(existing.PeerNodeId))
            {
                RouteMeshRadio.IsChecked = true;
                SelectMeshPeerById(existing.PeerNodeId);
                PeerSelfHostCheck.IsChecked = existing.IsPeerSelfHost;
            }
            else
            {
                RouteDirectRadio.IsChecked = true;
            }

            switch (existing.Authentication)
            {
                case AuthenticationMethod.Password:
                    AuthPasswordRadio.IsChecked = true;
                    break;
                case AuthenticationMethod.PrivateKey:
                    AuthKeyRadio.IsChecked = true;
                    break;
                default:
                    AuthAgentRadio.IsChecked = true;
                    break;
            }
        }
        else
        {
            ConnectNowCheck.IsChecked = true;
            if (!string.IsNullOrWhiteSpace(preselectedPeerNodeId))
            {
                RouteMeshRadio.IsChecked = true;
                SelectMeshPeerById(preselectedPeerNodeId);
            }
            else if (_jumpChannels.Count > 0)
            {
                JumpChannelCombo.SelectedIndex = 0;
            }
        }

        UpdateVisibilityState();
    }

    private void ApplyScreenClampedMaxHeight()
    {
        double workHeight = SystemParameters.WorkArea.Height;
        if (double.IsFinite(workHeight) && workHeight > 200)
        {
            MaxHeight = Math.Max(360, Math.Min(720, workHeight - 40));
        }
    }

    private void SelectMeshPeerById(string peerNodeId)
    {
        string trimmed = peerNodeId.Trim();
        var match = _meshPeerChoices.FirstOrDefault(c =>
            string.Equals(c.NodeId, trimmed, StringComparison.OrdinalIgnoreCase));
        if (match is not null)
        {
            MeshPeerCombo.SelectedItem = match;
        }
        else
        {
            MeshPeerCombo.Text = trimmed;
        }
    }

    private string ResolveSelectedMeshPeerId()
    {
        string raw = (MeshPeerCombo.Text ?? string.Empty).Trim();
        if (MeshPeerCombo.SelectedItem is MeshPeerChoice selected
            && (string.Equals(raw, selected.Label, StringComparison.OrdinalIgnoreCase) || string.IsNullOrEmpty(raw)))
        {
            return selected.NodeId;
        }

        var matched = _meshPeerChoices.FirstOrDefault(c =>
            string.Equals(c.Label, raw, StringComparison.OrdinalIgnoreCase)
            || string.Equals(c.NodeId, raw, StringComparison.OrdinalIgnoreCase));
        return matched is not null ? matched.NodeId : raw;
    }

    private void OnRouteModeChanged(object sender, RoutedEventArgs e)
    {
        HideValidationError();
        UpdateVisibilityState();
    }

    private void OnPeerSelfHostChanged(object sender, RoutedEventArgs e)
    {
        HideValidationError();
        UpdateVisibilityState();
    }

    private void OnAuthModeChanged(object sender, RoutedEventArgs e)
    {
        HideValidationError();
        UpdateVisibilityState();
    }

    private void OnUsesSshConfigChanged(object sender, RoutedEventArgs e)
    {
        if (_updatingSshConfigToggle) return;
        bool isDirect = RouteDirectRadio?.IsChecked == true;
        if (isDirect)
        {
            _rememberedDirectUsesSshConfig = UsesSshConfigCheck.IsChecked == true;
        }
    }

    private void UpdateVisibilityState()
    {
        if (JumpChannelPanel is null || MeshPeerPanel is null || EndpointGrid is null
            || AuthCard is null || PasswordPanel is null || PrivateKeyPanel is null
            || SecretFieldLabel is null || UsesSshConfigCheck is null)
        {
            return;
        }

        bool isJump = RouteJumpRadio.IsChecked == true;
        bool isMesh = RouteMeshRadio.IsChecked == true;
        bool isDirect = !isJump && !isMesh;
        bool isPeerSelf = isMesh && PeerSelfHostCheck.IsChecked == true;

        JumpChannelPanel.Visibility = isJump ? Visibility.Visible : Visibility.Collapsed;
        MeshPeerPanel.Visibility = isMesh ? Visibility.Visible : Visibility.Collapsed;
        EndpointGrid.IsEnabled = !isPeerSelf;
        EndpointGrid.Opacity = isPeerSelf ? 0.45 : 1.0;
        AuthCard.Visibility = isPeerSelf ? Visibility.Collapsed : Visibility.Visible;

        if (TunBypassPolicyRow is not null)
        {
            TunBypassPolicyRow.Visibility = isDirect ? Visibility.Visible : Visibility.Collapsed;
        }

        // ~/.ssh/config only applies to direct SSH connections
        _updatingSshConfigToggle = true;
        try
        {
            if (isDirect)
            {
                UsesSshConfigCheck.IsEnabled = true;
                UsesSshConfigCheck.IsChecked = _rememberedDirectUsesSshConfig;
                if (UsesSshConfigRow is not null) UsesSshConfigRow.Opacity = 1.0;
                if (UsesSshConfigHint is not null) UsesSshConfigHint.Visibility = Visibility.Collapsed;
            }
            else
            {
                UsesSshConfigCheck.IsChecked = false;
                UsesSshConfigCheck.IsEnabled = false;
                if (UsesSshConfigRow is not null) UsesSshConfigRow.Opacity = 0.6;
                if (UsesSshConfigHint is not null) UsesSshConfigHint.Visibility = Visibility.Visible;
            }
        }
        finally
        {
            _updatingSshConfigToggle = false;
        }

        bool isPwd = AuthPasswordRadio.IsChecked == true;
        bool isKey = AuthKeyRadio.IsChecked == true;

        PasswordPanel.Visibility = (isPwd || isKey) ? Visibility.Visible : Visibility.Collapsed;
        PrivateKeyPanel.Visibility = isKey ? Visibility.Visible : Visibility.Collapsed;
        SecretFieldLabel.Text = isKey
            ? "私钥解密口令（若私钥无口令可留空）"
            : "SSH 登录密码（留空则连接时交互式输入）";
    }

    private void OnBrowseKeyClick(object sender, RoutedEventArgs e)
    {
        string sshDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh");
        var dialog = new OpenFileDialog
        {
            Title = "选择 SSH 私钥文件",
            InitialDirectory = Directory.Exists(sshDir) ? sshDir : Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            Filter = "所有文件 (*.*)|*.*|OpenSSH 私钥 (*.pem;*.key;id_*)|*.pem;*.key;id_*"
        };
        if (dialog.ShowDialog(this) == true)
        {
            PrivateKeyPathInput.Text = dialog.FileName;
        }
    }

    private void OnSaveClick(object sender, RoutedEventArgs e)
    {
        HideValidationError();

        Guid? jumpId = null;
        string? peerId = null;
        bool isPeerSelf = false;
        bool isJump = RouteJumpRadio.IsChecked == true;
        bool isMesh = RouteMeshRadio.IsChecked == true;

        if (isJump)
        {
            if (JumpChannelCombo.SelectedItem is not JumpChannel selectedJump)
            {
                ShowValidationError("请先在「跳板通道」页面创建并选择一个跳板通道。");
                return;
            }
            jumpId = selectedJump.Id;
        }
        else if (isMesh)
        {
            peerId = ResolveSelectedMeshPeerId();
            if (string.IsNullOrEmpty(peerId))
            {
                ShowValidationError("请选择或输入 Mesh 组网节点标识。");
                return;
            }
            isPeerSelf = PeerSelfHostCheck.IsChecked == true;
        }

        int port;
        if (isPeerSelf)
        {
            // PeerSelfHost connects via Mesh PEER_PTY and does not require a TCP SSH port
            port = int.TryParse(PortInput.Text.Trim(), out int parsedSelfPort) && parsedSelfPort is >= 1 and <= 65535
                ? parsedSelfPort
                : 22;
        }
        else
        {
            if (!int.TryParse(PortInput.Text.Trim(), out port) || port is < 1 or > 65535)
            {
                ShowValidationError("端口必须为 1–65535 的整数。");
                return;
            }
        }

        if (!int.TryParse(TimeoutInput.Text.Trim(), out int timeout) || timeout is < 5 or > 300)
        {
            ShowValidationError("超时时间应为 5–300 秒。");
            return;
        }

        AuthenticationMethod auth = AuthPasswordRadio.IsChecked == true
            ? AuthenticationMethod.Password
            : AuthKeyRadio.IsChecked == true
                ? AuthenticationMethod.PrivateKey
                : AuthenticationMethod.Agent;

        SshTunBypassPolicy tunPolicy = TunBypassPolicyCombo.SelectedIndex switch
        {
            1 => SshTunBypassPolicy.Bypass,
            2 => SshTunBypassPolicy.FollowSystem,
            _ => SshTunBypassPolicy.Inherit
        };

        bool usesSshConfig = !isJump && !isMesh && UsesSshConfigCheck.IsChecked == true;

        var candidate = new ServerDefinition
        {
            Id = _editingId,
            Name = NameInput.Text.Trim(),
            Host = HostInput.Text.Trim(),
            Port = port,
            Username = UsernameInput.Text.Trim(),
            Authentication = auth,
            PrivateKeyPath = PrivateKeyPathInput.Text.Trim(),
            UsesSshConfig = usesSshConfig,
            ConnectionTimeoutSeconds = timeout,
            JumpChannelId = jumpId,
            PeerNodeId = peerId,
            IsPeerSelfHost = isPeerSelf,
            TunBypassPolicy = tunPolicy
        };

        string? validation = candidate.Validate();
        if (validation is not null)
        {
            ShowValidationError(validation);
            return;
        }

        ResultServer = candidate;
        ResultPassword = string.IsNullOrEmpty(PasswordInput.Password) ? null : PasswordInput.Password;
        DialogResult = true;
        Close();
    }

    private void OnCancelClick(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
        Close();
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            if (JumpChannelCombo.IsDropDownOpen || MeshPeerCombo.IsDropDownOpen || TunBypassPolicyCombo.IsDropDownOpen)
            {
                return;
            }
            e.Handled = true;
            DialogResult = false;
            Close();
        }
    }

    private void ShowValidationError(string message)
    {
        ValidationErrorText.Text = message;
        ValidationBanner.Visibility = Visibility.Visible;
    }

    private void HideValidationError()
    {
        ValidationBanner.Visibility = Visibility.Collapsed;
        ValidationErrorText.Text = string.Empty;
    }
}
