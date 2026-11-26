using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SSHMon.Core.Models;

public enum ConfigurationArchiveErrorCode
{
    FileTooLarge,
    SymlinkRejected,
    InvalidFormat,
    UnsupportedVersion,
    InvalidEntry
}

public sealed class ConfigurationArchiveException : Exception
{
    public ConfigurationArchiveErrorCode Code { get; }
    public int? UnsupportedVersion { get; }

    public ConfigurationArchiveException(
        ConfigurationArchiveErrorCode code,
        string message,
        int? unsupportedVersion = null,
        Exception? innerException = null)
        : base(message, innerException)
    {
        Code = code;
        UnsupportedVersion = unsupportedVersion;
    }

    public static ConfigurationArchiveException FileTooLarge() =>
        new(ConfigurationArchiveErrorCode.FileTooLarge, "配置文件超过允许大小上限。");

    public static ConfigurationArchiveException SymlinkRejected() =>
        new(ConfigurationArchiveErrorCode.SymlinkRejected, "拒绝导入符号链接文件。");

    public static ConfigurationArchiveException InvalidFormat(Exception? inner = null) =>
        new(ConfigurationArchiveErrorCode.InvalidFormat, "不是有效的 SSH Mon 配置文件（JSON 格式无法解析）。", innerException: inner);

    public static ConfigurationArchiveException Unsupported(int version) =>
        new(ConfigurationArchiveErrorCode.UnsupportedVersion, $"不支持的配置文件版本（v{version}），请升级 SSH Mon 后再试。", version);

    public static ConfigurationArchiveException InvalidEntry(string detail) =>
        new(ConfigurationArchiveErrorCode.InvalidEntry, detail);
}

public sealed record ConfigurationMergeResult(
    int AddedServers,
    int AddedChannels,
    IReadOnlyList<ServerDefinition> Servers,
    IReadOnlyList<JumpChannel> JumpChannels);

/// <summary>
/// Sanitized, credential-free topology archive for backing up or migrating SSH Mon servers and channels.
/// 100% JSON schema compatible with macOS <c>SSHMonConfigurationArchive</c>.
/// </summary>
public sealed record ConfigurationArchive
{
    public const int CurrentSchemaVersion = 1;
    public const int MaximumBytes = 4 * 1024 * 1024;
    public const int MaximumServers = 512;
    public const int MaximumJumpChannels = 128;

    private static readonly JsonSerializerOptions SerializerOptions = CreateSerializerOptions();

    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; init; } = CurrentSchemaVersion;

    [JsonPropertyName("app")]
    public string App { get; init; } = "SSH Mon";

    [JsonPropertyName("exportedAt")]
    public DateTimeOffset ExportedAt { get; init; } = DateTimeOffset.UtcNow;

    [JsonPropertyName("jumpChannels")]
    public List<JumpChannel> JumpChannels { get; init; } = [];

    [JsonPropertyName("servers")]
    public List<ServerDefinition> Servers { get; init; } = [];

    [JsonPropertyName("defaultPanelPreferences")]
    public PanelPreferences DefaultPanelPreferences { get; init; } = new();

    [JsonPropertyName("dockPreferences")]
    public MonitorDockPreferences DockPreferences { get; init; } = new();

    public byte[] Encode()
    {
        var sanitized = this with
        {
            DefaultPanelPreferences = (DefaultPanelPreferences ?? new PanelPreferences()).Sanitize(),
            DockPreferences = (DockPreferences ?? new MonitorDockPreferences()).Sanitize()
        };
        byte[] bytes = JsonSerializer.SerializeToUtf8Bytes(sanitized, SerializerOptions);
        if (bytes.Length > MaximumBytes)
        {
            throw ConfigurationArchiveException.FileTooLarge();
        }

        return bytes;
    }

    public string EncodeToJson() => Encoding.UTF8.GetString(Encode());

    public static ConfigurationArchive DecodeFromFile(string filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            throw ConfigurationArchiveException.InvalidFormat();
        }

        var fileInfo = new FileInfo(filePath);
        if (!fileInfo.Exists)
        {
            throw new FileNotFoundException("找不到指定的配置文件。", filePath);
        }

        if ((fileInfo.Attributes & FileAttributes.ReparsePoint) != 0 || fileInfo.LinkTarget is not null)
        {
            throw ConfigurationArchiveException.SymlinkRejected();
        }

        if (fileInfo.Length > MaximumBytes)
        {
            throw ConfigurationArchiveException.FileTooLarge();
        }

        using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var ms = new MemoryStream((int)Math.Min(Math.Max(fileInfo.Length, 0), MaximumBytes));
        byte[] buffer = new byte[16_384];
        int read;
        while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
        {
            if (ms.Length + read > MaximumBytes)
            {
                throw ConfigurationArchiveException.FileTooLarge();
            }

            ms.Write(buffer, 0, read);
        }

        return Decode(ms.GetBuffer().AsSpan(0, (int)ms.Length));
    }

    public static ConfigurationArchive Decode(ReadOnlySpan<byte> data)
    {
        if (data.Length > MaximumBytes)
        {
            throw ConfigurationArchiveException.FileTooLarge();
        }

        ConfigurationArchive? archive;
        try
        {
            archive = JsonSerializer.Deserialize<ConfigurationArchive>(data, SerializerOptions);
        }
        catch (Exception ex)
        {
            throw ConfigurationArchiveException.InvalidFormat(ex);
        }

        if (archive is null)
        {
            throw ConfigurationArchiveException.InvalidFormat();
        }

        if (archive.SchemaVersion != CurrentSchemaVersion)
        {
            throw ConfigurationArchiveException.Unsupported(archive.SchemaVersion);
        }

        var servers = archive.Servers ?? [];
        var jumpChannels = archive.JumpChannels ?? [];

        if (servers.Count > MaximumServers || jumpChannels.Count > MaximumJumpChannels)
        {
            throw ConfigurationArchiveException.FileTooLarge();
        }

        if (jumpChannels.Any(c => c is null) || servers.Any(s => s is null))
        {
            throw ConfigurationArchiveException.InvalidFormat();
        }

        foreach (var channel in jumpChannels)
        {
            string? message = channel.Validate();
            if (message is not null)
            {
                throw ConfigurationArchiveException.InvalidEntry($"跳板通道「{channel.DisplayName}」无效：{message}");
            }
        }

        var validChannelIds = new HashSet<Guid>(jumpChannels.Select(c => c.Id));
        foreach (var server in servers)
        {
            string? message = server.Validate();
            if (message is not null)
            {
                throw ConfigurationArchiveException.InvalidEntry($"服务器「{server.DisplayName}」无效：{message}");
            }

            if (server.JumpChannelId is Guid jumpId && !validChannelIds.Contains(jumpId))
            {
                throw ConfigurationArchiveException.InvalidEntry($"服务器「{server.DisplayName}」引用的跳板通道不在备份文件中。");
            }
        }

        return archive with
        {
            Servers = servers,
            JumpChannels = jumpChannels,
            DefaultPanelPreferences = (archive.DefaultPanelPreferences ?? new PanelPreferences()).Sanitize(),
            DockPreferences = (archive.DockPreferences ?? new MonitorDockPreferences()).Sanitize()
        };
    }

    public static ConfigurationArchive Decode(string json) =>
        Decode(Encoding.UTF8.GetBytes(json));

    /// <summary>
    /// Lossless deduplicating merge import matching macOS <c>importConfigurationData(_:)</c>.
    /// Existing servers and channels are never overwritten; duplicate endpoints are skipped and jump references remapped.
    /// </summary>
    public ConfigurationMergeResult MergeInto(
        IEnumerable<ServerDefinition> existingServers,
        IEnumerable<JumpChannel> existingChannels)
    {
        var mergedChannels = new List<JumpChannel>(existingChannels);
        var channelIdMap = new Dictionary<Guid, Guid>();
        int addedChannels = 0;

        foreach (var incoming in JumpChannels)
        {
            if (incoming is null)
            {
                continue;
            }

            string inHost = NormalizeHostForMatch(incoming.Host);
            string inUser = NormalizeTrim(incoming.Username);
            var existing = mergedChannels.FirstOrDefault(c =>
                c.Id == incoming.Id
                || (string.Equals(NormalizeHostForMatch(c.Host), inHost, StringComparison.Ordinal)
                    && c.Port == incoming.Port
                    && string.Equals(NormalizeTrim(c.Username), inUser, StringComparison.Ordinal)));

            if (existing is not null)
            {
                channelIdMap[incoming.Id] = existing.Id;
            }
            else
            {
                mergedChannels.Add(incoming);
                channelIdMap[incoming.Id] = incoming.Id;
                addedChannels++;
            }
        }

        var mergedServers = new List<ServerDefinition>(existingServers);
        int addedServers = 0;

        foreach (var rawIncoming in Servers)
        {
            if (rawIncoming is null)
            {
                continue;
            }

            var incoming = rawIncoming;
            if (incoming.JumpChannelId is Guid oldJump && channelIdMap.TryGetValue(oldJump, out Guid mappedJump))
            {
                incoming = incoming with { JumpChannelId = mappedJump };
            }

            string inHost = NormalizeHostForMatch(incoming.Host);
            string inUser = NormalizeTrim(incoming.Username);
            bool duplicate = mergedServers.Any(s =>
                s.Id == incoming.Id
                || (string.Equals(NormalizeHostForMatch(s.Host), inHost, StringComparison.Ordinal)
                    && s.Port == incoming.Port
                    && string.Equals(NormalizeTrim(s.Username), inUser, StringComparison.Ordinal)
                    && s.JumpChannelId == incoming.JumpChannelId
                    && string.Equals(s.PeerNodeId, incoming.PeerNodeId, StringComparison.Ordinal)
                    && s.IsPeerSelfHost == incoming.IsPeerSelfHost));

            if (duplicate)
            {
                continue;
            }

            mergedServers.Add(incoming);
            addedServers++;
        }

        return new ConfigurationMergeResult(addedServers, addedChannels, mergedServers, mergedChannels);
    }

    private static string NormalizeHostForMatch(string? host) =>
        (host ?? string.Empty).Trim().ToLowerInvariant();

    private static string NormalizeTrim(string? value) =>
        (value ?? string.Empty).Trim();

    private static JsonSerializerOptions CreateSerializerOptions()
    {
        var options = new JsonSerializerOptions
        {
            WriteIndented = true,
            PropertyNameCaseInsensitive = true,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
        };
        options.Converters.Add(new Iso8601DateTimeOffsetConverter());
        return options;
    }

    private sealed class Iso8601DateTimeOffsetConverter : JsonConverter<DateTimeOffset>
    {
        private const double AppleReferenceEpochUnixSeconds = 978_307_200.0;
        private const double UnixEpochThresholdSeconds = 1_500_000_000.0;

        public override DateTimeOffset Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            if (reader.TokenType == JsonTokenType.Number && reader.TryGetDouble(out double seconds) && double.IsFinite(seconds))
            {
                // Support Swift JSONEncoder default (seconds since Apple reference date 2001-01-01T00:00:00Z = Unix 978307200)
                // as well as Unix epoch seconds when >= 1_500_000_000 (~2017+).
                double unixSeconds = seconds >= UnixEpochThresholdSeconds
                    ? seconds
                    : seconds + AppleReferenceEpochUnixSeconds;
                double minMs = DateTimeOffset.MinValue.ToUnixTimeMilliseconds();
                double maxMs = DateTimeOffset.MaxValue.ToUnixTimeMilliseconds();
                double clampedMs = Math.Clamp(unixSeconds * 1000.0, minMs, maxMs);
                return DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(clampedMs));
            }

            string? text = reader.GetString();
            if (!string.IsNullOrWhiteSpace(text)
                && DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dto))
            {
                return dto;
            }

            throw new JsonException($"Invalid ISO-8601 timestamp: '{text}'.");
        }

        public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options)
        {
            writer.WriteStringValue(value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ", CultureInfo.InvariantCulture));
        }
    }
}
