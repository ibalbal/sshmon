using Renci.SshNet;
using SSHMon.Core.Collectors;

namespace SSHMon.Core.Ssh;

/// <summary>
/// Non-intrusively probes the remote interactive PTY shell's current working directory
/// (<c>/proc/&lt;pid&gt;/cwd</c> on Linux, <c>lsof</c> on macOS/BSD) over an existing multiplexed
/// SSH connection without touching user terminal output or shell history.
/// Mirrors macOS <c>SSHInteractiveConnection.probeInteractiveDirectory()</c>.
/// </summary>
public static class SshCwdProber
{
    public const string ProbeCommand =
        """sh -c 'me=$$; sshd_pid=$PPID; if [ -d /proc ]; then p=$me; while [ "$p" -gt 1 ] 2>/dev/null; do comm=$(cat "/proc/$p/comm" 2>/dev/null); case "$comm" in sshd*) sshd_pid=$p; break ;; esac; read -r line < "/proc/$p/stat" 2>/dev/null || break; rest=${line##*) }; set -- $rest; next=$2; [ -n "$next" ] && [ "$next" != "$p" ] || break; p=$next; done; best=""; children=$(cat "/proc/$sshd_pid/task/$sshd_pid/children" 2>/dev/null); if [ -n "$children" ]; then for sp in $children; do [ "$sp" = "$me" ] && continue; read -r line < "/proc/$sp/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "/proc/$sp/cwd" ]; then best=$(readlink "/proc/$sp/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -z "$best" ]; then for d in /proc/[0-9]*; do sp=${d#/proc/}; [ "$sp" = "$me" ] && continue; read -r line < "$d/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; [ "$2" = "$sshd_pid" ] || continue; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "$d/cwd" ]; then best=$(readlink "$d/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -n "$best" ]; then printf "%s" "$best"; exit 0; fi; fi; if command -v pgrep >/dev/null 2>&1 && command -v lsof >/dev/null 2>&1; then for sp in $(pgrep -P "$sshd_pid" 2>/dev/null); do [ "$sp" = "$me" ] && continue; cwd=$(lsof -n -P -a -p "$sp" -d cwd -Fn 2>/dev/null | sed -n "s/^n//p" | head -n 1); if [ -n "$cwd" ]; then printf "%s" "$cwd"; exit 0; fi; done; fi; pwd'""";

    public static async Task<string?> ProbeAsync(
        SshClient client,
        TimeSpan? timeout = null,
        CancellationToken cancellationToken = default)
    {
        if (client is null || !client.IsConnected)
        {
            return null;
        }

        TimeSpan effectiveTimeout = timeout ?? TimeSpan.FromMilliseconds(950);
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(effectiveTimeout);
        CancellationToken ct = timeoutCts.Token;

        try
        {
            return await Task.Run(() =>
            {
                ct.ThrowIfCancellationRequested();
                using var cmd = client.CreateCommand(ProbeCommand);
                cmd.CommandTimeout = timeout ?? TimeSpan.FromMilliseconds(900);
                using var reg = ct.Register(() =>
                {
                    try { cmd.CancelAsync(); } catch { }
                });

                string raw = cmd.Execute();
                if (raw.Length > 4_096)
                {
                    raw = raw[..4_096];
                }

                string cleaned = SshOutputSanitizer.CleanSingleLine(raw).Trim();
                return cleaned.StartsWith('/') ? cleaned : null;
            }, ct).ConfigureAwait(false);
        }
        catch
        {
            return null;
        }
    }
}
