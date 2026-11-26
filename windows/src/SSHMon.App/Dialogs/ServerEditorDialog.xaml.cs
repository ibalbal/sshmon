using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using Microsoft.Win32;
using SSHMon.App.Shell;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;

namespace SSHMon.App.Dialogs;

public partial class ServerEditorDialog : Window
{
    private readonly Guid _editingId;
    private readonly List<JumpChannel> _jumpChannels;
    private readonly List<MeshPeerRuntimeStatus> _meshPeers;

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
        bool isDarkTheme = true)
    {
        InitializeComponent();

        _editingId = existing?.Id ?? Guid.NewGuid();
        _jumpChannels = jumpChannels.ToList();
        _meshPeers = meshPeers?.ToList() ?? [];

        SourceInitialized += (_, _) => Win32WindowInterop.ApplyWindows11Chrome(this, isDarkTheme);

        JumpChannelCombo.ItemsSource = _jumpChannels;
        foreach (var peer in _meshPeers)
        {
            MeshPeerCombo.Items.Add(peer.Node.Id);
        }

        if (existing is not null)
        {
            HeaderTitleText.Text = $"编辑服务器 · {existing.DisplayName}";
            NameInput.Text = existing.Name;
            HostInput.Text = existing.Host;
            PortInput.Text = existing.Port.ToString();
            UsernameInput.Text = existing.Username;
            PrivateKeyPathInput.Text = existing.PrivateKeyPath;
            TimeoutInput.Text = existing.ConnectionTimeoutSeconds.ToString();
            UsesSshConfigCheck.IsChecked = existing.UsesSshConfig;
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
                MeshPeerCombo.Text = existing.PeerNodeId;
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
        else if (!string.IsNullOrWhiteSpace(preselectedPeerNodeId))
        {
            RouteMeshRadio.IsChecked = true;
            MeshPeerCombo.Text = preselectedPeerNodeId;
        }
        else if (_jumpChannels.Count > 0)
        {
            JumpChannelCombo.SelectedIndex = 0;
        }

        UpdateVisibilityState();
    }

    private void OnRouteModeChanged(object sender, RoutedEventArgs e) => UpdateVisibilityState();
    private void OnPeerSelfHostChanged(object sender, RoutedEventArgs e) => UpdateVisibilityState();
    private void OnAuthModeChanged(object sender, RoutedEventArgs e) => UpdateVisibilityState();

    private void UpdateVisibilityState()
    {
        if (JumpChannelPanel is null || MeshPeerPanel is null || EndpointGrid is null
            || AuthCard is null || PasswordPanel is null || PrivateKeyPanel is null
            || SecretFieldLabel is null)
        {
            return;
        }

        bool isJump = RouteJumpRadio.IsChecked == true;
        bool isMesh = RouteMeshRadio.IsChecked == true;
        bool isPeerSelf = isMesh && PeerSelfHostCheck.IsChecked == true;

        JumpChannelPanel.Visibility = isJump ? Visibility.Visible : Visibility.Collapsed;
        MeshPeerPanel.Visibility = isMesh ? Visibility.Visible : Visibility.Collapsed;
        EndpointGrid.IsEnabled = !isPeerSelf;
        EndpointGrid.Opacity = isPeerSelf ? 0.45 : 1.0;
        AuthCard.Visibility = isPeerSelf ? Visibility.Collapsed : Visibility.Visible;
        if (TunBypassPolicyRow is not null)
        {
            TunBypassPolicyRow.Visibility = (!isJump && !isMesh) ? Visibility.Visible : Visibility.Collapsed;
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
        if (!int.TryParse(PortInput.Text.Trim(), out int port))
        {
            ShowValidationError("端口必须为 1–65535 的整数。");
            return;
        }

        if (!int.TryParse(TimeoutInput.Text.Trim(), out int timeout) || timeout is < 5 or > 300)
        {
            ShowValidationError("超时时间应为 5–300 秒。");
            return;
        }

        Guid? jumpId = null;
        string? peerId = null;
        bool isPeerSelf = false;

        if (RouteJumpRadio.IsChecked == true)
        {
            if (JumpChannelCombo.SelectedItem is not JumpChannel selectedJump)
            {
                ShowValidationError("请先在「跳板通道」页面创建并选择一个跳板通道。");
                return;
            }
            jumpId = selectedJump.Id;
        }
        else if (RouteMeshRadio.IsChecked == true)
        {
            peerId = MeshPeerCombo.Text.Trim();
            if (string.IsNullOrEmpty(peerId))
            {
                ShowValidationError("请选择或输入 Mesh 组网节点标识。");
                return;
            }
            isPeerSelf = PeerSelfHostCheck.IsChecked == true;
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

        var candidate = new ServerDefinition
        {
            Id = _editingId,
            Name = NameInput.Text.Trim(),
            Host = HostInput.Text.Trim(),
            Port = port,
            Username = UsernameInput.Text.Trim(),
            Authentication = auth,
            PrivateKeyPath = PrivateKeyPathInput.Text.Trim(),
            UsesSshConfig = UsesSshConfigCheck.IsChecked == true,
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

    private void ShowValidationError(string message)
    {
        ValidationErrorText.Text = message;
        ValidationBanner.Visibility = Visibility.Visible;
    }
}
