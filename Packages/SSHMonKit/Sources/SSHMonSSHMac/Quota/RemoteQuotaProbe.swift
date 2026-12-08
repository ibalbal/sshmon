#if os(macOS)
import Foundation
import SSHMonCore

/// Read-only remote POSIX `sh` probe designed for `PoolLaneBulk` SSH exec channels.
/// Uses a strictly literal, zero-interpolation command string (zero injection surface)
/// that tails the newest `~/.codex/sessions` JSONL file for its latest non-null
/// `rate_limits` record and caps stdout at 64 KiB.
public enum RemoteQuotaProbe: Sendable {
    public static let maxOutputBytes = 64 * 1024
    public static let maxRemoteTailBytes = 256 * 1024

    /// Strictly literal POSIX `sh` one-liner suitable for bulk-lane remote exec.
    /// - Rejects symlinked `sessions` directory and symlinked `.jsonl` files.
    /// - Checks up to 8 most recently modified `.jsonl` files (depth <= 6).
    /// - Reads at most 256 KiB from EOF per candidate (`tail -c 262144`).
    /// - Skips `"rate_limits": null` startup records and caps stdout to 64 KiB (`head -c 65536`).
    /// - Exits `0` with empty stdout when Codex CLI logs do not exist.
    public static let codexSessionsCommand: String =
        #"sh -c 'd="${CODEX_HOME:-$HOME/.codex}/sessions"; [ -d "$d" ] && [ ! -L "$d" ] || exit 0; LC_ALL=C find "$d" -maxdepth 6 -type f -name "*.jsonl" -exec ls -1t -- {} + 2>/dev/null | head -n 8 | while IFS= read -r f; do [ -f "$f" ] && [ ! -L "$f" ] || continue; line=$(tail -c 262144 "$f" 2>/dev/null | grep "\"rate_limits\"" | grep -v "\"rate_limits\":[[:space:]]*null" | tail -n 1); if [ -n "$line" ]; then printf "%s\n" "$line" | head -c 65536; break; fi; done'"#

    /// Parses stdout returned by `codexSessionsCommand` into a `.remoteSessionLog` snapshot.
    /// Returns `nil` when empty, truncated/malformed, or lacking valid rate-limit windows.
    public static func parseCodexProbeOutput(
        _ stdout: String,
        nodeID: String?,
        nowUnixMs: Int64? = nil
    ) -> AgentQuotaSnapshot? {
        parseCodexProbeOutput(Data(stdout.utf8), nodeID: nodeID, nowUnixMs: nowUnixMs)
    }

    /// Parses raw stdout bytes returned by `codexSessionsCommand`, capped to `maxOutputBytes`.
    public static func parseCodexProbeOutput(
        _ stdoutData: Data,
        nodeID: String?,
        nowUnixMs: Int64? = nil
    ) -> AgentQuotaSnapshot? {
        guard !stdoutData.isEmpty else { return nil }
        let bounded = stdoutData.count > maxOutputBytes
            ? Data(stdoutData.prefix(maxOutputBytes))
            : stdoutData
        return LocalCodexQuotaReader.parseJSONLData(
            bounded,
            source: .remoteSessionLog,
            nodeID: nodeID,
            fallbackUpdatedAtUnixMs: nowUnixMs
        )
    }

    /// Executes `codexSessionsCommand` via the caller-provided bulk-lane SSH exec closure
    /// and parses the result into an `AgentQuotaSnapshot`.
    public static func probeCodex(
        nodeID: String?,
        nowUnixMs: Int64? = nil,
        execute: @Sendable (String) async throws -> String
    ) async throws -> AgentQuotaSnapshot? {
        let output = try await execute(codexSessionsCommand)
        return parseCodexProbeOutput(output, nodeID: nodeID, nowUnixMs: nowUnixMs)
    }
}
#endif
