#if os(macOS)
import Foundation
import SSHMonCore

/// Read-only remote POSIX `sh` probe that discovers the 5 canonical AI CLI engines
/// (`claude`, `codex`, `gemini`, `agy`, `opencode`) on a remote SSH host in a single round trip.
/// Uses a strictly literal, zero-interpolation command string with no bashisms.
public enum RemoteAgentDiscovery: Sendable {
    public static let maxOutputBytes = 64 * 1024
    public static let maxPathLength = 4096
    public static let lineMarker = "__AIRTTY_AGENT__"

    /// Strictly literal POSIX `sh -c` probe script (no bashisms, no interpolation, bounded stdout).
    /// Searches `$PATH`, Homebrew, `/usr/local/bin`, `$HOME/.local/bin`, NVM (incl. `alias/default`
    /// and semver-descending `versions/node/*/bin`), FNM (`~/.fnm`, `~/Library/Application Support/fnm`,
    /// `~/.local/share/fnm`), Bun, Volta, npm-global, pnpm, mise, asdf, Cargo, and Go.
    /// Emits tab-delimited sentinel lines:
    /// `__AIRTTY_AGENT__\t<engine>\t<installed:1|0>\t<hasConfig:1|0>\t<binaryPath>\t<configPath>\t<version>`
    public static let probeCommand: String =
        #"sh -c 'set -f; P="${PATH:-}"; for d in /opt/homebrew/bin /opt/homebrew/sbin /usr/local/bin "$HOME/.local/bin" "$HOME/.npm-global/bin" "$HOME/.pnpm" "$HOME/Library/pnpm" "$HOME/.bun/bin" "$HOME/.volta/bin" "$HOME/.local/share/mise/shims" "$HOME/.asdf/shims" "$HOME/.cargo/bin" "$HOME/go/bin"; do [ -n "$d" ] && [ -d "$d" ] && case ":$P:" in *":$d:"*) ;; *) P="${P:+$P:}$d" ;; esac; done; if [ -d "$HOME/.nvm/versions/node" ]; then if [ -f "$HOME/.nvm/alias/default" ]; then nv=$(head -n 1 "$HOME/.nvm/alias/default" 2>/dev/null | tr -d "\r\n "); case "$nv" in *[!A-Za-z0-9._/-]*|*..*|/*) nv="" ;; esac; if [ -n "$nv" ] && [ -f "$HOME/.nvm/alias/$nv" ]; then nv=$(head -n 1 "$HOME/.nvm/alias/$nv" 2>/dev/null | tr -d "\r\n "); fi; case "$nv" in v*) ;; [0-9]*) nv="v$nv" ;; *) nv="" ;; esac; if [ -n "$nv" ] && [ -d "$HOME/.nvm/versions/node/$nv/bin" ]; then d="$HOME/.nvm/versions/node/$nv/bin"; case ":$P:" in *":$d:"*) ;; *) P="${P:+$P:}$d" ;; esac; fi; fi; for v in $(LC_ALL=C ls -1 "$HOME/.nvm/versions/node" 2>/dev/null | sed "s/^v//" | sort -t. -k1,1nr -k2,2nr -k3,3nr | head -n 32); do case "$v" in *[!0-9A-Za-z._-]*) continue ;; esac; if [ -d "$HOME/.nvm/versions/node/v$v/bin" ]; then d="$HOME/.nvm/versions/node/v$v/bin"; elif [ -d "$HOME/.nvm/versions/node/$v/bin" ]; then d="$HOME/.nvm/versions/node/$v/bin"; else continue; fi; case ":$P:" in *":$d:"*) ;; *) P="${P:+$P:}$d" ;; esac; done; fi; for fr in "$HOME/.fnm" "$HOME/Library/Application Support/fnm" "$HOME/.local/share/fnm"; do if [ -d "$fr/aliases/default/bin" ]; then d="$fr/aliases/default/bin"; case ":$P:" in *":$d:"*) ;; *) P="${P:+$P:}$d" ;; esac; fi; if [ -d "$fr/node-versions" ]; then for v in $(LC_ALL=C ls -1 "$fr/node-versions" 2>/dev/null | sed "s/^v//" | sort -t. -k1,1nr -k2,2nr -k3,3nr | head -n 32); do case "$v" in *[!0-9A-Za-z._-]*) continue ;; esac; if [ -d "$fr/node-versions/v$v/installation/bin" ]; then d="$fr/node-versions/v$v/installation/bin"; elif [ -d "$fr/node-versions/$v/installation/bin" ]; then d="$fr/node-versions/$v/installation/bin"; else continue; fi; case ":$P:" in *":$d:"*) ;; *) P="${P:+$P:}$d" ;; esac; done; fi; done; TO=""; if command -v timeout >/dev/null 2>&1; then TO="timeout 2"; elif command -v gtimeout >/dev/null 2>&1; then TO="gtimeout 2"; fi; { printf "\n"; for spec in "claude:.claude" "codex:.codex" "gemini:.gemini" "agy:.gemini/antigravity-cli" "opencode:.config/opencode"; do eng="${spec%%:*}"; rel="${spec#*:}"; cfg="$HOME/$rel"; hc=0; cp=""; if [ -d "$cfg" ]; then hc=1; cp=$(printf "%s" "$cfg" | tr "\t\r\n" "   "); fi; bin=""; bdir=""; old_ifs="$IFS"; IFS=:; for d in $P; do [ -n "$d" ] || continue; if [ -f "$d/$eng" ] && [ -x "$d/$eng" ]; then bin="$d/$eng"; bdir="$d"; break; fi; done; IFS="$old_ifs"; inst=0; bp=""; ver=""; if [ -n "$bin" ]; then inst=1; bp=$(printf "%s" "$bin" | tr "\t\r\n" "   "); if out=$(PATH="$bdir:$P" $TO "$bin" --version </dev/null 2>/dev/null); then ver=$(printf "%s\n" "$out" | head -n 16 | tr "\t\r" "  " | sed -n "/[^ ]/{p;q;}" | head -c 160); fi; if [ -z "$ver" ]; then if out=$(PATH="$bdir:$P" $TO "$bin" --version </dev/null 2>&1); then ver=$(printf "%s\n" "$out" | head -n 16 | tr "\t\r" "  " | sed -n "/[^ ]/{p;q;}" | head -c 160); fi; fi; fi; printf "__AIRTTY_AGENT__\t%s\t%s\t%s\t%s\t%s\t%s\n" "$eng" "$inst" "$hc" "$bp" "$cp" "$ver"; done; } | head -c 65536'"#

    /// Parses stdout returned by `probeCommand` into deterministic 5-engine discovery entries.
    /// Ignores noisy MOTD banners, malformed lines, and unknown engines; returns all 5 canonical
    /// descriptors in `AgentCLICatalog.all` order with missing engines marked uninstalled.
    public static func parseProbeOutput(
        _ output: String,
        nodeID: String,
        now: Date = Date()
    ) -> [DetectedAgentCLI] {
        let normalizedNodeID = nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "remote"
            : nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        let probedAtUnixMs = Int64(now.timeIntervalSince1970 * 1000)

        let rawData = Data(output.utf8)
        let boundedString: String
        if rawData.count > maxOutputBytes {
            boundedString = String(decoding: rawData.prefix(maxOutputBytes), as: UTF8.self)
        } else {
            boundedString = output
        }

        let normalizedNewlines = boundedString
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var parsedByEngine: [String: DetectedAgentCLI] = [:]
        let prefix = lineMarker + "\t"

        for rawLine in normalizedNewlines.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            guard line.hasPrefix(prefix) else { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            // Expected: marker, engine, installed, hasConfig, binaryPath, configPath, version...
            guard fields.count >= 6 else { continue }

            let engineKey = String(fields[1]).trimmingCharacters(in: .whitespaces).lowercased()
            guard let descriptor = AgentCLICatalog.descriptor(for: engineKey) else { continue }
            guard parsedByEngine[descriptor.engine] == nil else { continue }

            let installedFlag = String(fields[2]).trimmingCharacters(in: .whitespaces)
            let configFlag = String(fields[3]).trimmingCharacters(in: .whitespaces)
            let rawBinPath = sanitizeFieldPath(String(fields[4]))
            let rawConfigPath = sanitizeFieldPath(String(fields[5]))
            let rawVersion = fields.count > 6
                ? fields[6...].map(String.init).joined(separator: " ")
                : ""

            let isInstalled = (installedFlag == "1") && rawBinPath != nil
            let hasConfigDir = (configFlag == "1") && rawConfigPath != nil
            let version = isInstalled ? AgentCLICatalog.extractVersion(from: rawVersion) : nil

            parsedByEngine[descriptor.engine] = DetectedAgentCLI.from(
                descriptor: descriptor,
                nodeID: normalizedNodeID,
                isInstalled: isInstalled,
                binaryPath: isInstalled ? rawBinPath : nil,
                version: version,
                hasConfigDir: hasConfigDir,
                configPath: hasConfigDir ? rawConfigPath : nil,
                probedAtUnixMs: probedAtUnixMs
            )
        }

        return AgentCLICatalog.all.map { descriptor in
            parsedByEngine[descriptor.engine] ?? DetectedAgentCLI.from(
                descriptor: descriptor,
                nodeID: normalizedNodeID,
                probedAtUnixMs: probedAtUnixMs
            )
        }
    }

    /// Executes `probeCommand` via the caller-provided SSH exec closure and parses all 5 engines.
    public static func probe(
        nodeID: String,
        now: Date = Date(),
        execute: @Sendable (String) async throws -> String
    ) async throws -> [DetectedAgentCLI] {
        let output = try await execute(probeCommand)
        return parseProbeOutput(output, nodeID: nodeID, now: now)
    }

    private static func sanitizeFieldPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= maxPathLength else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        guard trimmed.hasPrefix("/") else { return nil }
        return trimmed
    }
}
#endif
