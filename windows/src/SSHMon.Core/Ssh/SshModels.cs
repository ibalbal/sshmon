using SSHMon.Core.Collectors;
using SSHMon.Core.Models;

namespace SSHMon.Core.Ssh;

public enum SshErrorCode
{
    InvalidConfiguration,
    HelperUnavailable,
    AlreadyRunning,
    Cancelled,
    TimedOut,
    ConnectionFailed,
    AuthenticationFailed,
    AuthenticationRequired,
    HostKeyChanged,
    HostTrustFailed,
    OutputLimitExceeded,
    IpcFailure,
    IpcPermissionDenied,
    InvalidMetrics,
    LocalStorageFull,
    LocalPreparationFailed,
    FirstSampleTimedOut,
    SampleStreamTimedOut
}

public enum SshConnectionStage
{
    JumpAuthentication,
    Authentication,
    Multiplexing,
    Collection
}

public enum SshSessionProfile
{
    /// <summary>Monitoring channel: 15s keepalive, fast drop detection (15s × 2).</summary>
    Monitor,
    /// <summary>Interactive terminal / SFTP channel: 20s keepalive, tolerant drop window (20s × 15 + TCP KeepAlive).</summary>
    Interactive
}

public sealed class SshConnectionException : Exception
{
    public SshErrorCode Reason { get; }
    public SshConnectionStage Stage { get; }
    public string Diagnostic { get; }
    public int? TimeoutSeconds { get; }

    public SshConnectionException(
        SshErrorCode reason,
        SshConnectionStage stage = SshConnectionStage.Authentication,
        string? redactedDiagnostic = null,
        int? timeoutSeconds = null,
        Exception? innerException = null)
        : base(BuildMessage(reason, stage, redactedDiagnostic, timeoutSeconds), innerException)
    {
        Reason = reason;
        Stage = stage;
        TimeoutSeconds = timeoutSeconds;
        string cleaned = SshOutputSanitizer.Clean(redactedDiagnostic ?? string.Empty).Trim();
        Diagnostic = cleaned.Length > 4_096 ? cleaned[..4_096] : cleaned;
    }

    public static string DescribeStage(SshConnectionStage stage) => stage switch
    {
        SshConnectionStage.JumpAuthentication => "跳板 SSH 登录",
        SshConnectionStage.Authentication => "SSH 登录",
        SshConnectionStage.Multiplexing => "建立采集通道",
        SshConnectionStage.Collection => "读取监控数据",
        _ => "SSH 连接"
    };

    public static string DescribeError(SshErrorCode reason, int? timeoutSeconds = null) => reason switch
    {
        SshErrorCode.InvalidConfiguration => "SSH 配置无效。",
        SshErrorCode.HelperUnavailable => "找不到可用的 SSH 辅助组件。",
        SshErrorCode.AlreadyRunning => "该连接已有任务正在执行。",
        SshErrorCode.Cancelled => "连接已取消。",
        SshErrorCode.TimedOut => "SSH 任务超时。",
        SshErrorCode.ConnectionFailed => "SSH 连接失败，请检查地址、端口和网络。",
        SshErrorCode.AuthenticationFailed => "认证失败。已停止尝试，避免反复使用错误凭据。",
        SshErrorCode.AuthenticationRequired => "自动重连需要密码、口令或主机身份确认，请手动开始监控。",
        SshErrorCode.LocalStorageFull => "本地磁盘空间不足，无法准备 SSH 连接资源。",
        SshErrorCode.LocalPreparationFailed => "无法准备本地 SSH 连接。",
        SshErrorCode.FirstSampleTimedOut => $"SSH 已连接，但 {timeoutSeconds ?? 30} 秒内未收到有效的基础指标。请检查远端 shell、/proc 读取权限及采集诊断。",
        SshErrorCode.SampleStreamTimedOut => $"连续 {timeoutSeconds ?? 20} 秒未收到新的基础指标，监控连接已停止。",
        SshErrorCode.HostKeyChanged => "服务器主机密钥已变化。连接已阻止，请核对服务器身份。",
        SshErrorCode.HostTrustFailed => "服务器身份未获信任，连接已停止。",
        SshErrorCode.OutputLimitExceeded => "SSH 输出超过允许大小，任务已停止。",
        SshErrorCode.IpcFailure => "本地辅助通道通信失败。",
        SshErrorCode.IpcPermissionDenied => "当前环境无权建立本地通信通道。",
        SshErrorCode.InvalidMetrics => "服务器返回的采集帧无效或超出大小限制，已停止连接。",
        _ => "SSH 连接发生未知错误。"
    };

    private static string BuildMessage(SshErrorCode reason, SshConnectionStage stage, string? diag, int? timeoutSeconds)
    {
        string summary = $"{DescribeStage(stage)}：{DescribeError(reason, timeoutSeconds)}";
        string cleanDiag = SshOutputSanitizer.Clean(diag ?? string.Empty).Trim();
        return string.IsNullOrEmpty(cleanDiag) ? summary : $"{summary}\n{cleanDiag}";
    }
}

public enum SshAuthenticationRequestKind
{
    HostTrust,
    Password,
    PrivateKeyPassphrase,
    Challenge
}

public sealed record SshAuthenticationRequest(
    Guid Id,
    SshAuthenticationRequestKind Kind,
    string Prompt,
    string? Fingerprint = null,
    string Target = "",
    bool IsJumpHost = false)
{
    public bool CanRemember => Kind is SshAuthenticationRequestKind.Password or SshAuthenticationRequestKind.PrivateKeyPassphrase;
}

public enum SshAuthenticationAction
{
    Provide,
    ApproveHost,
    Cancel,
    RequireUserInteraction
}

public sealed record SshAuthenticationResponse(
    SshAuthenticationAction Action,
    string? Secret = null,
    bool Remember = false)
{
    public static SshAuthenticationResponse Provide(string secret, bool remember = false) =>
        new(SshAuthenticationAction.Provide, secret, remember);

    public static SshAuthenticationResponse ApproveHost() =>
        new(SshAuthenticationAction.ApproveHost);

    public static SshAuthenticationResponse Cancel() =>
        new(SshAuthenticationAction.Cancel);

    public static SshAuthenticationResponse RequireUserInteraction() =>
        new(SshAuthenticationAction.RequireUserInteraction);
}

public delegate Task<SshAuthenticationResponse> SshInteractionHandler(
    SshAuthenticationRequest request,
    CancellationToken cancellationToken);

public sealed record SshConnectionOptions
{
    public required ServerDefinition Server { get; init; }
    public JumpChannel? JumpChannel { get; init; }
    public bool UseSavedCredentials { get; init; } = true;
    public bool AllowsAuthenticationInteraction { get; init; } = true;
    public SshSessionProfile Profile { get; init; } = SshSessionProfile.Monitor;
    public string? NetdExecutablePath { get; init; }
    public string? MeshControlSocketPath { get; init; }
    public bool BypassTun { get; init; }
    public bool KeepAliveEnabled { get; init; } = true;
}

public sealed record SshCommandResult(
    string StandardOutput,
    string StandardError,
    int ExitCode);
