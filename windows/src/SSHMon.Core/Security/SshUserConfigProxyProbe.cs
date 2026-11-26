using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;

namespace SSHMon.Core.Security;

/// <summary>
/// Detects whether the user's OpenSSH config (~/.ssh/config) defines an explicit ProxyCommand
/// or ProxyJump for a target host. Mirrors macOS <c>SSHUserConfigProxyProbe</c> so TUN bypass
/// never overrides a user-configured SSH proxy.
/// </summary>
public static class SshUserConfigProxyProbe
{
    private static readonly ConcurrentDictionary<string, (bool DefinesProxy, DateTimeOffset ExpiresAt)> Cache = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Parses <c>ssh -G</c> output and returns true if an active ProxyCommand or ProxyJump is set.
    /// </summary>
    public static bool OutputDefinesProxy(string output)
    {
        if (string.IsNullOrWhiteSpace(output))
        {
            return false;
        }

        using var reader = new StringReader(output);
        string? rawLine;
        while ((rawLine = reader.ReadLine()) is not null)
        {
            string line = rawLine.Trim();
            int space = line.IndexOf(' ');
            if (space <= 0) continue;

            string key = line[..space];
            if (!key.Equals("proxycommand", StringComparison.OrdinalIgnoreCase)
                && !key.Equals("proxyjump", StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            string value = line[(space + 1)..].Trim();
            if (!string.IsNullOrEmpty(value) && !value.Equals("none", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    /// <summary>
    /// Asynchronously checks off-UI-thread whether the user's OpenSSH config specifies a proxy for <paramref name="host"/>.
    /// </summary>
    public static Task<bool> DefinesProxyAsync(string host, string? username = null, CancellationToken cancellationToken = default)
    {
        string trimmedHost = (host ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmedHost))
        {
            return Task.FromResult(false);
        }

        // Fast-path: if ~/.ssh/config doesn't exist, no user SSH proxy can be defined.
        string userConfigPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".ssh",
            "config");
        if (!File.Exists(userConfigPath))
        {
            return Task.FromResult(false);
        }

        cancellationToken.ThrowIfCancellationRequested();

        string user = (username ?? string.Empty).Trim();
        string key = $"{user}@{trimmedHost}";
        DateTimeOffset now = DateTimeOffset.UtcNow;
        if (Cache.TryGetValue(key, out var hit) && hit.ExpiresAt > now)
        {
            return Task.FromResult(hit.DefinesProxy);
        }

        return Task.Run(async () =>
        {
            var (result, cacheable) = await RunProbeAsync(trimmedHost, user, cancellationToken).ConfigureAwait(false);
            if (cacheable)
            {
                Cache[key] = (result, DateTimeOffset.UtcNow.AddSeconds(30));
            }

            return result;
        }, cancellationToken);
    }

    private static async Task<(bool DefinesProxy, bool Cacheable)> RunProbeAsync(string host, string username, CancellationToken ct)
    {
        try
        {
            ct.ThrowIfCancellationRequested();

            var psi = new ProcessStartInfo
            {
                FileName = "ssh",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                RedirectStandardInput = true
            };
            psi.ArgumentList.Add("-G");
            if (!string.IsNullOrEmpty(username))
            {
                psi.ArgumentList.Add("-l");
                psi.ArgumentList.Add(username);
            }
            psi.ArgumentList.Add("--");
            psi.ArgumentList.Add(host);

            using var proc = Process.Start(psi);
            if (proc is null)
            {
                return (false, false);
            }

            try { proc.StandardInput.Close(); } catch { }

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(2));

            Task<string> stdoutTask = proc.StandardOutput.ReadToEndAsync();
            Task<string> stderrTask = proc.StandardError.ReadToEndAsync();

            try
            {
                await proc.WaitForExitAsync(timeoutCts.Token).ConfigureAwait(false);
                string stdout = await stdoutTask.WaitAsync(timeoutCts.Token).ConfigureAwait(false);
                _ = await stderrTask.WaitAsync(timeoutCts.Token).ConfigureAwait(false);
                if (proc.ExitCode != 0)
                {
                    return (true, false); // fail safe without poisoning cache
                }

                return (OutputDefinesProxy(stdout), true);
            }
            catch (OperationCanceledException)
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                // Drain stdout/stderr after kill so streams and tasks finish cleanly without unobserved exceptions
                try { await Task.WhenAll(stdoutTask, stderrTask).WaitAsync(TimeSpan.FromMilliseconds(150)).ConfigureAwait(false); } catch { }

                if (ct.IsCancellationRequested)
                {
                    throw;
                }

                return (true, false); // fail safe on probe timeout, do not cache
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (System.ComponentModel.Win32Exception)
        {
            // OpenSSH ssh.exe is not installed on this Windows host.
            return (false, true);
        }
        catch
        {
            return (true, false);
        }
    }
}
