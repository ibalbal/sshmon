using System;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using SSHMon.App.Shell;
using SSHMon.Core.Ssh;

namespace SSHMon.App.Dialogs;

public partial class AuthPromptDialog : Window
{
    private readonly SshAuthenticationRequest _request;
    private CancellationTokenSource? _copyFeedbackCts;

    public SshAuthenticationResponse Response { get; private set; } = SshAuthenticationResponse.Cancel();

    public AuthPromptDialog(SshAuthenticationRequest request, bool isDarkTheme = true)
    {
        InitializeComponent();
        _request = request ?? throw new ArgumentNullException(nameof(request));

        SourceInitialized += (_, _) => Win32WindowInterop.ApplyWindows11Chrome(this, isDarkTheme);
        Loaded += (_, _) =>
        {
            if (_request.Kind == SshAuthenticationRequestKind.HostTrust)
            {
                ConfirmButton.Focus();
            }
            else
            {
                SecretInput.Focus();
            }
        };
        Closed += (_, _) => CancelCopyFeedbackTimer();

        ConfigureForRequest();
    }

    private void ConfigureForRequest()
    {
        TargetText.Text = string.IsNullOrWhiteSpace(_request.Target) ? "SSH 服务器" : _request.Target;
        PromptMessageText.Text = _request.Prompt;
        JumpHostChip.Visibility = _request.IsJumpHost ? Visibility.Visible : Visibility.Collapsed;

        switch (_request.Kind)
        {
            case SshAuthenticationRequestKind.HostTrust:
                DialogTitleText.Text = "首次连接主机指纹核验";
                TitleBadge.SetResourceReference(Border.BackgroundProperty, "CopperSoftBrush");
                TitleBadge.SetResourceReference(Border.BorderBrushProperty, "CopperBrush");
                TitleBadgeIcon.SetResourceReference(Shape.StrokeProperty, "CopperBrush");
                if (TryFindResource("IconWarningGeometry") is Geometry warnGeo)
                {
                    TitleBadgeIcon.Data = warnGeo;
                }
                TargetText.SetResourceReference(TextBlock.ForegroundProperty, "CopperBrush");
                FingerprintPanel.Visibility = Visibility.Visible;
                SecretPanel.Visibility = Visibility.Collapsed;
                FingerprintText.Text = _request.Fingerprint ?? "(无指纹信息)";
                ConfirmButton.Content = "信任并继续";
                break;

            case SshAuthenticationRequestKind.PrivateKeyPassphrase:
                DialogTitleText.Text = "输入私钥解密口令";
                ApplyStandardBadgeStyle();
                SecretPanel.Visibility = Visibility.Visible;
                SecretLabelText.Text = "SSH 私钥口令 (Passphrase)";
                RememberCheckBox.Visibility = _request.CanRemember ? Visibility.Visible : Visibility.Collapsed;
                RememberCheckBox.IsChecked = true;
                ConfirmButton.Content = "解锁并连接";
                break;

            case SshAuthenticationRequestKind.Challenge:
                DialogTitleText.Text = "双因素 / 质询认证";
                ApplyStandardBadgeStyle();
                SecretPanel.Visibility = Visibility.Visible;
                SecretLabelText.Text = "动态验证码 / 质询响应";
                RememberCheckBox.Visibility = Visibility.Collapsed;
                ConfirmButton.Content = "提交响应";
                break;

            default:
                DialogTitleText.Text = _request.IsJumpHost ? "跳板机 SSH 登录密码" : "SSH 登录密码";
                ApplyStandardBadgeStyle();
                SecretPanel.Visibility = Visibility.Visible;
                SecretLabelText.Text = "SSH 登录密码";
                RememberCheckBox.Visibility = _request.CanRemember ? Visibility.Visible : Visibility.Collapsed;
                RememberCheckBox.IsChecked = true;
                ConfirmButton.Content = "登录";
                break;
        }
    }

    private void ApplyStandardBadgeStyle()
    {
        TitleBadge.SetResourceReference(Border.BackgroundProperty, "MintSoftBrush");
        TitleBadge.SetResourceReference(Border.BorderBrushProperty, "MintBrush");
        TitleBadgeIcon.SetResourceReference(Shape.StrokeProperty, "MintBrush");
        if (TryFindResource("IconShieldGeometry") is Geometry shieldGeo)
        {
            TitleBadgeIcon.Data = shieldGeo;
        }
        TargetText.SetResourceReference(TextBlock.ForegroundProperty, "MintBrush");
    }

    private async void OnCopyFingerprintClick(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_request.Fingerprint))
        {
            return;
        }

        try
        {
            Clipboard.SetText(_request.Fingerprint);
        }
        catch
        {
            return;
        }

        CancelCopyFeedbackTimer();
        var cts = new CancellationTokenSource();
        _copyFeedbackCts = cts;

        CopyFingerprintButton.Content = "✓ 已复制";
        CopyFingerprintButton.SetResourceReference(ForegroundProperty, "MintBrush");

        try
        {
            await Task.Delay(1500, cts.Token);
            if (!cts.Token.IsCancellationRequested && ReferenceEquals(_copyFeedbackCts, cts))
            {
                CopyFingerprintButton.Content = "复制指纹";
                CopyFingerprintButton.ClearValue(ForegroundProperty);
            }
        }
        catch (OperationCanceledException)
        {
            // Superseded or closed
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private void CancelCopyFeedbackTimer()
    {
        var previous = _copyFeedbackCts;
        _copyFeedbackCts = null;
        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            previous.Dispose();
        }
    }

    private void OnWindowPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Cancel();
        }
        else if (e.Key == Key.Enter
                 && !ReferenceEquals(Keyboard.FocusedElement, CopyFingerprintButton)
                 && !ReferenceEquals(Keyboard.FocusedElement, CancelButton))
        {
            e.Handled = true;
            Submit();
        }
    }

    private void OnSecretKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            Submit();
        }
        else if (e.Key == Key.Escape)
        {
            e.Handled = true;
            Cancel();
        }
    }

    private void OnConfirmClick(object sender, RoutedEventArgs e) => Submit();
    private void OnCancelClick(object sender, RoutedEventArgs e) => Cancel();

    private void Submit()
    {
        if (_request.Kind == SshAuthenticationRequestKind.HostTrust)
        {
            Response = SshAuthenticationResponse.ApproveHost();
        }
        else
        {
            Response = SshAuthenticationResponse.Provide(
                SecretInput.Password,
                remember: _request.CanRemember && RememberCheckBox.IsChecked == true);
        }

        DialogResult = true;
        Close();
    }

    private void Cancel()
    {
        Response = SshAuthenticationResponse.Cancel();
        DialogResult = false;
        Close();
    }

    public static Task<SshAuthenticationResponse> ShowPromptAsync(
        Window? owner,
        SshAuthenticationRequest request,
        bool isDarkTheme = true)
    {
        var dialog = new AuthPromptDialog(request, isDarkTheme);
        if (owner is not null && owner.IsLoaded && owner.IsVisible)
        {
            dialog.Owner = owner;
        }
        else
        {
            dialog.WindowStartupLocation = WindowStartupLocation.CenterScreen;
        }

        dialog.ShowDialog();
        return Task.FromResult(dialog.Response);
    }
}
