using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using SSHMon.Core.Collectors;

namespace SSHMon.Core.Mesh;

public enum MeshIpcErrorCode
{
    DaemonUnavailable,
    SocketPermissionDenied,
    InvalidSocketPath,
    TimedOut,
    MalformedHttpResponse,
    ResponseTooLarge,
    ApiError,
    DecodingFailed
}

public sealed class MeshIpcException : Exception
{
    public MeshIpcErrorCode Code { get; }
    public int? StatusCode { get; }

    public MeshIpcException(MeshIpcErrorCode code, string message, int? statusCode = null, Exception? inner = null)
        : base(message, inner)
    {
        Code = code;
        StatusCode = statusCode;
    }

    public static MeshIpcException DaemonUnavailable(Exception? inner = null) =>
        new(MeshIpcErrorCode.DaemonUnavailable, "本地组网守护进程（sshmon-netd）尚未就绪。", inner: inner);

    public static MeshIpcException TimedOut(Exception? inner = null) =>
        new(MeshIpcErrorCode.TimedOut, "与组网守护进程通信超时。", inner: inner);

    public static MeshIpcException ResponseTooLarge() =>
        new(MeshIpcErrorCode.ResponseTooLarge, "组网守护进程响应超出安全大小限制。");

    public static MeshIpcException ApiError(int statusCode, string message) =>
        new(MeshIpcErrorCode.ApiError, message, statusCode);
}

public interface IMeshIpcClient
{
    Task<MeshDaemonStatus> GetStatusAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task ShutdownAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> LoginAsync(string serverUrl, string username, string password, string? totpCode, string deviceName, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> RegisterAsync(string serverUrl, string username, string password, string deviceName, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> LogoutAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> UpdateSelfPolicyAsync(MeshNodeSelfPolicy policy, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshShareCodeInfo> CreateShareAsync(MeshCreateShareRequest request, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task RevokeShareAsync(string shareId, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task RevokeGrantAsync(string grantId, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshShareGrantInfo> RedeemShareAsync(string serverUrl, string code, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshPeerRuntimeStatus> PingPeerAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshPeerRuntimeStatus> UpgradePeerDirectAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        PingPeerAsync(nodeId, timeout, cancellationToken);
    Task<MeshDaemonStatus> UpdateNetPreferencesAsync(MeshNetPreferences prefs, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        GetStatusAsync(timeout, cancellationToken);
    Task NotifyNetworkChangedAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;
    Task<MeshDaemonStatus> RefreshPeersAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> ApproveNodeAsync(string nodeId, bool approved, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshDaemonStatus> TrustPeerKeyAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshSnapshotReportResponse> ReportSnapshotsAsync(MeshSnapshotReportRequest request, TimeSpan? timeout = null, CancellationToken cancellationToken = default);
    Task<MeshWatchTokenResponse> CreateWatchTokenAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default);
}

/// <summary>
/// HTTP-over-Unix-Domain-Socket (<c>AF_UNIX</c>) IPC client talking to local <c>sshmon-netd.exe</c>
/// over Windows 10/11 native Unix sockets using <see cref="SocketsHttpHandler"/> + <see cref="UnixDomainSocketEndPoint"/>.
/// 100% endpoint parity with macOS <c>MeshIPCClient</c>.
/// </summary>
public sealed class MeshIpcClient : IMeshIpcClient, IDisposable
{
    public const int MaximumResponseBytes = 4 * 1024 * 1024;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private readonly string _socketPath;
    private readonly string? _controlTokenPath;
    private readonly HttpClient _httpClient;
    private readonly bool _ownsHttpClient;
    private readonly object _tokenLock = new();
    private string? _cachedToken;
    private DateTime _cachedTokenWriteUtc;
    private bool _hasCachedToken;

    public string SocketPath => _socketPath;

    public MeshIpcClient(string socketPath, string? stateDirectory = null)
    {
        _socketPath = socketPath;
        _controlTokenPath = ResolveTokenPath(socketPath, stateDirectory);
        var handler = new SocketsHttpHandler
        {
            PooledConnectionLifetime = TimeSpan.FromMinutes(1),
            ConnectCallback = async (_, ct) =>
            {
                if (string.IsNullOrWhiteSpace(_socketPath) || _socketPath.Contains('\0'))
                {
                    throw new MeshIpcException(MeshIpcErrorCode.InvalidSocketPath, "本地组网控制套接字路径无效。");
                }

                // Support Windows sshmon-netd.exe TCP loopback fallback when control.sock contains "tcp://127.0.0.1:<port>"
                if (TryParseTcpFallbackEndpoint(_socketPath, out var tcpEndPoint))
                {
                    var tcpSocket = new Socket(tcpEndPoint.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
                    try
                    {
                        tcpSocket.NoDelay = true;
                        await tcpSocket.ConnectAsync(tcpEndPoint, ct).ConfigureAwait(false);
                        return new NetworkStream(tcpSocket, ownsSocket: true);
                    }
                    catch
                    {
                        tcpSocket.Dispose();
                        throw;
                    }
                }

                UnixDomainSocketEndPoint unixEndPoint;
                try
                {
                    unixEndPoint = new UnixDomainSocketEndPoint(_socketPath);
                }
                catch (ArgumentOutOfRangeException ex)
                {
                    throw new MeshIpcException(MeshIpcErrorCode.InvalidSocketPath, "本地组网控制套接字路径过长或无效。", inner: ex);
                }

                var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
                try
                {
                    await socket.ConnectAsync(unixEndPoint, ct).ConfigureAwait(false);
                    return new NetworkStream(socket, ownsSocket: true);
                }
                catch
                {
                    socket.Dispose();
                    throw;
                }
            }
        };

        _httpClient = new HttpClient(handler, disposeHandler: true)
        {
            BaseAddress = new Uri("http://localhost"),
            Timeout = Timeout.InfiniteTimeSpan
        };
        _ownsHttpClient = true;
    }

    public MeshIpcClient(HttpClient customHttpClient, string socketPath = "", string? stateDirectory = null)
    {
        _socketPath = socketPath;
        _controlTokenPath = ResolveTokenPath(socketPath, stateDirectory);
        _httpClient = customHttpClient;
        _ownsHttpClient = false;
    }

    public static string? ResolveTokenPath(string socketPath, string? stateDirectory)
    {
        if (!string.IsNullOrWhiteSpace(stateDirectory))
        {
            return Path.Combine(stateDirectory, "control.token");
        }

        string? dir = string.IsNullOrWhiteSpace(socketPath) ? null : Path.GetDirectoryName(socketPath);
        return string.IsNullOrEmpty(dir) ? null : Path.Combine(dir, "control.token");
    }

    public static bool TryParseTcpFallbackEndpoint(string socketPath, out System.Net.IPEndPoint endPoint)
    {
        endPoint = default!;
        try
        {
            var info = new FileInfo(socketPath);
            if (!info.Exists || info.Length is <= 0 or > 256)
            {
                return false;
            }

            string text = File.ReadAllText(socketPath, Encoding.UTF8).Trim();
            if (!text.StartsWith("tcp://", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }

            if (!Uri.TryCreate(text, UriKind.Absolute, out var uri)
                || uri.Port is < 1 or > 65535
                || !System.Net.IPAddress.TryParse(uri.Host.Trim('[', ']'), out var ip)
                || !System.Net.IPAddress.IsLoopback(ip))
            {
                return false;
            }

            endPoint = new System.Net.IPEndPoint(ip, uri.Port);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private string? ReadControlToken(bool forceRefresh = false)
    {
        if (string.IsNullOrWhiteSpace(_controlTokenPath))
        {
            return null;
        }

        lock (_tokenLock)
        {
            try
            {
                var info = new FileInfo(_controlTokenPath);
                if (!info.Exists)
                {
                    _cachedToken = null;
                    _cachedTokenWriteUtc = default;
                    _hasCachedToken = false;
                    return null;
                }

                DateTime writeUtc = info.LastWriteTimeUtc;
                if (!forceRefresh && _hasCachedToken && writeUtc == _cachedTokenWriteUtc)
                {
                    return _cachedToken;
                }

                string token = File.ReadAllText(_controlTokenPath, Encoding.UTF8).Trim();
                _cachedToken = string.IsNullOrEmpty(token) ? null : token;
                _cachedTokenWriteUtc = writeUtc;
                _hasCachedToken = true;
                return _cachedToken;
            }
            catch
            {
                return _hasCachedToken ? _cachedToken : null;
            }
        }
    }

    private void InvalidateCachedToken()
    {
        lock (_tokenLock)
        {
            _hasCachedToken = false;
            _cachedTokenWriteUtc = default;
            _cachedToken = null;
        }
    }

    public Task<MeshDaemonStatus> GetStatusAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<object, MeshDaemonStatus>(HttpMethod.Get, "/v1/status", null, timeout ?? TimeSpan.FromSeconds(5), cancellationToken);

    public async Task ShutdownAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        _ = await SendAsync<object, MeshOkResponse>(HttpMethod.Post, "/v1/shutdown", new { }, timeout ?? TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);

    public Task<MeshDaemonStatus> LoginAsync(
        string serverUrl,
        string username,
        string password,
        string? totpCode,
        string deviceName,
        TimeSpan? timeout = null,
        CancellationToken cancellationToken = default)
    {
        string? cleanTotp = string.IsNullOrWhiteSpace(totpCode) ? null : totpCode.Trim();
        var payload = new MeshDaemonAuthRequest(serverUrl, username, password, cleanTotp, deviceName);
        return SendAsync<MeshDaemonAuthRequest, MeshDaemonStatus>(HttpMethod.Post, "/v1/auth/login", payload, timeout ?? TimeSpan.FromSeconds(20), cancellationToken);
    }

    public Task<MeshDaemonStatus> RegisterAsync(
        string serverUrl,
        string username,
        string password,
        string deviceName,
        TimeSpan? timeout = null,
        CancellationToken cancellationToken = default)
    {
        var payload = new MeshDaemonAuthRequest(serverUrl, username, password, null, deviceName);
        return SendAsync<MeshDaemonAuthRequest, MeshDaemonStatus>(HttpMethod.Post, "/v1/auth/register", payload, timeout ?? TimeSpan.FromSeconds(20), cancellationToken);
    }

    public Task<MeshDaemonStatus> LogoutAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<object, MeshDaemonStatus>(HttpMethod.Post, "/v1/auth/logout", new { }, timeout ?? TimeSpan.FromSeconds(10), cancellationToken);

    public Task<MeshDaemonStatus> UpdateSelfPolicyAsync(MeshNodeSelfPolicy policy, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshNodeSelfPolicy, MeshDaemonStatus>(HttpMethod.Put, "/v1/self-policy", policy, timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public Task<MeshShareCodeInfo> CreateShareAsync(MeshCreateShareRequest request, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshCreateShareRequest, MeshShareCodeInfo>(HttpMethod.Post, "/v1/shares", request, timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public async Task RevokeShareAsync(string shareId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        _ = await SendAsync<MeshRevokeShareRequest, MeshOkResponse>(HttpMethod.Post, "/v1/shares/revoke", new MeshRevokeShareRequest(shareId), timeout ?? TimeSpan.FromSeconds(15), cancellationToken).ConfigureAwait(false);

    public async Task RevokeGrantAsync(string grantId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        _ = await SendAsync<MeshRevokeGrantRequest, MeshOkResponse>(HttpMethod.Post, "/v1/grants/revoke", new MeshRevokeGrantRequest(grantId), timeout ?? TimeSpan.FromSeconds(15), cancellationToken).ConfigureAwait(false);

    public Task<MeshShareGrantInfo> RedeemShareAsync(string serverUrl, string code, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshRedeemShareRequest, MeshShareGrantInfo>(HttpMethod.Post, "/v1/shares/redeem", new MeshRedeemShareRequest(serverUrl, code), timeout ?? TimeSpan.FromSeconds(20), cancellationToken);

    public Task<MeshPeerRuntimeStatus> PingPeerAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshPingPeerRequest, MeshPeerRuntimeStatus>(HttpMethod.Post, "/v1/peers/ping", new MeshPingPeerRequest(nodeId), timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public Task<MeshPeerRuntimeStatus> UpgradePeerDirectAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshPingPeerRequest, MeshPeerRuntimeStatus>(HttpMethod.Post, "/v1/peers/upgrade", new MeshPingPeerRequest(nodeId), timeout ?? TimeSpan.FromSeconds(12), cancellationToken);

    public Task<MeshDaemonStatus> UpdateNetPreferencesAsync(MeshNetPreferences prefs, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshNetPreferences, MeshDaemonStatus>(HttpMethod.Put, "/v1/net-prefs", prefs, timeout ?? TimeSpan.FromSeconds(10), cancellationToken);

    public async Task NotifyNetworkChangedAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        _ = await SendAsync<object, MeshOkResponse>(HttpMethod.Post, "/v1/network-changed", new { }, timeout ?? TimeSpan.FromSeconds(5), cancellationToken).ConfigureAwait(false);

    public Task<MeshDaemonStatus> RefreshPeersAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<object, MeshDaemonStatus>(HttpMethod.Post, "/v1/peers/refresh", new { }, timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public Task<MeshDaemonStatus> ApproveNodeAsync(string nodeId, bool approved, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshApproveNodeRequest, MeshDaemonStatus>(HttpMethod.Post, "/v1/nodes/approve", new MeshApproveNodeRequest(nodeId, approved), timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public Task<MeshDaemonStatus> TrustPeerKeyAsync(string nodeId, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshTrustPeerKeyRequest, MeshDaemonStatus>(HttpMethod.Post, "/v1/peers/trust-key", new MeshTrustPeerKeyRequest(nodeId), timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    public Task<MeshSnapshotReportResponse> ReportSnapshotsAsync(MeshSnapshotReportRequest request, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<MeshSnapshotReportRequest, MeshSnapshotReportResponse>(HttpMethod.Post, "/v1/snapshots/report", request, timeout ?? TimeSpan.FromSeconds(10), cancellationToken);

    public Task<MeshWatchTokenResponse> CreateWatchTokenAsync(TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        SendAsync<object, MeshWatchTokenResponse>(HttpMethod.Post, "/v1/watch/token", new { }, timeout ?? TimeSpan.FromSeconds(15), cancellationToken);

    private async Task<TResponse> SendAsync<TBody, TResponse>(
        HttpMethod method,
        string path,
        TBody? body,
        TimeSpan timeout,
        CancellationToken cancellationToken)
    {
        byte[]? serializedBody = body is not null
            ? JsonSerializer.SerializeToUtf8Bytes(body, JsonOptions)
            : null;

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(timeout);

        string? token = ReadControlToken(forceRefresh: false);

        for (int attempt = 0; attempt < 2; attempt++)
        {
            using var req = new HttpRequestMessage(method, path);
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (!string.IsNullOrEmpty(token))
            {
                req.Headers.TryAddWithoutValidation("X-SSHMon-Control-Token", token);
            }

            if (serializedBody is not null)
            {
                req.Content = new ByteArrayContent(serializedBody);
                req.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
            }

            int statusCode;
            byte[] responseBytes;
            try
            {
                using var response = await _httpClient.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, timeoutCts.Token).ConfigureAwait(false);
                statusCode = (int)response.StatusCode;
                responseBytes = await ReadBoundedResponseAsync(response, timeoutCts.Token).ConfigureAwait(false);
            }
            catch (MeshIpcException)
            {
                throw;
            }
            catch (ArgumentOutOfRangeException ex)
            {
                throw new MeshIpcException(MeshIpcErrorCode.InvalidSocketPath, "本地组网控制套接字路径过长或无效。", inner: ex);
            }
            catch (OperationCanceledException ex) when (!cancellationToken.IsCancellationRequested)
            {
                throw MeshIpcException.TimedOut(ex);
            }
            catch (HttpRequestException ex)
            {
                if (ex.InnerException is MeshIpcException innerIpc)
                {
                    throw innerIpc;
                }

                if (ex.InnerException is ArgumentOutOfRangeException argEx)
                {
                    throw new MeshIpcException(MeshIpcErrorCode.InvalidSocketPath, "本地组网控制套接字路径过长或无效。", inner: argEx);
                }

                if (ex.InnerException is SocketException se && se.SocketErrorCode == SocketError.AccessDenied)
                {
                    throw new MeshIpcException(MeshIpcErrorCode.SocketPermissionDenied, "无权访问本地组网控制通道。", inner: ex);
                }

                throw MeshIpcException.DaemonUnavailable(ex);
            }
            catch (IOException ex)
            {
                throw MeshIpcException.DaemonUnavailable(ex);
            }

            // If daemon rotated control.token, refresh from disk once and retry on HTTP 401
            if (statusCode == 401 && attempt == 0 && !string.IsNullOrWhiteSpace(_controlTokenPath))
            {
                InvalidateCachedToken();
                string? refreshedToken = ReadControlToken(forceRefresh: true);
                if (!string.IsNullOrEmpty(refreshedToken) && !string.Equals(refreshedToken, token, StringComparison.Ordinal))
                {
                    token = refreshedToken;
                    continue;
                }
            }

            if (statusCode is >= 200 and < 300)
            {
                try
                {
                    var decoded = JsonSerializer.Deserialize<TResponse>(responseBytes, JsonOptions);
                    if (decoded is null)
                    {
                        throw new MeshIpcException(MeshIpcErrorCode.DecodingFailed, "组网守护进程返回了空响应。");
                    }

                    return decoded;
                }
                catch (MeshIpcException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    throw new MeshIpcException(MeshIpcErrorCode.DecodingFailed, $"无法解析组网数据：{SshOutputSanitizer.CleanSingleLine(ex.Message)}", inner: ex);
                }
            }

            try
            {
                var apiErr = JsonSerializer.Deserialize<MeshApiErrorResponse>(responseBytes, JsonOptions);
                if (apiErr is not null && !string.IsNullOrWhiteSpace(apiErr.Error))
                {
                    string clean = SshOutputSanitizer.CleanSingleLine(apiErr.Error);
                    if (clean.Length > 512) clean = clean[..512];
                    throw MeshIpcException.ApiError(statusCode, clean);
                }
            }
            catch (MeshIpcException)
            {
                throw;
            }
            catch
            {
                // Fall back to raw text
            }

            string fallback = Encoding.UTF8.GetString(responseBytes, 0, Math.Min(responseBytes.Length, 512)).Trim();
            throw MeshIpcException.ApiError(
                statusCode,
                string.IsNullOrEmpty(fallback) ? $"请求失败（HTTP {statusCode}）" : SshOutputSanitizer.CleanSingleLine(fallback));
        }

        throw MeshIpcException.DaemonUnavailable();
    }

    private static async Task<byte[]> ReadBoundedResponseAsync(HttpResponseMessage response, CancellationToken ct)
    {
        if (response.Content.Headers.ContentLength is long cl && cl > MaximumResponseBytes)
        {
            throw MeshIpcException.ResponseTooLarge();
        }

        await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var ms = new MemoryStream();
        byte[] buffer = new byte[16_384];
        int read;
        while ((read = await stream.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
        {
            if (ms.Length + read > MaximumResponseBytes)
            {
                throw MeshIpcException.ResponseTooLarge();
            }

            ms.Write(buffer, 0, read);
        }

        return ms.ToArray();
    }

    public void Dispose()
    {
        if (_ownsHttpClient)
        {
            _httpClient.Dispose();
        }
    }
}
