namespace SSHMon.Terminal.Transport;

public enum TerminalTransportStatus
{
    Disconnected = 0,
    Connecting = 1,
    Connected = 2,
    Reconnecting = 3,
    Ended = 4,
    Failed = 5
}

public sealed class TerminalTransportStatusChangedEventArgs : EventArgs
{
    public TerminalTransportStatus Status { get; }
    public string? Message { get; }

    public TerminalTransportStatusChangedEventArgs(TerminalTransportStatus status, string? message = null)
    {
        Status = status;
        Message = message;
    }
}

/// <summary>
/// Transport abstraction decoupled from terminal emulation and WPF rendering.
/// Implemented by SSH.NET, Mesh PEER_PTY, and interactive Demo transports.
/// </summary>
public interface ITerminalTransport : IAsyncDisposable
{
    bool IsConnected { get; }
    string RouteLabel { get; }

    event EventHandler<ReadOnlyMemory<byte>>? DataReceived;
    event EventHandler<TerminalTransportStatusChangedEventArgs>? StatusChanged;
    event EventHandler<int>? RttUpdated;

    Task ConnectAsync(int cols, int rows, CancellationToken cancellationToken = default);
    Task SendAsync(ReadOnlyMemory<byte> data, CancellationToken cancellationToken = default);
    Task ResizeAsync(int cols, int rows, CancellationToken cancellationToken = default);
    Task DisconnectAsync(CancellationToken cancellationToken = default);
}
