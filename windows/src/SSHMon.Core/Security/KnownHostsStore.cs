using System.Security.Cryptography;
using System.Text;

namespace SSHMon.Core.Security;

public enum HostKeyVerificationStatus
{
    Matched,
    Unknown,
    Changed
}

public sealed record HostKeyVerificationResult(
    HostKeyVerificationStatus Status,
    string LookupHost,
    string KeyAlgorithm,
    string FingerprintSha256,
    string? ExpectedFingerprintSha256 = null);

public sealed record KnownHostEntry(
    string HostPatterns,
    string KeyAlgorithm,
    string KeyBase64,
    string FingerprintSha256);

/// <summary>
/// Pure-C# OpenSSH <c>known_hosts</c> manager scoped to <c>%APPDATA%\SSHMon\known_hosts</c>.
/// Requires no external <c>ssh-keygen</c>, supports <c>HostKeyAlias</c> isolation for Jump/Mesh endpoints,
/// hashed OpenSSH entries (<c>|1|salt|hash</c>), SHA256 fingerprint verification, key-change blocking, and one-click trust reset.
/// </summary>
public sealed class KnownHostsStore
{
    private readonly object _lock = new();
    private readonly string _appKnownHostsPath;
    private readonly string? _userKnownHostsPath;

    public string AppKnownHostsPath => _appKnownHostsPath;

    public static string DefaultAppKnownHostsPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
        "SSHMon",
        "known_hosts");

    public static string DefaultUserKnownHostsPath => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        ".ssh",
        "known_hosts");

    public KnownHostsStore(
        string? appKnownHostsPath = null,
        bool includeUserKnownHosts = true,
        string? userKnownHostsPath = null)
    {
        _appKnownHostsPath = appKnownHostsPath ?? DefaultAppKnownHostsPath;
        _userKnownHostsPath = includeUserKnownHosts ? (userKnownHostsPath ?? DefaultUserKnownHostsPath) : null;
    }

    public void EnsurePrepared()
    {
        lock (_lock)
        {
            string? dir = Path.GetDirectoryName(_appKnownHostsPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            if (!File.Exists(_appKnownHostsPath))
            {
                File.WriteAllText(_appKnownHostsPath, string.Empty, new UTF8Encoding(false));
            }
        }
    }

    /// <summary>
    /// Computes an OpenSSH-compatible <c>SHA256:...</c> host key fingerprint (unpadded Base64 of SHA-256).
    /// </summary>
    public static string ComputeSha256Fingerprint(byte[] hostKeyBlob)
    {
        byte[] hash = SHA256.HashData(hostKeyBlob);
        return "SHA256:" + Convert.ToBase64String(hash).TrimEnd('=');
    }

    /// <summary>
    /// Builds an isolated <c>HostKeyAlias</c> for Jump or Mesh-routed targets so private IPs like
    /// <c>10.0.0.1</c> behind different bastions/peers never collide.
    /// </summary>
    public static string ComputeHostKeyAlias(
        string host,
        int port,
        Guid? jumpChannelId = null,
        string? peerNodeId = null)
    {
        string normalizedHost = NormalizeHostToken(host, port);
        if (!jumpChannelId.HasValue && string.IsNullOrWhiteSpace(peerNodeId))
        {
            return normalizedHost;
        }

        string scope = jumpChannelId.HasValue
            ? $"jump:{jumpChannelId.Value:D}"
            : $"mesh:{peerNodeId!.Trim()}";
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes($"{scope}\0{normalizedHost}"));
        return $"sshmon-alias-{Convert.ToHexString(hash).ToLowerInvariant()[..24]}";
    }

    public static string NormalizeHostToken(string host, int port)
    {
        string cleanHost = (host ?? string.Empty).Trim().ToLowerInvariant();
        if (cleanHost.StartsWith('[') && cleanHost.EndsWith(']'))
        {
            cleanHost = cleanHost[1..^1];
        }

        return port == 22 ? cleanHost : $"[{cleanHost}]:{port}";
    }

    internal static string NormalizeKeyAlgorithm(string? keyAlgorithm) =>
        (keyAlgorithm ?? string.Empty).Trim() switch
        {
            "rsa-sha2-256" or "rsa-sha2-512" => "ssh-rsa",
            var other => other
        };

    public HostKeyVerificationResult Verify(
        string host,
        int port,
        string keyAlgorithm,
        byte[] hostKeyBlob,
        string? hostKeyAlias = null)
    {
        string lookup = !string.IsNullOrWhiteSpace(hostKeyAlias)
            ? hostKeyAlias.Trim().ToLowerInvariant()
            : NormalizeHostToken(host, port);
        string normalizedAlg = NormalizeKeyAlgorithm(keyAlgorithm);
        string actualBase64 = Convert.ToBase64String(hostKeyBlob);
        string actualFingerprint = ComputeSha256Fingerprint(hostKeyBlob);

        lock (_lock)
        {
            var appEntries = new List<KnownHostEntry>();
            var userEntries = new List<KnownHostEntry>();
            var revokedEntries = new List<KnownHostEntry>();

            CollectMatchingEntries(_appKnownHostsPath, lookup, appEntries, revokedEntries);
            if (!string.IsNullOrEmpty(_userKnownHostsPath)
                && string.IsNullOrWhiteSpace(hostKeyAlias)
                && !string.Equals(_userKnownHostsPath, _appKnownHostsPath, StringComparison.OrdinalIgnoreCase))
            {
                CollectMatchingEntries(_userKnownHostsPath, lookup, userEntries, revokedEntries);
            }

            // Revoked host keys are always blocked, even if a matching non-revoked entry also exists.
            foreach (var revoked in revokedEntries)
            {
                if (string.Equals(NormalizeKeyAlgorithm(revoked.KeyAlgorithm), normalizedAlg, StringComparison.Ordinal)
                    && string.Equals(revoked.KeyBase64, actualBase64, StringComparison.Ordinal))
                {
                    return new HostKeyVerificationResult(
                        HostKeyVerificationStatus.Changed,
                        lookup,
                        normalizedAlg,
                        actualFingerprint,
                        "REVOKED");
                }
            }

            // App-managed known_hosts entries take precedence over stale conflicting entries in ~/.ssh/known_hosts
            // (so after resetting trust + re-trusting in app, a stale user known_hosts entry cannot permanently block).
            if (appEntries.Count > 0)
            {
                foreach (var entry in appEntries)
                {
                    if (string.Equals(NormalizeKeyAlgorithm(entry.KeyAlgorithm), normalizedAlg, StringComparison.Ordinal)
                        && string.Equals(entry.KeyBase64, actualBase64, StringComparison.Ordinal))
                    {
                        return new HostKeyVerificationResult(
                            HostKeyVerificationStatus.Matched,
                            lookup,
                            normalizedAlg,
                            actualFingerprint,
                            entry.FingerprintSha256);
                    }
                }

                var sameAlgApp = appEntries.FirstOrDefault(e =>
                    string.Equals(NormalizeKeyAlgorithm(e.KeyAlgorithm), normalizedAlg, StringComparison.Ordinal));
                var conflictingApp = sameAlgApp ?? appEntries[0];

                return new HostKeyVerificationResult(
                    HostKeyVerificationStatus.Changed,
                    lookup,
                    normalizedAlg,
                    actualFingerprint,
                    conflictingApp.FingerprintSha256);
            }

            if (userEntries.Count == 0)
            {
                return new HostKeyVerificationResult(
                    HostKeyVerificationStatus.Unknown,
                    lookup,
                    normalizedAlg,
                    actualFingerprint);
            }

            foreach (var entry in userEntries)
            {
                if (string.Equals(NormalizeKeyAlgorithm(entry.KeyAlgorithm), normalizedAlg, StringComparison.Ordinal)
                    && string.Equals(entry.KeyBase64, actualBase64, StringComparison.Ordinal))
                {
                    return new HostKeyVerificationResult(
                        HostKeyVerificationStatus.Matched,
                        lookup,
                        normalizedAlg,
                        actualFingerprint,
                        entry.FingerprintSha256);
                }
            }

            var sameAlgUser = userEntries.FirstOrDefault(e =>
                string.Equals(NormalizeKeyAlgorithm(e.KeyAlgorithm), normalizedAlg, StringComparison.Ordinal));
            var conflictingUser = sameAlgUser ?? userEntries[0];

            return new HostKeyVerificationResult(
                HostKeyVerificationStatus.Changed,
                lookup,
                normalizedAlg,
                actualFingerprint,
                conflictingUser.FingerprintSha256);
        }
    }

    public void TrustHostKey(
        string host,
        int port,
        string keyAlgorithm,
        byte[] hostKeyBlob,
        string? hostKeyAlias = null)
    {
        string lookup = !string.IsNullOrWhiteSpace(hostKeyAlias)
            ? hostKeyAlias.Trim().ToLowerInvariant()
            : NormalizeHostToken(host, port);
        string normalizedAlg = NormalizeKeyAlgorithm(keyAlgorithm);
        string keyBase64 = Convert.ToBase64String(hostKeyBlob);

        lock (_lock)
        {
            EnsurePrepared();
            var lines = ReadAllLinesSafe(_appKnownHostsPath);
            var filtered = new List<string>(lines.Count + 1);
            foreach (string line in lines)
            {
                if (TryParseLine(line, out var marker, out string patterns, out string alg, out _)
                    && marker == KnownHostMarker.None
                    && MatchesPatternList(patterns, lookup)
                    && string.Equals(NormalizeKeyAlgorithm(alg), normalizedAlg, StringComparison.Ordinal))
                {
                    // Replace previous entry for the same host+algorithm
                    continue;
                }

                filtered.Add(line);
            }

            filtered.Add($"{lookup} {normalizedAlg} {keyBase64}");
            WriteLinesAtomic(_appKnownHostsPath, filtered);
        }
    }

    public int ResetHostTrust(string host, int port, string? hostKeyAlias = null)
    {
        var targets = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (!string.IsNullOrWhiteSpace(hostKeyAlias))
        {
            // Strictly isolated: when an alias is given, ONLY remove entries matching that alias
            // so direct-host entries for the same private IP are never wiped.
            targets.Add(hostKeyAlias.Trim().ToLowerInvariant());
        }
        else
        {
            string normalized = NormalizeHostToken(host, port);
            if (!string.IsNullOrEmpty(normalized))
            {
                targets.Add(normalized);
            }

            string cleanHost = (host ?? string.Empty).Trim().ToLowerInvariant();
            if (cleanHost.StartsWith('[') && cleanHost.EndsWith(']'))
            {
                cleanHost = cleanHost[1..^1];
            }

            if (!string.IsNullOrEmpty(cleanHost))
            {
                if (port == 22)
                {
                    targets.Add(cleanHost);
                    targets.Add($"[{cleanHost}]:22");
                }
                else
                {
                    targets.Add($"[{cleanHost}]:{port}");
                }
            }
        }

        if (targets.Count == 0)
        {
            return 0;
        }

        lock (_lock)
        {
            if (!File.Exists(_appKnownHostsPath))
            {
                return 0;
            }

            var fileInfo = new FileInfo(_appKnownHostsPath);
            if ((fileInfo.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                return 0;
            }

            var lines = ReadAllLinesSafe(_appKnownHostsPath);
            var remaining = new List<string>(lines.Count);
            int removed = 0;

            foreach (string line in lines)
            {
                if (TryParseLine(line, out var marker, out string patterns, out _, out _)
                    && marker == KnownHostMarker.None
                    && targets.Any(t => MatchesPatternList(patterns, t)))
                {
                    removed++;
                    continue;
                }

                remaining.Add(line);
            }

            if (removed > 0)
            {
                WriteLinesAtomic(_appKnownHostsPath, remaining);
            }

            return removed;
        }
    }

    private enum KnownHostMarker
    {
        None,
        Revoked
    }

    private static void CollectMatchingEntries(
        string path,
        string lookupHost,
        List<KnownHostEntry> normalResults,
        List<KnownHostEntry> revokedResults)
    {
        if (!File.Exists(path))
        {
            return;
        }

        foreach (string line in ReadAllLinesSafe(path))
        {
            if (!TryParseLine(line, out var marker, out string patterns, out string alg, out string keyBase64))
            {
                continue;
            }

            if (!MatchesPatternList(patterns, lookupHost))
            {
                continue;
            }

            try
            {
                byte[] blob = Convert.FromBase64String(keyBase64);
                var entry = new KnownHostEntry(patterns, alg, keyBase64, ComputeSha256Fingerprint(blob));
                if (marker == KnownHostMarker.Revoked)
                {
                    revokedResults.Add(entry);
                }
                else
                {
                    normalResults.Add(entry);
                }
            }
            catch (FormatException)
            {
                // Ignore malformed key entry
            }
        }
    }

    private static bool TryParseLine(
        string rawLine,
        out KnownHostMarker marker,
        out string patterns,
        out string algorithm,
        out string keyBase64)
    {
        marker = KnownHostMarker.None;
        patterns = string.Empty;
        algorithm = string.Empty;
        keyBase64 = string.Empty;

        string trimmed = rawLine.Trim();
        if (string.IsNullOrEmpty(trimmed) || trimmed.StartsWith('#'))
        {
            return false;
        }

        string[] parts = trimmed.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        int offset = 0;
        if (parts.Length >= 4 && parts[0].StartsWith('@'))
        {
            if (string.Equals(parts[0], "@revoked", StringComparison.OrdinalIgnoreCase))
            {
                marker = KnownHostMarker.Revoked;
                offset = 1;
            }
            else
            {
                // Skip @cert-authority and any unknown markers instead of treating CA keys as regular host keys
                return false;
            }
        }

        if (parts.Length - offset < 3)
        {
            return false;
        }

        patterns = parts[offset];
        algorithm = parts[offset + 1];
        keyBase64 = parts[offset + 2];
        return true;
    }

    internal static bool MatchesPatternList(string patternList, string hostToken)
    {
        bool matched = false;
        foreach (string rawPattern in patternList.Split(',', StringSplitOptions.RemoveEmptyEntries))
        {
            string pattern = rawPattern.Trim();
            if (string.IsNullOrEmpty(pattern))
            {
                continue;
            }

            if (pattern.StartsWith('!'))
            {
                if (MatchesSinglePattern(pattern[1..], hostToken))
                {
                    return false;
                }
            }
            else if (MatchesSinglePattern(pattern, hostToken))
            {
                matched = true;
            }
        }

        return matched;
    }

    private static bool MatchesSinglePattern(string pattern, string hostToken)
    {
        if (pattern.StartsWith("|1|", StringComparison.Ordinal))
        {
            return MatchesHashedPattern(pattern, hostToken);
        }

        if (!pattern.Contains('*') && !pattern.Contains('?'))
        {
            return string.Equals(pattern, hostToken, StringComparison.OrdinalIgnoreCase);
        }

        return WildcardMatch(pattern.ToLowerInvariant(), hostToken.ToLowerInvariant());
    }

    private static bool MatchesHashedPattern(string hashed, string hostToken)
    {
        // Format: |1|<base64-salt>|<base64-hmac-sha1>
        string[] segments = hashed.Split('|');
        if (segments.Length != 4 || segments[1] != "1")
        {
            return false;
        }

        try
        {
            byte[] salt = Convert.FromBase64String(segments[2]);
            byte[] expected = Convert.FromBase64String(segments[3]);
            using var hmac = new HMACSHA1(salt);
            byte[] actual = hmac.ComputeHash(Encoding.UTF8.GetBytes(hostToken));
            return CryptographicOperations.FixedTimeEquals(actual, expected);
        }
        catch
        {
            return false;
        }
    }

    private static bool WildcardMatch(string pattern, string text)
    {
        int p = 0, t = 0, starIdx = -1, matchIdx = 0;
        while (t < text.Length)
        {
            if (p < pattern.Length && (pattern[p] == '?' || pattern[p] == text[t]))
            {
                p++;
                t++;
            }
            else if (p < pattern.Length && pattern[p] == '*')
            {
                starIdx = p++;
                matchIdx = t;
            }
            else if (starIdx != -1)
            {
                p = starIdx + 1;
                t = ++matchIdx;
            }
            else
            {
                return false;
            }
        }

        while (p < pattern.Length && pattern[p] == '*')
        {
            p++;
        }

        return p == pattern.Length;
    }

    private static List<string> ReadAllLinesSafe(string path)
    {
        try
        {
            return File.ReadAllLines(path, Encoding.UTF8).ToList();
        }
        catch
        {
            return [];
        }
    }

    private static void WriteLinesAtomic(string path, IEnumerable<string> lines)
    {
        string? dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        string temp = path + ".tmp-" + Guid.NewGuid().ToString("N")[..8];
        string content = string.Join("\n", lines);
        if (content.Length > 0)
        {
            content += "\n";
        }

        try
        {
            File.WriteAllText(temp, content, new UTF8Encoding(false));
            File.Move(temp, path, overwrite: true);
        }
        catch
        {
            try { if (File.Exists(temp)) File.Delete(temp); } catch { }
            throw;
        }
    }
}
