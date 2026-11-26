using System.Buffers.Binary;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace SSHMon.Terminal.Transport;

/// <summary>
/// Binary frame codec for Mesh PEER_PTY streams matching `mesh/netd/streams.go` and `mesh/proto/models.go` byte-for-byte.
/// Header: 1 byte FrameType + 4 byte big-endian uint32 PayloadLength (max 1 MiB).
/// </summary>
public static class MeshPtyFrameCodec
{
    public const byte FrameData = 1;
    public const byte FrameResize = 2;
    public const byte FrameExit = 3;
    public const byte FrameClose = 4;
    public const byte FramePing = 5;
    public const byte FramePong = 6;
    public const byte FrameMigrate = 7;
    public const int MaxFrameBytes = 1024 * 1024;

    public static byte[] EncodeFrame(byte frameType, ReadOnlySpan<byte> payload)
    {
        if (payload.Length > MaxFrameBytes)
        {
            throw new ArgumentOutOfRangeException(nameof(payload), "PTY frame exceeds 1 MiB limit.");
        }

        byte[] packet = new byte[5 + payload.Length];
        packet[0] = frameType;
        BinaryPrimitives.WriteUInt32BigEndian(packet.AsSpan(1, 4), (uint)payload.Length);
        if (!payload.IsEmpty)
        {
            payload.CopyTo(packet.AsSpan(5));
        }
        return packet;
    }

    public static byte[] EncodeResize(int cols, int rows)
    {
        string json = $"{{\"cols\":{Math.Clamp(cols, 1, 65535)},\"rows\":{Math.Clamp(rows, 1, 65535)}}}";
        return EncodeFrame(FrameResize, Encoding.UTF8.GetBytes(json));
    }

    public static int ParseExitCode(ReadOnlySpan<byte> payload)
    {
        if (payload.IsEmpty)
        {
            return 0;
        }
        try
        {
            using var doc = JsonDocument.Parse(payload.ToArray());
            if (doc.RootElement.TryGetProperty("exitCode", out var prop) && prop.TryGetInt32(out int code))
            {
                return code;
            }
        }
        catch
        {
        }
        return 0;
    }

    public static async ValueTask<(byte FrameType, byte[] Payload)?> ReadFrameAsync(
        Stream stream,
        CancellationToken cancellationToken)
    {
        byte[] header = new byte[5];
        if (!await ReadExactAsync(stream, header, cancellationToken).ConfigureAwait(false))
        {
            return null;
        }

        byte frameType = header[0];
        uint length = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(1, 4));
        if (length > MaxFrameBytes)
        {
            throw new InvalidDataException($"Mesh PTY frame length {length} exceeds {MaxFrameBytes} byte limit.");
        }

        if (length == 0)
        {
            return (frameType, Array.Empty<byte>());
        }

        byte[] payload = new byte[length];
        if (!await ReadExactAsync(stream, payload, cancellationToken).ConfigureAwait(false))
        {
            return null;
        }

        return (frameType, payload);
    }

    private static async ValueTask<bool> ReadExactAsync(Stream stream, byte[] buffer, CancellationToken ct)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(offset, buffer.Length - offset), ct).ConfigureAwait(false);
            if (read <= 0)
            {
                return false;
            }
            offset += read;
        }
        return true;
    }
}

public sealed record MeshPeerPtyOptions
{
    /// <summary>
    /// Local sshmon-netd control endpoint: default `control.sock` (AF_UNIX), a pointer file whose
    /// contents start with `tcp://`, or a direct localhost TCP address (`tcp://127.0.0.1:17422`).
    /// </summary>
    public required string ControlEndpoint { get; init; }
    public required string PeerNodeId { get; init; }
    public string TermType { get; init; } = "xterm-256color";

    /// <summary>
    /// Optional explicit control token sent via `X-SSHMon-Control-Token`.
    /// When omitted, automatically read from `&lt;stateDir&gt;\control.token` beside `ControlEndpoint`.
    /// </summary>
    public string? ControlToken { get; init; }
    public string? ControlTokenPath { get; init; }

    /// <summary>
    /// Persistent resumable PTY session ID. Auto-generated when omitted to enable seamless
    /// lossless `sessionId` + `resumeOffset` reattach on transient QUIC / Wi-Fi drops.
    /// </summary>
    public string? SessionId { get; init; }
    public bool EnableAutoResume { get; init; } = true;
    public TimeSpan MaxReconnectWindow { get; init; } = TimeSpan.FromMinutes(10);
}

/// <summary>
/// Native transport connecting directly to `sshmon-netd.exe` local control channel for
/// Mesh PEER_PTY streams (`DATA=1`, `RESIZE=2`, `EXIT=3`, `CLOSE=4`, `PING=5`, `PONG=6`)
/// with lossless `sessionId` + `resumeOffset` session resumption.
/// </summary>
public sealed class MeshPeerPtyTransport : ITerminalTransport
{
    private readonly MeshPeerPtyOptions _options;
    private readonly SemaphoreSlim _writeLock = new(1, 1);

    private Socket? _socket;
    private NetworkStream? _stream;
    private CancellationTokenSource? _sessionCts;
    private Task? _sessionLoopTask;

    private volatile bool _isConnected;
    private volatile bool _explicitCloseRequested;
    private int _disposed;
    private int _cols = 80;
    private int _rows = 24;
    private ulong _receivedBytes;
    private string _linkType = "direct";
    private long _lastPingTimestamp;

    public string SessionId { get; }
    public ulong ResumeOffset => Volatile.Read(ref _receivedBytes);
    public bool IsConnected => _isConnected;
    public string RouteLabel => string.Equals(_linkType, "relay", StringComparison.OrdinalIgnoreCase)
        ? "Mesh 加密中继"
        : "Mesh 加密直连";

    public event EventHandler<ReadOnlyMemory<byte>>? DataReceived;
    public event EventHandler<TerminalTransportStatusChangedEventArgs>? StatusChanged;
    public event EventHandler<int>? RttUpdated;

    public MeshPeerPtyTransport(MeshPeerPtyOptions options)
    {
        _options = options ?? throw new ArgumentNullException(nameof(options));
        SessionId = SanitizeSessionId(options.SessionId) ??
                    (options.EnableAutoResume ? $"win-{Guid.NewGuid():N}" : string.Empty);
    }

    public async Task ConnectAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);

        await DisconnectAsync(cancellationToken).ConfigureAwait(false);
        _cols = Math.Max(2, cols);
        _rows = Math.Max(1, rows);
        _explicitCloseRequested = false;
        _receivedBytes = 0;

        RaiseStatus(TerminalTransportStatus.Connecting, $"Connecting to Mesh peer {_options.PeerNodeId}...");

        try
        {
            // Perform initial handshake synchronously so connection errors surface immediately to caller
            var initial = await OpenBridgeAsync(isResumeAttempt: false, cancellationToken).ConfigureAwait(false);
            _socket = initial.Socket;
            _stream = initial.Stream;
            _isConnected = true;
            RaiseStatus(TerminalTransportStatus.Connected, $"Connected ({RouteLabel})");

            _sessionCts = new CancellationTokenSource();
            _sessionLoopTask = Task.Run(() => RunSessionWithResumeAsync(initial.PrefetchedBytes, _sessionCts.Token), CancellationToken.None);
        }
        catch (Exception ex)
        {
            _isConnected = false;
            CloseCurrentSocket();
            RaiseStatus(TerminalTransportStatus.Failed, ex.Message);
            throw;
        }
    }

    public async Task SendAsync(ReadOnlyMemory<byte> data, CancellationToken cancellationToken = default)
    {
        if (!_isConnected || data.IsEmpty || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        const int maxChunk = 32 * 1024;
        bool acquired = false;
        try
        {
            await _writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
            acquired = true;

            var stream = _stream;
            if (stream is null || !_isConnected)
            {
                return;
            }

            // Hold _writeLock across the entire payload so 32 KiB chunks never interleave mid-UTF-8 sequence
            int offset = 0;
            while (offset < data.Length)
            {
                int len = Math.Min(maxChunk, data.Length - offset);
                byte[] frame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameData, data.Span.Slice(offset, len));
                await stream.WriteAsync(frame, cancellationToken).ConfigureAwait(false);
                offset += len;
            }

            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (acquired)
            {
                try { _writeLock.Release(); } catch (ObjectDisposedException) { }
            }
        }
    }

    public async Task ResizeAsync(int cols, int rows, CancellationToken cancellationToken = default)
    {
        _cols = Math.Max(2, cols);
        _rows = Math.Max(1, rows);
        if (!_isConnected || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        byte[] frame = MeshPtyFrameCodec.EncodeResize(_cols, _rows);
        try
        {
            await WriteFrameLockedAsync(frame, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
        }
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        _explicitCloseRequested = true;
        bool wasConnected = _isConnected;

        if (_isConnected && !string.IsNullOrEmpty(SessionId) && Volatile.Read(ref _disposed) == 0)
        {
            try
            {
                using var closeTimeout = new CancellationTokenSource(TimeSpan.FromMilliseconds(250));
                byte[] closeFrame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameClose, ReadOnlySpan<byte>.Empty);
                await WriteFrameLockedAsync(closeFrame, closeTimeout.Token).ConfigureAwait(false);
            }
            catch
            {
            }
        }

        _isConnected = false;

        var cts = _sessionCts;
        _sessionCts = null;
        if (cts is not null)
        {
            try { await cts.CancelAsync().ConfigureAwait(false); } catch { }
        }

        CloseCurrentSocket();

        var loopTask = _sessionLoopTask;
        _sessionLoopTask = null;
        if (loopTask is not null)
        {
            try { await loopTask.WaitAsync(TimeSpan.FromMilliseconds(800)).ConfigureAwait(false); } catch { }
        }

        try { cts?.Dispose(); } catch { }

        if (wasConnected)
        {
            RaiseStatus(TerminalTransportStatus.Ended, "Disconnected");
        }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        await DisconnectAsync().ConfigureAwait(false);
        _writeLock.Dispose();
    }

    private async Task RunSessionWithResumeAsync(byte[] initialPrefetched, CancellationToken ct)
    {
        byte[] prefetched = initialPrefetched;
        TimeSpan backoff = TimeSpan.FromMilliseconds(400);
        DateTimeOffset? disconnectedSince = null;

        try
        {
            while (!ct.IsCancellationRequested)
            {
                using var attemptCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var pingTask = Task.Run(() => KeepalivePingLoopAsync(attemptCts.Token), CancellationToken.None);

                Stream activeStream = prefetched.Length > 0
                    ? new PrefixedStream(prefetched, _stream!)
                    : _stream!;
                prefetched = Array.Empty<byte>();

                bool exitedCleanly = false;
                bool migratedToDirect = false;
                int exitCode = 0;
                Exception? readError = null;

                try
                {
                    while (!attemptCts.IsCancellationRequested)
                    {
                        var frame = await MeshPtyFrameCodec.ReadFrameAsync(activeStream, attemptCts.Token).ConfigureAwait(false);
                        if (frame is null)
                        {
                            break;
                        }

                        var (frameType, payload) = frame.Value;
                        switch (frameType)
                        {
                            case MeshPtyFrameCodec.FrameData:
                                if (payload.Length > 0)
                                {
                                    Interlocked.Add(ref _receivedBytes, (ulong)payload.Length);
                                    DataReceived?.Invoke(this, payload);
                                }
                                break;

                            case MeshPtyFrameCodec.FramePong:
                                long sentTicks = Interlocked.Exchange(ref _lastPingTimestamp, 0);
                                if (sentTicks > 0)
                                {
                                    double ms = Stopwatch.GetElapsedTime(sentTicks).TotalMilliseconds;
                                    RttUpdated?.Invoke(this, Math.Max(1, (int)Math.Round(ms)));
                                }
                                break;

                            case MeshPtyFrameCodec.FramePing:
                                _ = WriteFrameLockedAsync(
                                    MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FramePong, ReadOnlySpan<byte>.Empty),
                                    attemptCts.Token);
                                break;

                            case MeshPtyFrameCodec.FrameMigrate:
                                // Peer upgraded from LinkRelay -> LinkDirect; reattach immediately (0ms) onto LinkDirect!
                                migratedToDirect = true;
                                break;

                            case MeshPtyFrameCodec.FrameExit:
                                exitCode = MeshPtyFrameCodec.ParseExitCode(payload);
                                exitedCleanly = true;
                                break;
                        }

                        if (exitedCleanly || migratedToDirect)
                        {
                            break;
                        }
                    }
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested)
                {
                    return;
                }
                catch (Exception ex)
                {
                    readError = ex;
                }
                finally
                {
                    await attemptCts.CancelAsync().ConfigureAwait(false);
                    try { await pingTask.ConfigureAwait(false); } catch { }
                    _isConnected = false;
                    CloseCurrentSocket();
                }

                if (exitedCleanly)
                {
                    RaiseStatus(TerminalTransportStatus.Ended, $"Remote shell exited (code {exitCode})");
                    return;
                }

                if (ct.IsCancellationRequested || _explicitCloseRequested)
                {
                    return;
                }

                if (string.IsNullOrEmpty(SessionId) || !_options.EnableAutoResume)
                {
                    RaiseStatus(TerminalTransportStatus.Failed, readError?.Message ?? "Mesh PTY stream closed unexpectedly.");
                    return;
                }

                // Seamless reattach with `sessionId` + `resumeOffset`! (0ms delay on Relay -> Direct hot migration)
                DateTimeOffset disconnectStart = disconnectedSince ?? DateTimeOffset.UtcNow;
                disconnectedSince = disconnectStart;
                bool skipFirstDelay = migratedToDirect;
                if (!migratedToDirect)
                {
                    RaiseStatus(TerminalTransportStatus.Reconnecting, $"Reattaching session {SessionId} at offset {ResumeOffset}...");
                }

                while (!ct.IsCancellationRequested)
                {
                    TimeSpan remaining = _options.MaxReconnectWindow - (DateTimeOffset.UtcNow - disconnectStart);
                    if (remaining <= TimeSpan.Zero)
                    {
                        RaiseStatus(TerminalTransportStatus.Failed, "Mesh PTY session resume timed out.");
                        return;
                    }

                    if (skipFirstDelay)
                    {
                        skipFirstDelay = false;
                    }
                    else
                    {
                        TimeSpan delay = backoff < remaining ? backoff : remaining;
                        await Task.Delay(delay, ct).ConfigureAwait(false);
                    }

                    remaining = _options.MaxReconnectWindow - (DateTimeOffset.UtcNow - disconnectStart);
                    if (remaining <= TimeSpan.Zero)
                    {
                        RaiseStatus(TerminalTransportStatus.Failed, "Mesh PTY session resume timed out.");
                        return;
                    }

                    // Bound each resume attempt so a hung connect/handshake cannot outlive MaxReconnectWindow
                    TimeSpan perAttemptCap = TimeSpan.FromSeconds(10);
                    TimeSpan attemptTimeout = remaining < perAttemptCap ? remaining : perAttemptCap;

                    try
                    {
                        using var attemptConnectCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        attemptConnectCts.CancelAfter(attemptTimeout);

                        var resumed = await OpenBridgeAsync(isResumeAttempt: true, attemptConnectCts.Token).ConfigureAwait(false);
                        if (!resumed.Resumed)
                        {
                            // Remote daemon restarted or does not support session resume
                            try
                            {
                                byte[] closeFrame = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FrameClose, ReadOnlySpan<byte>.Empty);
                                await resumed.Stream.WriteAsync(closeFrame, attemptConnectCts.Token).ConfigureAwait(false);
                            }
                            catch { }
                            resumed.Stream.Dispose();
                            resumed.Socket.Dispose();
                            RaiseStatus(TerminalTransportStatus.Failed, "Remote PTY session expired or daemon does not support resume.");
                            return;
                        }

                        if (resumed.BaseOffset > ResumeOffset)
                        {
                            Interlocked.Exchange(ref _receivedBytes, resumed.BaseOffset);
                        }

                        _socket = resumed.Socket;
                        _stream = resumed.Stream;
                        prefetched = resumed.PrefetchedBytes;
                        _isConnected = true;
                        disconnectedSince = null;
                        backoff = TimeSpan.FromMilliseconds(400);
                        RaiseStatus(TerminalTransportStatus.Connected, $"Resumed ({RouteLabel})");
                        break;
                    }
                    catch (OperationCanceledException) when (ct.IsCancellationRequested)
                    {
                        return;
                    }
                    catch (Exception ex) when (IsFatalAttachError(ex.Message))
                    {
                        RaiseStatus(TerminalTransportStatus.Failed, ex.Message);
                        return;
                    }
                    catch
                    {
                        backoff = TimeSpan.FromMilliseconds(Math.Min(5000, backoff.TotalMilliseconds * 2));
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private async Task KeepalivePingLoopAsync(CancellationToken ct)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(4));
        try
        {
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                if (!_isConnected)
                {
                    break;
                }
                Interlocked.Exchange(ref _lastPingTimestamp, Stopwatch.GetTimestamp());
                byte[] ping = MeshPtyFrameCodec.EncodeFrame(MeshPtyFrameCodec.FramePing, ReadOnlySpan<byte>.Empty);
                await WriteFrameLockedAsync(ping, ct).ConfigureAwait(false);
            }
        }
        catch
        {
        }
    }

    private async Task WriteFrameLockedAsync(byte[] frame, CancellationToken ct)
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        bool acquired = false;
        try
        {
            await _writeLock.WaitAsync(ct).ConfigureAwait(false);
            acquired = true;

            var stream = _stream;
            if (stream is not null && _isConnected)
            {
                await stream.WriteAsync(frame, ct).ConfigureAwait(false);
                await stream.FlushAsync(ct).ConfigureAwait(false);
            }
        }
        catch (ObjectDisposedException)
        {
        }
        finally
        {
            if (acquired)
            {
                try { _writeLock.Release(); } catch (ObjectDisposedException) { }
            }
        }
    }

    private sealed record BridgeHandshakeResult(
        Socket Socket,
        NetworkStream Stream,
        byte[] PrefetchedBytes,
        bool Resumed,
        ulong BaseOffset,
        ulong CurrentOffset);

    private async Task<BridgeHandshakeResult> OpenBridgeAsync(bool isResumeAttempt, CancellationToken ct)
    {
        string resolvedEndpoint = ResolveControlEndpoint(_options.ControlEndpoint);
        string? controlToken = ResolveControlToken(_options);

        Socket socket = await ConnectControlSocketAsync(resolvedEndpoint, ct).ConfigureAwait(false);
        NetworkStream? stream = null;
        try
        {
            stream = new NetworkStream(socket, ownsSocket: false);
            string httpReq = BuildUpgradeRequest(
                _options.PeerNodeId,
                _cols,
                _rows,
                _options.TermType,
                SessionId,
                isResumeAttempt ? ResumeOffset : null,
                controlToken);

            await stream.WriteAsync(Encoding.ASCII.GetBytes(httpReq), ct).ConfigureAwait(false);
            await stream.FlushAsync(ct).ConfigureAwait(false);

            // Read HTTP/1.1 101 Switching Protocols headers without losing trailing PTY frame bytes
            var (statusCode, headers, leftover) = await ReadHttpUpgradeResponseAsync(stream, ct).ConfigureAwait(false);
            if (statusCode != 101)
            {
                string detail = Encoding.UTF8.GetString(leftover).Trim();
                throw new IOException($"Mesh bridge rejected (HTTP {statusCode}): {detail}");
            }

            bool resumed = headers.TryGetValue("x-sshmon-resumed", out var resVal) &&
                           resVal.Equals("true", StringComparison.OrdinalIgnoreCase);
            ulong baseOffset = headers.TryGetValue("x-sshmon-base-offset", out var boVal) && ulong.TryParse(boVal, out var bo) ? bo : 0;
            ulong currentOffset = headers.TryGetValue("x-sshmon-current-offset", out var coVal) && ulong.TryParse(coVal, out var co) ? co : 0;
            if (headers.TryGetValue("x-sshmon-link-type", out var linkVal) && !string.IsNullOrWhiteSpace(linkVal))
            {
                _linkType = linkVal.Trim();
            }

            return new BridgeHandshakeResult(socket, stream, leftover, resumed, baseOffset, currentOffset);
        }
        catch
        {
            try { stream?.Dispose(); } catch { }
            try { socket.Dispose(); } catch { }
            throw;
        }
    }

    public static string BuildUpgradeRequest(
        string peerNodeId,
        int cols,
        int rows,
        string termType,
        string? sessionId,
        ulong? resumeOffset,
        string? controlToken)
    {
        var query = new StringBuilder();
        query.Append("/v1/bridge/pty?peer=").Append(Uri.EscapeDataString(peerNodeId));
        query.Append("&cols=").Append(cols);
        query.Append("&rows=").Append(rows);
        query.Append("&term=").Append(Uri.EscapeDataString(termType));
        if (!string.IsNullOrEmpty(sessionId))
        {
            query.Append("&sessionId=").Append(Uri.EscapeDataString(sessionId));
            if (resumeOffset.HasValue)
            {
                query.Append("&resumeOffset=").Append(resumeOffset.Value);
            }
        }

        var req = new StringBuilder();
        req.Append("POST ").Append(query).Append(" HTTP/1.1\r\n");
        req.Append("Host: unix\r\n");
        req.Append("Connection: Upgrade\r\n");
        req.Append("Upgrade: sshmon-bridge\r\n");
        if (!string.IsNullOrWhiteSpace(controlToken))
        {
            req.Append("X-SSHMon-Control-Token: ").Append(controlToken.Trim()).Append("\r\n");
        }
        req.Append("Content-Length: 0\r\n\r\n");
        return req.ToString();
    }

    /// <summary>
    /// Resolves `control.sock`: if it is a regular text file whose contents begin with `tcp://`
    /// (Windows loopback TCP fallback written by sshmon-netd.exe), returns that `tcp://` URI;
    /// otherwise returns the original AF_UNIX / TCP endpoint unchanged.
    /// </summary>
    public static string ResolveControlEndpoint(string endpoint)
    {
        string trimmed = endpoint.Trim();
        if (trimmed.StartsWith("tcp://", StringComparison.OrdinalIgnoreCase) ||
            trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
        {
            return trimmed;
        }

        try
        {
            if (File.Exists(trimmed))
            {
                var info = new FileInfo(trimmed);
                // AF_UNIX sockets are reparse points with 0 bytes; Windows TCP fallback files are tiny text files.
                if ((info.Attributes & FileAttributes.ReparsePoint) == 0 && info.Length > 0 && info.Length <= 512)
                {
                    string content = File.ReadAllText(trimmed, Encoding.UTF8).Trim();
                    if (content.StartsWith("tcp://", StringComparison.OrdinalIgnoreCase))
                    {
                        return content;
                    }
                }
            }
        }
        catch
        {
            // Fall through to direct AF_UNIX connect if file cannot be read as regular file
        }

        return trimmed;
    }

    /// <summary>
    /// Resolves the `X-SSHMon-Control-Token` header value from explicit options or sibling `&lt;stateDir&gt;\control.token`.
    /// </summary>
    public static string? ResolveControlToken(MeshPeerPtyOptions options)
    {
        if (!string.IsNullOrWhiteSpace(options.ControlToken))
        {
            return options.ControlToken.Trim();
        }

        string? tokenPath = options.ControlTokenPath;
        if (string.IsNullOrWhiteSpace(tokenPath))
        {
            string ep = options.ControlEndpoint.Trim();
            if (!ep.StartsWith("tcp://", StringComparison.OrdinalIgnoreCase) &&
                !ep.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
            {
                string? dir = Path.GetDirectoryName(ep);
                if (!string.IsNullOrWhiteSpace(dir))
                {
                    tokenPath = Path.Combine(dir, "control.token");
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(tokenPath) && File.Exists(tokenPath))
        {
            try
            {
                string raw = File.ReadAllText(tokenPath, Encoding.UTF8).Trim();
                return string.IsNullOrEmpty(raw) ? null : raw;
            }
            catch
            {
            }
        }

        return null;
    }

    private static async Task<Socket> ConnectControlSocketAsync(string endpoint, CancellationToken ct)
    {
        string trimmed = endpoint.Trim();
        if (trimmed.StartsWith("tcp://", StringComparison.OrdinalIgnoreCase) ||
            trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
        {
            var uri = new Uri(trimmed);
            return await ConnectTcpHostPortAsync(uri.DnsSafeHost, uri.Port, ct).ConfigureAwait(false);
        }

        // Support `[::1]:port`, `127.0.0.1:port`, or `localhost:port`
        if (TryParseHostPortEndpoint(trimmed, out string host, out int port))
        {
            return await ConnectTcpHostPortAsync(host, port, ct).ConfigureAwait(false);
        }

        // Native Windows 10+ / .NET 8 Unix Domain Socket
        var unix = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        try
        {
            await unix.ConnectAsync(new UnixDomainSocketEndPoint(trimmed), ct).ConfigureAwait(false);
            return unix;
        }
        catch
        {
            try { unix.Dispose(); } catch { }
            throw;
        }
    }

    private static bool TryParseHostPortEndpoint(string endpoint, out string host, out int port)
    {
        host = string.Empty;
        port = 0;

        if (endpoint.Contains('\\') || endpoint.Contains('/'))
        {
            return false;
        }

        if (endpoint.StartsWith('['))
        {
            int closeBracket = endpoint.IndexOf(']');
            if (closeBracket > 1 &&
                closeBracket + 2 < endpoint.Length &&
                endpoint[closeBracket + 1] == ':' &&
                int.TryParse(endpoint[(closeBracket + 2)..], out int ipv6Port) &&
                ipv6Port is > 0 and <= 65535)
            {
                host = endpoint[1..closeBracket];
                port = ipv6Port;
                return true;
            }
            return false;
        }

        int colonIdx = endpoint.LastIndexOf(':');
        if (colonIdx > 1 &&
            endpoint.IndexOf(':') == colonIdx &&
            int.TryParse(endpoint[(colonIdx + 1)..], out int parsedPort) &&
            parsedPort is > 0 and <= 65535)
        {
            host = endpoint[..colonIdx];
            port = parsedPort;
            return true;
        }

        return false;
    }

    private static async Task<Socket> ConnectTcpHostPortAsync(string host, int port, CancellationToken ct)
    {
        string cleanHost = host.Trim();
        if (cleanHost.StartsWith('[') && cleanHost.EndsWith(']'))
        {
            cleanHost = cleanHost[1..^1];
        }

        if (IPAddress.TryParse(cleanHost, out var ip))
        {
            var endPoint = new IPEndPoint(ip, port);
            var tcp = new Socket(endPoint.AddressFamily, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
            try
            {
                await tcp.ConnectAsync(endPoint, ct).ConfigureAwait(false);
                return tcp;
            }
            catch
            {
                try { tcp.Dispose(); } catch { }
                throw;
            }
        }

        IPAddress[] addresses = await Dns.GetHostAddressesAsync(cleanHost, ct).ConfigureAwait(false);
        Exception? lastError = null;
        foreach (var addr in addresses)
        {
            var endPoint = new IPEndPoint(addr, port);
            var tcp = new Socket(endPoint.AddressFamily, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
            try
            {
                await tcp.ConnectAsync(endPoint, ct).ConfigureAwait(false);
                return tcp;
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
            {
                lastError = ex;
                try { tcp.Dispose(); } catch { }
            }
            catch
            {
                try { tcp.Dispose(); } catch { }
                throw;
            }
        }

        throw lastError ?? new SocketException((int)SocketError.HostNotFound);
    }

    private static async Task<(int StatusCode, Dictionary<string, string> Headers, byte[] Leftover)> ReadHttpUpgradeResponseAsync(
        Stream stream,
        CancellationToken ct)
    {
        var raw = new List<byte>(512);
        byte[] chunk = new byte[1024];
        int headerEnd = -1;

        while (headerEnd < 0)
        {
            int n = await stream.ReadAsync(chunk, ct).ConfigureAwait(false);
            if (n <= 0)
            {
                throw new EndOfStreamException("Unexpected EOF during Mesh bridge handshake.");
            }
            for (int i = 0; i < n; i++)
            {
                raw.Add(chunk[i]);
            }
            headerEnd = FindHeaderTerminator(raw);
            if (raw.Count > 64 * 1024 && headerEnd < 0)
            {
                throw new InvalidDataException("HTTP upgrade header exceeded 64 KiB.");
            }
        }

        string headerText = Encoding.ASCII.GetString(raw.ToArray(), 0, headerEnd);
        int bodyStart = headerEnd + 4;
        byte[] leftover = bodyStart < raw.Count
            ? raw.GetRange(bodyStart, raw.Count - bodyStart).ToArray()
            : Array.Empty<byte>();

        string[] lines = headerText.Split("\r\n", StringSplitOptions.RemoveEmptyEntries);
        if (lines.Length == 0)
        {
            throw new InvalidDataException("Empty HTTP response from sshmon-netd.");
        }

        string[] statusParts = lines[0].Split(' ');
        int statusCode = statusParts.Length >= 2 && int.TryParse(statusParts[1], out int sc) ? sc : 0;

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 1; i < lines.Length; i++)
        {
            int colon = lines[i].IndexOf(':');
            if (colon > 0)
            {
                headers[lines[i][..colon].Trim()] = lines[i][(colon + 1)..].Trim();
            }
        }

        return (statusCode, headers, leftover);
    }

    private static int FindHeaderTerminator(List<byte> buf)
    {
        for (int i = 0; i <= buf.Count - 4; i++)
        {
            if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n')
            {
                return i;
            }
        }
        return -1;
    }

    private static bool IsFatalAttachError(string message)
    {
        string lower = message.ToLowerInvariant();
        return lower.Contains("unauthorized") ||
               lower.Contains("revoked") ||
               lower.Contains("disabled by target node") ||
               lower.Contains("different peer identity") ||
               lower.Contains("unknown peer") ||
               lower.Contains("has been closed") ||
               lower.Contains("session expired");
    }

    private static string? SanitizeSessionId(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }
        string s = raw.Trim();
        if (s.Length > 128)
        {
            return null;
        }
        foreach (char ch in s)
        {
            if (!char.IsAsciiLetterOrDigit(ch) && ch != '-' && ch != '_')
            {
                return null;
            }
        }
        return s;
    }

    private void CloseCurrentSocket()
    {
        try { _stream?.Dispose(); } catch { }
        _stream = null;
        try { _socket?.Dispose(); } catch { }
        _socket = null;
    }

    private void RaiseStatus(TerminalTransportStatus status, string? message = null)
        => StatusChanged?.Invoke(this, new TerminalTransportStatusChangedEventArgs(status, message));

    private sealed class PrefixedStream : Stream
    {
        private readonly byte[] _prefix;
        private readonly Stream _inner;
        private int _prefixOffset;

        public PrefixedStream(byte[] prefix, Stream inner)
        {
            _prefix = prefix;
            _inner = inner;
        }

        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => _inner.CanWrite;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override void Flush() => _inner.Flush();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => _inner.Write(buffer, offset, count);

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (_prefixOffset < _prefix.Length)
            {
                int avail = Math.Min(count, _prefix.Length - _prefixOffset);
                Buffer.BlockCopy(_prefix, _prefixOffset, buffer, offset, avail);
                _prefixOffset += avail;
                return avail;
            }
            return _inner.Read(buffer, offset, count);
        }

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (_prefixOffset < _prefix.Length)
            {
                int avail = Math.Min(buffer.Length, _prefix.Length - _prefixOffset);
                _prefix.AsMemory(_prefixOffset, avail).CopyTo(buffer);
                _prefixOffset += avail;
                return ValueTask.FromResult(avail);
            }
            return _inner.ReadAsync(buffer, cancellationToken);
        }
    }
}
