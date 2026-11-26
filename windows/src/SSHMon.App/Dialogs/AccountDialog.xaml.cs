using System;
using System.ComponentModel;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using SSHMon.App.Shell;
using SSHMon.App.ViewModels;

namespace SSHMon.App.Dialogs;

public partial class AccountDialog : Window
{
    private const string DefaultMeshServerUrl = "https://mesh.sshmon.app";
    private const string LocalMeshServerUrl = "http://127.0.0.1:8090";

    private readonly IAppShellBridge _bridge;
    private bool _isRegisterMode;
    private bool _busy;

    public AccountDialog(IAppShellBridge bridge)
    {
        _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
        InitializeComponent();

        SourceInitialized += (_, _) => Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme);
        Loaded += OnDialogLoaded;
        Closed += OnDialogClosed;
        _bridge.PropertyChanged += OnBridgePropertyChanged;

        DeviceNameBox.Text = Environment.MachineName;

        SyncFromBridge();
    }

    private void OnDialogLoaded(object sender, RoutedEventArgs e)
    {
        if (LoggedOutPanel.Visibility == Visibility.Visible)
        {
            if (string.IsNullOrWhiteSpace(ServerUrlBox.Text))
            {
                ServerUrlBox.Focus();
            }
            else
            {
                UsernameBox.Focus();
            }
        }
        else
        {
            BtnDone.Focus();
        }
    }

    private void OnDialogClosed(object? sender, EventArgs e)
    {
        _bridge.PropertyChanged -= OnBridgePropertyChanged;
    }

    private void OnBridgePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(IAppShellBridge.MeshStatus))
        {
            Dispatcher.BeginInvoke(SyncFromBridge);
        }
        else if (e.PropertyName == nameof(IAppShellBridge.IsDarkTheme))
        {
            Dispatcher.BeginInvoke(() => Win32WindowInterop.ApplyWindows11Chrome(this, _bridge.IsDarkTheme));
        }
    }

    private void SyncFromBridge()
    {
        var status = _bridge.MeshStatus;
        bool loggedIn = status is { LoggedIn: true };

        LoggedOutPanel.Visibility = loggedIn ? Visibility.Collapsed : Visibility.Visible;
        LoggedOutFooter.Visibility = loggedIn ? Visibility.Collapsed : Visibility.Visible;
        LoggedInPanel.Visibility = loggedIn ? Visibility.Visible : Visibility.Collapsed;
        LoggedInFooter.Visibility = loggedIn ? Visibility.Visible : Visibility.Collapsed;

        BtnSubmitAuth.IsDefault = !loggedIn;
        BtnDone.IsDefault = loggedIn;

        if (loggedIn && status is not null)
        {
            string rawUser = status.User?.Username?.Trim() ?? string.Empty;
            string username = string.IsNullOrWhiteSpace(rawUser) ? "已登录用户" : rawUser;
            ProfileUsernameText.Text = username.StartsWith('@') ? username : "@" + username;

            string initialSource = rawUser.TrimStart('@').Trim();
            ProfileInitialText.Text = string.IsNullOrEmpty(initialSource)
                ? "U"
                : char.ToUpperInvariant(initialSource[0]).ToString();

            ProfileServerText.Text = string.IsNullOrWhiteSpace(status.ServerUrl) ? "-" : status.ServerUrl;
            ProfileNodeIdText.Text = string.IsNullOrWhiteSpace(status.SelfNodeId) ? "-" : status.SelfNodeId;
            int onlinePeers = status.Peers.Count(p => p.Node.Online);
            ProfilePeersText.Text = $"{onlinePeers} / {status.Peers.Count} 台节点在线";

            bool online = status.SignalConnected;
            ProfileStatusText.Text = online ? "● 信令在线" : "● 重连中";
            ProfileStatusText.SetResourceReference(TextBlock.ForegroundProperty, online ? "MintBrush" : "CopperBrush");
            ProfileStatusBadge.SetResourceReference(Border.BackgroundProperty, online ? "MintSoftBrush" : "CopperSoftBrush");
        }
        else
        {
            if (string.IsNullOrWhiteSpace(ServerUrlBox.Text))
            {
                ServerUrlBox.Text = !string.IsNullOrWhiteSpace(status?.ServerUrl)
                    ? status.ServerUrl
                    : DefaultMeshServerUrl;
            }
            UpdateAuthModeVisuals();
        }
    }

    private void UpdateAuthModeVisuals()
    {
        if (_isRegisterMode)
        {
            BtnModeLogin.ClearValue(BackgroundProperty);
            BtnModeLogin.Background = Brushes.Transparent;
            BtnModeLogin.SetResourceReference(ForegroundProperty, "TextSecondaryBrush");

            BtnModeRegister.SetResourceReference(BackgroundProperty, "MintSoftBrush");
            BtnModeRegister.SetResourceReference(ForegroundProperty, "MintBrush");
        }
        else
        {
            BtnModeLogin.SetResourceReference(BackgroundProperty, "MintSoftBrush");
            BtnModeLogin.SetResourceReference(ForegroundProperty, "MintBrush");

            BtnModeRegister.ClearValue(BackgroundProperty);
            BtnModeRegister.Background = Brushes.Transparent;
            BtnModeRegister.SetResourceReference(ForegroundProperty, "TextSecondaryBrush");
        }

        BtnSubmitAuth.Content = _isRegisterMode ? "注册并登录" : "登录账号";
    }

    private void SetFeedback(string message, bool isError)
    {
        FeedbackText.Text = message;
        FeedbackText.SetResourceReference(ForegroundProperty, isError ? "CoralBrush" : "MintBrush");
        FeedbackText.Visibility = string.IsNullOrWhiteSpace(message) ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OnSwitchLoginMode(object sender, RoutedEventArgs e)
    {
        _isRegisterMode = false;
        UpdateAuthModeVisuals();
        SetFeedback(string.Empty, false);
    }

    private void OnSwitchRegisterMode(object sender, RoutedEventArgs e)
    {
        _isRegisterMode = true;
        UpdateAuthModeVisuals();
        SetFeedback(string.Empty, false);
    }

    private void OnPresetDefaultServer(object sender, RoutedEventArgs e) => ServerUrlBox.Text = DefaultMeshServerUrl;
    private void OnPresetLocalServer(object sender, RoutedEventArgs e) => ServerUrlBox.Text = LocalMeshServerUrl;

    private async void OnSubmitAuthClick(object sender, RoutedEventArgs e)
    {
        if (_busy) return;

        string serverUrl = ServerUrlBox.Text.Trim();
        string username = UsernameBox.Text.Trim();
        string password = PasswordBox.Password;
        string deviceName = string.IsNullOrWhiteSpace(DeviceNameBox.Text) ? Environment.MachineName : DeviceNameBox.Text.Trim();
        string? totp = string.IsNullOrWhiteSpace(TotpBox.Text) ? null : TotpBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(serverUrl) || string.IsNullOrWhiteSpace(username) || string.IsNullOrEmpty(password))
        {
            SetFeedback("请填写协调服务器地址、用户名和密码。", isError: true);
            return;
        }

        _busy = true;
        BtnSubmitAuth.IsEnabled = false;
        SetFeedback(_isRegisterMode ? "正在注册并连接 Mesh 节点…" : "正在验证账号并连接 Mesh 节点…", isError: false);

        try
        {
            var (ok, message) = await _bridge.LoginMeshAsync(serverUrl, username, password, totp, deviceName, _isRegisterMode);
            PasswordBox.Clear();
            if (ok)
            {
                SyncFromBridge();
                SetFeedback("登录成功！已接入 SSH Mon 组网。", isError: false);
            }
            else
            {
                SetFeedback(string.IsNullOrWhiteSpace(message) ? "登录失败，请检查服务器地址或凭据。" : message, isError: true);
            }
        }
        catch (Exception ex)
        {
            SetFeedback(string.IsNullOrWhiteSpace(ex.Message) ? "登录过程发生异常。" : ex.Message, isError: true);
        }
        finally
        {
            _busy = false;
            BtnSubmitAuth.IsEnabled = true;
        }
    }

    private async void OnLogoutClick(object sender, RoutedEventArgs e)
    {
        if (_busy) return;
        _busy = true;
        BtnLogout.IsEnabled = false;
        SetFeedback("正在退出当前账号…", isError: false);

        try
        {
            await _bridge.LogoutMeshAsync();
            SyncFromBridge();
            SetFeedback("已退出当前账号。", isError: false);
        }
        catch (Exception ex)
        {
            SetFeedback(string.IsNullOrWhiteSpace(ex.Message) ? "退出登录失败，请稍后重试。" : $"退出失败：{ex.Message}", isError: true);
        }
        finally
        {
            _busy = false;
            BtnLogout.IsEnabled = true;
        }
    }

    private void OnOpenMeshCenterClick(object sender, RoutedEventArgs e)
    {
        _bridge.OpenAdminSection("mesh");
        Close();
    }

    private void OnCloseClick(object sender, RoutedEventArgs e) => Close();

    private void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            Close();
            e.Handled = true;
        }
        else if (e.Key == Key.Enter && LoggedOutPanel.Visibility == Visibility.Visible && !_busy
                 && Keyboard.FocusedElement is not Button)
        {
            OnSubmitAuthClick(sender, e);
            e.Handled = true;
        }
    }
}
