using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace SSHMon.App.Shell;

/// <summary>
/// Enforces single-instance execution per Windows user session via a named <see cref="Mutex"/>
/// and forwards CLI arguments / <c>sshmon://</c> deep-link URIs from secondary launches to the
/// running primary instance over a same-user <see cref="NamedPipeServerStream"/>.
/// </summary>
public sealed class SingleInstanceManager : IDisposable
{
    public const string MutexName = @"Local\SSHMon.Windows.SingleInstance.v1";
    public const string PipeName = "SSHMon.Windows.Ipc.v1";

    private static readonly UTF8Encoding Utf8NoBom = new(encoderShouldEmitUTF8Identifier: false);

    private readonly object _gate = new();
    private readonly Mutex _mutex;
    private readonly bool _ownsMutex;
    private CancellationTokenSource? _cts;
    private Task? _listenTask;
    private bool _disposed;

    /// <summary>True when this process acquired the per-user single-instance mutex.</summary>
    public bool IsPrimaryInstance => _ownsMutex;

    /// <summary>
    /// Raised on a background thread when a secondary instance forwards its command-line arguments
    /// (including <c>sshmon://</c> deep-link URIs) to this primary instance.
    /// </summary>
    public event Action<string[]>? SecondaryInstanceActivated;

    public SingleInstanceManager()
    {
        _mutex = new Mutex(initiallyOwned: false, name: MutexName);
        try
        {
            _ownsMutex = _mutex.WaitOne(0, exitContext: false);
        }
        catch (AbandonedMutexException)
        {
            // Previous primary exited abnormally; ownership now belongs to this process.
            _ownsMutex = true;
            AppLog.Info("SingleInstanceManager recovered an abandoned primary mutex.");
        }

        if (_ownsMutex)
        {
            StartListening();
        }
    }

    /// <summary>
    /// Ensures the background IPC named-pipe listener is running (idempotent; automatically started
    /// for the primary instance on construction).
    /// </summary>
    public void StartListening()
    {
        if (!_ownsMutex) return;

        lock (_gate)
        {
            if (_disposed || _listenTask is not null) return;
            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            _listenTask = Task.Run(() => ListenLoopAsync(token), token);
        }
    }

    /// <summary>
    /// Connects to the running primary instance's IPC pipe and forwards CLI arguments / deep links.
    /// Returns <see langword="true"/> when the payload was delivered cleanly.
    /// </summary>
    public static bool TryForwardToPrimaryInstance(string[] args, int timeoutMs = 1500)
    {
        try
        {
            using var client = new NamedPipeClientStream(
                ".",
                PipeName,
                PipeDirection.Out,
                PipeOptions.CurrentUserOnly);

            client.Connect(Math.Max(100, timeoutMs));

            string payload = JsonSerializer.Serialize(args ?? Array.Empty<string>());
            using var writer = new StreamWriter(client, Utf8NoBom, bufferSize: 1024, leaveOpen: true);
            writer.WriteLine(payload);
            writer.Flush();
            client.Flush();

            AppLog.Info($"Forwarded {args?.Length ?? 0} argument(s) to primary instance via IPC pipe.");
            return true;
        }
        catch (Exception ex)
        {
            AppLog.Error("Failed to forward arguments to primary instance via IPC pipe", ex);
            return false;
        }
    }

    private async Task ListenLoopAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await using var server = new NamedPipeServerStream(
                    PipeName,
                    PipeDirection.In,
                    NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);

                await server.WaitForConnectionAsync(ct).ConfigureAwait(false);

                using var reader = new StreamReader(server, Utf8NoBom, detectEncodingFromByteOrderMarks: false, bufferSize: 1024, leaveOpen: true);
                string? line = await reader.ReadLineAsync(ct).ConfigureAwait(false);

                string[] forwardedArgs = ParseForwardedArgs(line);
                AppLog.Info($"IPC received secondary instance activation with {forwardedArgs.Length} argument(s).");

                try
                {
                    SecondaryInstanceActivated?.Invoke(forwardedArgs);
                }
                catch (Exception ex)
                {
                    AppLog.Error("SecondaryInstanceActivated handler failed", ex);
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (ObjectDisposedException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                AppLog.Error("SingleInstanceManager IPC listener iteration failed", ex);
                try
                {
                    await Task.Delay(250, ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
            }
        }
    }

    private static string[] ParseForwardedArgs(string? line)
    {
        if (string.IsNullOrWhiteSpace(line))
        {
            return Array.Empty<string>();
        }

        try
        {
            return JsonSerializer.Deserialize<string[]>(line) ?? Array.Empty<string>();
        }
        catch
        {
            return new[] { line.Trim() };
        }
    }

    public void Dispose()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            cts = _cts;
            _cts = null;
        }

        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch { }
            cts.Dispose();
        }

        if (_ownsMutex)
        {
            try
            {
                _mutex.ReleaseMutex();
            }
            catch (ApplicationException)
            {
                // Dispose called from a different thread than the creator; closing handle releases ownership.
            }
            catch (ObjectDisposedException)
            {
            }
        }

        _mutex.Dispose();
    }
}
