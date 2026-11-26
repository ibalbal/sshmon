using System.Text.RegularExpressions;

namespace SSHMon.Core.Security;

/// <summary>
/// Redacts secrets, bearer tokens, private key blocks, and transient passwords from logs and diagnostics.
/// </summary>
public sealed partial class CredentialRedactor
{
    private readonly object _lock = new();
    private readonly HashSet<string> _knownSecrets = new(StringComparer.Ordinal);

    [GeneratedRegex(@"(?i)(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}", RegexOptions.Compiled)]
    private static partial Regex BearerTokenRegex();

    [GeneratedRegex(@"(?i)((?:password|passwd|passphrase|secret|token|authorization)\s*[:=]\s*)([^\s,;""']{3,})", RegexOptions.Compiled)]
    private static partial Regex KeyValueSecretRegex();

    [GeneratedRegex(@"-----BEGIN [A-Z0-9 ]+PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]+PRIVATE KEY-----", RegexOptions.Compiled)]
    private static partial Regex PrivateKeyBlockRegex();

    public void RegisterSecret(string? secret)
    {
        if (string.IsNullOrEmpty(secret) || secret.Length < 2)
        {
            return;
        }

        lock (_lock)
        {
            _knownSecrets.Add(secret);
        }
    }

    public void Clear()
    {
        lock (_lock)
        {
            _knownSecrets.Clear();
        }
    }

    public string Redact(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        string output = RedactStatic(input);

        string[] secrets;
        lock (_lock)
        {
            secrets = _knownSecrets.OrderByDescending(s => s.Length).ToArray();
        }

        foreach (string secret in secrets)
        {
            output = output.Replace(secret, "[REDACTED]", StringComparison.Ordinal);
        }

        return output;
    }

    public static string RedactStatic(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        string result = PrivateKeyBlockRegex().Replace(input, "[REDACTED PRIVATE KEY]");
        result = BearerTokenRegex().Replace(result, "$1[REDACTED]");
        result = KeyValueSecretRegex().Replace(result, "$1[REDACTED]");
        return result;
    }
}
