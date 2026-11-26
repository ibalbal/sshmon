using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace SSHMon.Core.Mesh;

[JsonConverter(typeof(MeshNatTypeConverter))]
public enum MeshNatType
{
    Unknown,
    PublicOrIpv6,
    EasyCone,
    SequentialSymmetric,
    HardSymmetric
}

[JsonConverter(typeof(MeshSubnetModeConverter))]
public enum MeshSubnetMode
{
    None,
    LanAuto,
    CustomList
}

[JsonConverter(typeof(MeshLinkTypeConverter))]
public enum MeshLinkType
{
    Disconnected,
    Direct,
    Relay
}

public static class MeshEnumExtensions
{
    public static string GetDisplayTitle(this MeshNatType natType) => natType switch
    {
        MeshNatType.PublicOrIpv6 => "公网 / IPv6 直通",
        MeshNatType.EasyCone => "锥形 NAT（易穿透）",
        MeshNatType.SequentialSymmetric => "顺序对称 NAT",
        MeshNatType.HardSymmetric => "严格对称 NAT（中继保底）",
        _ => "待探测"
    };

    public static string GetDisplayTitle(this MeshSubnetMode mode) => mode switch
    {
        MeshSubnetMode.LanAuto => "允许本机所在局域网段",
        MeshSubnetMode.CustomList => "仅允许指定网段或 IP(:端口)",
        _ => "不允许访问其他内网机器"
    };
}

public sealed record MeshSubnetPolicy
{
    [JsonPropertyName("mode")]
    public MeshSubnetMode Mode { get; init; } = MeshSubnetMode.None;

    [JsonPropertyName("allowedRules")]
    public List<string> AllowedRules { get; init; } = [];

    /// <summary>
    /// Parses comma/newline/semicolon-separated rules while preserving port lists like <c>10.0.0.0/24:80,443</c>.
    /// </summary>
    public static List<string> ParseRules(string? raw)
    {
        var result = new List<string>();
        if (string.IsNullOrWhiteSpace(raw))
        {
            return result;
        }

        string[] lines = raw.Split(['\r', '\n', ';'], StringSplitOptions.RemoveEmptyEntries);
        foreach (string line in lines)
        {
            foreach (string part in line.Split(',', StringSplitOptions.RemoveEmptyEntries))
            {
                string token = part.Trim();
                if (string.IsNullOrEmpty(token))
                {
                    continue;
                }

                bool isPortContinuation = token.All(c => char.IsAsciiDigit(c) || c is '-' or '*');
                if (isPortContinuation && result.Count > 0 && result[^1].Contains(':'))
                {
                    result[^1] = result[^1] + "," + token;
                }
                else
                {
                    result.Add(token);
                }
            }
        }

        return result;
    }

    public static string FormatRules(IEnumerable<string> rules) => string.Join(", ", rules);
}

public sealed record MeshNodeSelfPolicy
{
    [JsonPropertyName("allowHostMetrics")]
    public bool AllowHostMetrics { get; init; } = true;

    [JsonPropertyName("allowHostPTY")]
    public bool AllowHostPty { get; init; }

    [JsonPropertyName("actAsConnector")]
    public bool ActAsConnector { get; init; }

    [JsonPropertyName("subnetPolicy")]
    public MeshSubnetPolicy SubnetPolicy { get; init; } = new();
}

public sealed record MeshCandidateEndpoint
{
    [JsonPropertyName("addr")]
    public string Addr { get; init; } = string.Empty;

    [JsonPropertyName("kind")]
    public string Kind { get; init; } = string.Empty;

    [JsonPropertyName("stride")]
    public int Stride { get; init; }
}

public sealed record MeshUserInfo
{
    [JsonPropertyName("id")]
    public string Id { get; init; } = string.Empty;

    [JsonPropertyName("username")]
    public string Username { get; init; } = string.Empty;

    [JsonPropertyName("role")]
    public string Role { get; init; } = "user";

    [JsonPropertyName("disabled")]
    public bool Disabled { get; init; }

    [JsonPropertyName("maxNodes")]
    public int MaxNodes { get; init; } = 20;

    [JsonPropertyName("relayKbpsCap")]
    public int RelayKbpsCap { get; init; } = 4096;

    [JsonPropertyName("totpEnabled")]
    public bool TotpEnabled { get; init; }

    [JsonPropertyName("requireNodeApproval")]
    public bool RequireNodeApproval { get; init; }

    [JsonPropertyName("createdAt")]
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UnixEpoch;
}

public sealed record MeshNodeInfo
{
    [JsonPropertyName("id")]
    public string Id { get; init; } = string.Empty;

    [JsonPropertyName("ownerUserId")]
    public string OwnerUserId { get; init; } = string.Empty;

    [JsonPropertyName("ownerUsername")]
    public string OwnerUsername { get; init; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    [JsonPropertyName("hostname")]
    public string Hostname { get; init; } = string.Empty;

    [JsonPropertyName("osType")]
    public string OsType { get; init; } = string.Empty;

    [JsonPropertyName("version")]
    public string Version { get; init; } = string.Empty;

    [JsonPropertyName("publicKey")]
    public string PublicKey { get; init; } = string.Empty;

    [JsonPropertyName("keyFingerprint")]
    public string KeyFingerprint { get; init; } = string.Empty;

    [JsonPropertyName("keyVerified")]
    public bool KeyVerified { get; init; }

    [JsonPropertyName("pendingApproval")]
    public bool PendingApproval { get; init; }

    [JsonPropertyName("natType")]
    public MeshNatType NatType { get; init; } = MeshNatType.Unknown;

    [JsonPropertyName("online")]
    public bool Online { get; init; }

    [JsonPropertyName("endpoints")]
    public List<MeshCandidateEndpoint> Endpoints { get; init; } = [];

    [JsonPropertyName("lanSubnets")]
    public List<string> LanSubnets { get; init; } = [];

    [JsonPropertyName("allowHostMetrics")]
    public bool AllowHostMetrics { get; init; } = true;

    [JsonPropertyName("allowHostPTY")]
    public bool AllowHostPty { get; init; }

    [JsonPropertyName("actAsConnector")]
    public bool ActAsConnector { get; init; }

    [JsonPropertyName("subnetPolicy")]
    public MeshSubnetPolicy SubnetPolicy { get; init; } = new();

    [JsonPropertyName("isSharedWithMe")]
    public bool IsSharedWithMe { get; init; }

    [JsonPropertyName("grantId")]
    public string? GrantId { get; init; }

    [JsonPropertyName("grantTicket")]
    public string? GrantTicket { get; init; }

    [JsonPropertyName("lastSeenAt")]
    public DateTimeOffset LastSeenAt { get; init; } = DateTimeOffset.UnixEpoch;

    [JsonPropertyName("createdAt")]
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UnixEpoch;

    [JsonIgnore]
    public string DisplayName
    {
        get
        {
            if (!string.IsNullOrWhiteSpace(Name)) return Name.Trim();
            if (!string.IsNullOrWhiteSpace(Hostname)) return Hostname.Trim();
            return Id;
        }
    }

    [JsonIgnore]
    public bool CanActAsSubnetEntry =>
        !PendingApproval && SubnetPolicy.Mode != MeshSubnetMode.None && (ActAsConnector || IsSharedWithMe);
}

public sealed record MeshPeerRuntimeStatus
{
    [JsonPropertyName("node")]
    public MeshNodeInfo Node { get; init; } = new();

    [JsonPropertyName("linkType")]
    public MeshLinkType LinkType { get; init; } = MeshLinkType.Disconnected;

    [JsonPropertyName("rttMillis")]
    public long RttMillis { get; init; }

    [JsonPropertyName("remoteAddr")]
    public string? RemoteAddr { get; init; }

    [JsonPropertyName("lastError")]
    public string? LastError { get; init; }

    [JsonPropertyName("keyConflict")]
    public bool KeyConflict { get; init; }

    [JsonIgnore]
    public string Id => Node.Id;
}

public sealed record MeshCreateShareRequest
{
    [JsonPropertyName("nodeId")]
    public string NodeId { get; init; } = string.Empty;

    [JsonPropertyName("note")]
    public string Note { get; init; } = string.Empty;

    [JsonPropertyName("allowHostMetrics")]
    public bool AllowHostMetrics { get; init; } = true;

    [JsonPropertyName("allowHostPTY")]
    public bool AllowHostPty { get; init; }

    [JsonPropertyName("subnetPolicy")]
    public MeshSubnetPolicy SubnetPolicy { get; init; } = new();

    [JsonPropertyName("maxUses")]
    public int MaxUses { get; init; } = 1;

    [JsonPropertyName("maxSessions")]
    public int MaxSessions { get; init; }

    [JsonPropertyName("expiresInSeconds")]
    public long ExpiresInSeconds { get; init; } = 86_400;
}

public sealed record MeshShareCodeInfo
{
    [JsonPropertyName("id")]
    public string Id { get; init; } = string.Empty;

    [JsonPropertyName("code")]
    public string Code { get; init; } = string.Empty;

    [JsonPropertyName("shareUrl")]
    public string ShareUrl { get; init; } = string.Empty;

    [JsonPropertyName("nodeId")]
    public string NodeId { get; init; } = string.Empty;

    [JsonPropertyName("nodeName")]
    public string NodeName { get; init; } = string.Empty;

    [JsonPropertyName("ownerUserId")]
    public string OwnerUserId { get; init; } = string.Empty;

    [JsonPropertyName("ownerUsername")]
    public string OwnerUsername { get; init; } = string.Empty;

    [JsonPropertyName("note")]
    public string Note { get; init; } = string.Empty;

    [JsonPropertyName("allowHostMetrics")]
    public bool AllowHostMetrics { get; init; }

    [JsonPropertyName("allowHostPTY")]
    public bool AllowHostPty { get; init; }

    [JsonPropertyName("subnetPolicy")]
    public MeshSubnetPolicy SubnetPolicy { get; init; } = new();

    [JsonPropertyName("maxUses")]
    public int MaxUses { get; init; }

    [JsonPropertyName("usedCount")]
    public int UsedCount { get; init; }

    [JsonPropertyName("maxSessions")]
    public int MaxSessions { get; init; }

    [JsonPropertyName("expiresAt")]
    public DateTimeOffset? ExpiresAt { get; init; }

    [JsonPropertyName("revokedAt")]
    public DateTimeOffset? RevokedAt { get; init; }

    [JsonPropertyName("createdAt")]
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UnixEpoch;
}

public sealed record MeshShareGrantInfo
{
    [JsonPropertyName("id")]
    public string Id { get; init; } = string.Empty;

    [JsonPropertyName("shareCodeId")]
    public string ShareCodeId { get; init; } = string.Empty;

    [JsonPropertyName("code")]
    public string Code { get; init; } = string.Empty;

    [JsonPropertyName("nodeId")]
    public string NodeId { get; init; } = string.Empty;

    [JsonPropertyName("nodeName")]
    public string NodeName { get; init; } = string.Empty;

    [JsonPropertyName("ownerUserId")]
    public string OwnerUserId { get; init; } = string.Empty;

    [JsonPropertyName("ownerUsername")]
    public string OwnerUsername { get; init; } = string.Empty;

    [JsonPropertyName("granteeUserId")]
    public string GranteeUserId { get; init; } = string.Empty;

    [JsonPropertyName("granteeUsername")]
    public string GranteeUsername { get; init; } = string.Empty;

    [JsonPropertyName("allowHostMetrics")]
    public bool AllowHostMetrics { get; init; }

    [JsonPropertyName("allowHostPTY")]
    public bool AllowHostPty { get; init; }

    [JsonPropertyName("subnetPolicy")]
    public MeshSubnetPolicy SubnetPolicy { get; init; } = new();

    [JsonPropertyName("maxSessions")]
    public int MaxSessions { get; init; }

    [JsonPropertyName("usedSessions")]
    public int UsedSessions { get; init; }

    [JsonPropertyName("expiresAt")]
    public DateTimeOffset? ExpiresAt { get; init; }

    [JsonPropertyName("revokedAt")]
    public DateTimeOffset? RevokedAt { get; init; }

    [JsonPropertyName("grantTicket")]
    public string? GrantTicket { get; init; }

    [JsonPropertyName("createdAt")]
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UnixEpoch;
}

public sealed record MeshDaemonStatus
{
    public const string MinimumRequiredDaemonVersion = "0.7.6";

    [JsonPropertyName("running")]
    public bool Running { get; init; }

    [JsonPropertyName("version")]
    public string Version { get; init; } = string.Empty;

    [JsonPropertyName("pid")]
    public int Pid { get; init; }

    [JsonPropertyName("loggedIn")]
    public bool LoggedIn { get; init; }

    [JsonPropertyName("serverUrl")]
    public string ServerUrl { get; init; } = string.Empty;

    [JsonPropertyName("signalConnected")]
    public bool SignalConnected { get; init; }

    [JsonPropertyName("selfNodeId")]
    public string SelfNodeId { get; init; } = string.Empty;

    [JsonPropertyName("selfPublicKey")]
    public string SelfPublicKey { get; init; } = string.Empty;

    [JsonPropertyName("selfNatType")]
    public MeshNatType SelfNatType { get; init; } = MeshNatType.Unknown;

    [JsonPropertyName("selfPolicy")]
    public MeshNodeSelfPolicy SelfPolicy { get; init; } = new();

    [JsonPropertyName("netPrefs")]
    public MeshNetPreferences NetPrefs { get; init; } = new();

    [JsonPropertyName("portMapStatus")]
    public string PortMapStatus { get; init; } = string.Empty;

    [JsonPropertyName("udpRelayActive")]
    public bool UdpRelayActive { get; init; }

    [JsonPropertyName("user")]
    public MeshUserInfo? User { get; init; }

    [JsonPropertyName("peers")]
    public List<MeshPeerRuntimeStatus> Peers { get; init; } = [];

    [JsonPropertyName("myShares")]
    public List<MeshShareCodeInfo> MyShares { get; init; } = [];

    [JsonPropertyName("receivedGrants")]
    public List<MeshShareGrantInfo> ReceivedGrants { get; init; } = [];

    public static bool IsVersionCompatible(string actual, string minimum = MinimumRequiredDaemonVersion)
    {
        int[] actualParts = ParseVersionComponents(actual);
        int[] minParts = ParseVersionComponents(minimum);
        if (actualParts.Length == 0)
        {
            return false;
        }

        int count = Math.Max(actualParts.Length, minParts.Length);
        for (int i = 0; i < count; i++)
        {
            int lhs = i < actualParts.Length ? actualParts[i] : 0;
            int rhs = i < minParts.Length ? minParts[i] : 0;
            if (lhs != rhs)
            {
                return lhs > rhs;
            }
        }

        return true;
    }

    private static int[] ParseVersionComponents(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return [];
        }

        string trimmed = raw.Trim();
        if (trimmed.StartsWith('v') || trimmed.StartsWith('V'))
        {
            trimmed = trimmed[1..];
        }

        int dash = trimmed.IndexOf('-');
        if (dash >= 0)
        {
            trimmed = trimmed[..dash];
        }

        if (string.IsNullOrEmpty(trimmed))
        {
            return [];
        }

        string[] tokens = trimmed.Split('.');
        int[] result = new int[tokens.Length];
        for (int i = 0; i < tokens.Length; i++)
        {
            if (!int.TryParse(tokens[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out int num) || num < 0)
            {
                return [];
            }

            result[i] = num;
        }

        return result;
    }
}

public sealed record MeshDaemonAuthRequest(
    [property: JsonPropertyName("serverUrl")] string ServerUrl,
    [property: JsonPropertyName("username")] string Username,
    [property: JsonPropertyName("password")] string Password,
    [property: JsonPropertyName("totpCode")] string? TotpCode,
    [property: JsonPropertyName("deviceName")] string DeviceName);

public sealed record MeshApproveNodeRequest(
    [property: JsonPropertyName("nodeId")] string NodeId,
    [property: JsonPropertyName("approved")] bool Approved);

public sealed record MeshTrustPeerKeyRequest(
    [property: JsonPropertyName("nodeId")] string NodeId);

public sealed record MeshRevokeShareRequest(
    [property: JsonPropertyName("shareId")] string ShareId);

public sealed record MeshRevokeGrantRequest(
    [property: JsonPropertyName("grantId")] string GrantId);

public sealed record MeshRedeemShareRequest(
    [property: JsonPropertyName("serverUrl")] string ServerUrl,
    [property: JsonPropertyName("code")] string Code);

public sealed record MeshPingPeerRequest(
    [property: JsonPropertyName("nodeId")] string NodeId);

public sealed record MeshNetPreferences
{
    [JsonPropertyName("enablePortMap")]
    public bool EnablePortMap { get; init; } = true;

    [JsonPropertyName("enablePublicStun")]
    public bool EnablePublicStun { get; init; } = true;

    [JsonPropertyName("directOnly")]
    public bool DirectOnly { get; init; }

    [JsonPropertyName("bypassTun")]
    public bool BypassTun { get; init; } = true;

    [JsonPropertyName("publicStunServers")]
    public List<string>? PublicStunServers { get; init; }
}

public sealed record MeshOkResponse(
    [property: JsonPropertyName("ok")] bool Ok);

public sealed record MeshApiErrorResponse(
    [property: JsonPropertyName("error")] string Error);

/// <summary>
/// Desensitized scalar host telemetry reported to sshmon-server via sshmon-netd (Plan A cloud sync).
/// </summary>
public sealed record MeshScalarHostSnapshot
{
    private static readonly HashSet<string> AllowedStatuses = new(StringComparer.Ordinal)
    {
        "connected", "connecting", "disconnected", "error"
    };

    [JsonPropertyName("hostID")]
    public string HostId { get; init; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    [JsonPropertyName("status")]
    public string Status { get; init; } = "disconnected";

    [JsonPropertyName("sampledAt")]
    public long? SampledAt { get; init; }

    [JsonPropertyName("cpuPercent")]
    public double? CpuPercent { get; init; }

    [JsonPropertyName("memoryPercent")]
    public double? MemoryPercent { get; init; }

    [JsonPropertyName("temperatureCelsius")]
    public double? TemperatureCelsius { get; init; }

    [JsonPropertyName("receiveBytesPerSecond")]
    public double? ReceiveBytesPerSecond { get; init; }

    [JsonPropertyName("sendBytesPerSecond")]
    public double? SendBytesPerSecond { get; init; }

    [JsonPropertyName("diskPercent")]
    public double? DiskPercent { get; init; }

    public static MeshScalarHostSnapshot Create(
        string hostId,
        string name,
        string status,
        DateTimeOffset? sampledAt = null,
        double? cpuPercent = null,
        double? memoryPercent = null,
        double? temperatureCelsius = null,
        double? receiveBytesPerSecond = null,
        double? sendBytesPerSecond = null,
        double? diskPercent = null)
    {
        string normStatus = (status ?? string.Empty).Trim().ToLowerInvariant();
        if (!AllowedStatuses.Contains(normStatus))
        {
            normStatus = "disconnected";
        }

        return new MeshScalarHostSnapshot
        {
            HostId = (hostId ?? string.Empty).Trim(),
            Name = SanitizeName(name ?? string.Empty),
            Status = normStatus,
            SampledAt = sampledAt?.ToUnixTimeMilliseconds(),
            CpuPercent = Models.SnapshotValidation.ValidPercent(cpuPercent),
            MemoryPercent = Models.SnapshotValidation.ValidPercent(memoryPercent),
            TemperatureCelsius = Models.SnapshotValidation.ValidTemperature(temperatureCelsius),
            ReceiveBytesPerSecond = Models.SnapshotValidation.ValidRate(receiveBytesPerSecond),
            SendBytesPerSecond = Models.SnapshotValidation.ValidRate(sendBytesPerSecond),
            DiskPercent = Models.SnapshotValidation.ValidPercent(diskPercent)
        };
    }

    private static string SanitizeName(string raw)
    {
        var sb = new StringBuilder();
        int count = 0;
        foreach (var rune in raw.EnumerateRunes())
        {
            if (Rune.IsControl(rune))
            {
                continue;
            }

            if (count >= 128)
            {
                break;
            }

            sb.Append(rune.ToString());
            count++;
        }

        return sb.ToString();
    }
}

public sealed record MeshSnapshotReportRequest(
    [property: JsonPropertyName("sourceNodeId")] string SourceNodeId,
    [property: JsonPropertyName("hosts")] List<MeshScalarHostSnapshot> Hosts);

public sealed record MeshSnapshotReportResponse
{
    public const int MinimumIntervalSeconds = 2;
    public const int MaximumIntervalSeconds = 60;
    public const int DefaultIntervalSeconds = 15;

    [JsonPropertyName("ok")]
    public bool Ok { get; init; }

    [JsonPropertyName("nextIntervalSeconds")]
    public int NextIntervalSeconds { get; init; } = DefaultIntervalSeconds;

    [JsonIgnore]
    public int ClampedNextIntervalSeconds => ClampIntervalSeconds(NextIntervalSeconds);

    public static int ClampIntervalSeconds(int raw) => Math.Clamp(raw, MinimumIntervalSeconds, MaximumIntervalSeconds);
}

public sealed record MeshWatchTokenResponse(
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("createdAt")] string CreatedAt);

public sealed record MeshParsedShareLink(string Code, string? ServerUrl = null);

/// <summary>
/// Parses raw share codes (<c>SM-8K2P-9X4A</c>) and <c>sshmon://share/SM-8K2P-9X4A?server=https://...</c> URLs.
/// 100% parity with macOS <c>MeshShareLinkParser</c>.
/// </summary>
public static partial class MeshShareLinkParser
{
    [GeneratedRegex(@"^SM-[A-Z0-9]{4,8}(?:-[A-Z0-9]{4,8})+$", RegexOptions.Compiled)]
    private static partial Regex ShareCodeRegex();

    public static MeshParsedShareLink? Parse(string? input)
    {
        string trimmed = (input ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed) || Encoding.UTF8.GetByteCount(trimmed) > 1024)
        {
            return null;
        }

        if (trimmed.StartsWith("sshmon://", StringComparison.OrdinalIgnoreCase))
        {
            if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
            {
                return null;
            }

            return Parse(uri);
        }

        string? normalized = NormalizeCode(trimmed);
        return normalized is null ? null : new MeshParsedShareLink(normalized, null);
    }

    public static MeshParsedShareLink? Parse(Uri uri)
    {
        if (!string.Equals(uri.Scheme, "sshmon", StringComparison.OrdinalIgnoreCase)
            || !string.Equals(uri.Host, "share", StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrEmpty(uri.UserInfo)
            || !uri.IsDefaultPort
            || !string.IsNullOrEmpty(uri.Fragment))
        {
            return null;
        }

        var query = ParseQueryString(uri.Query);
        string[] segments = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        string? rawCode;
        if (segments.Length == 1)
        {
            rawCode = Uri.UnescapeDataString(segments[0]);
        }
        else if (segments.Length == 0 && query.TryGetValue("code", out string? queryCode))
        {
            rawCode = queryCode;
        }
        else
        {
            return null;
        }

        string? normalizedCode = NormalizeCode(rawCode);
        if (normalizedCode is null)
        {
            return null;
        }

        string? validatedServer = null;
        if (query.TryGetValue("server", out string? serverParam))
        {
            string cleanServer = serverParam.Trim();
            if (!string.IsNullOrEmpty(cleanServer))
            {
                validatedServer = ValidateServerUrl(cleanServer);
                if (validatedServer is null)
                {
                    return null;
                }
            }
        }

        return new MeshParsedShareLink(normalizedCode, validatedServer);
    }

    public static string? NormalizeCode(string? raw)
    {
        string upper = (raw ?? string.Empty).Trim().ToUpperInvariant();
        if (Encoding.UTF8.GetByteCount(upper) > 64)
        {
            return null;
        }

        return ShareCodeRegex().IsMatch(upper) ? upper : null;
    }

    public static bool IsLoopbackOrLocalHost(string? rawHost)
    {
        string lower = (rawHost ?? string.Empty).Trim(' ', '\t', '\r', '\n', '[', ']').ToLowerInvariant();
        return lower is "localhost" or "127.0.0.1" or "::1"
            || lower.EndsWith(".localhost", StringComparison.Ordinal)
            || lower.EndsWith(".local", StringComparison.Ordinal);
    }

    public static string? ValidateServerUrl(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed) || Encoding.UTF8.GetByteCount(trimmed) > 512)
        {
            return null;
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            return null;
        }

        string scheme = uri.Scheme.ToLowerInvariant();
        if (scheme is not ("https" or "http"))
        {
            return null;
        }

        if (string.IsNullOrEmpty(uri.Host) || !string.IsNullOrEmpty(uri.UserInfo) || !string.IsNullOrEmpty(uri.Fragment))
        {
            return null;
        }

        if (scheme == "http" && !IsLoopbackOrLocalHost(uri.Host))
        {
            return null;
        }

        return trimmed.TrimEnd('/');
    }

    private static Dictionary<string, string> ParseQueryString(string query)
    {
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        if (string.IsNullOrEmpty(query))
        {
            return map;
        }

        string trimmed = query.StartsWith('?') ? query[1..] : query;
        foreach (string pair in trimmed.Split('&', StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = pair.IndexOf('=');
            if (eq < 0)
            {
                string key = Uri.UnescapeDataString(pair.Replace('+', ' '));
                map.TryAdd(key, string.Empty);
            }
            else
            {
                string key = Uri.UnescapeDataString(pair[..eq].Replace('+', ' '));
                string val = Uri.UnescapeDataString(pair[(eq + 1)..].Replace('+', ' '));
                map.TryAdd(key, val);
            }
        }

        return map;
    }
}

internal sealed class MeshNatTypeConverter : JsonConverter<MeshNatType>
{
    public override MeshNatType Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.GetString() switch
        {
            "public_or_ipv6" => MeshNatType.PublicOrIpv6,
            "easy_cone" => MeshNatType.EasyCone,
            "sequential_symmetric" => MeshNatType.SequentialSymmetric,
            "hard_symmetric" => MeshNatType.HardSymmetric,
            _ => MeshNatType.Unknown
        };

    public override void Write(Utf8JsonWriter writer, MeshNatType value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value switch
        {
            MeshNatType.PublicOrIpv6 => "public_or_ipv6",
            MeshNatType.EasyCone => "easy_cone",
            MeshNatType.SequentialSymmetric => "sequential_symmetric",
            MeshNatType.HardSymmetric => "hard_symmetric",
            _ => "unknown"
        });
}

internal sealed class MeshSubnetModeConverter : JsonConverter<MeshSubnetMode>
{
    public override MeshSubnetMode Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.GetString() switch
        {
            "lan_auto" => MeshSubnetMode.LanAuto,
            "custom_list" => MeshSubnetMode.CustomList,
            _ => MeshSubnetMode.None
        };

    public override void Write(Utf8JsonWriter writer, MeshSubnetMode value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value switch
        {
            MeshSubnetMode.LanAuto => "lan_auto",
            MeshSubnetMode.CustomList => "custom_list",
            _ => "none"
        });
}

internal sealed class MeshLinkTypeConverter : JsonConverter<MeshLinkType>
{
    public override MeshLinkType Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.GetString() switch
        {
            "direct" => MeshLinkType.Direct,
            "relay" => MeshLinkType.Relay,
            _ => MeshLinkType.Disconnected
        };

    public override void Write(Utf8JsonWriter writer, MeshLinkType value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value switch
        {
            MeshLinkType.Direct => "direct",
            MeshLinkType.Relay => "relay",
            _ => "disconnected"
        });
}
