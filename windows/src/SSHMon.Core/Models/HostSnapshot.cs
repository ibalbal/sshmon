using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace SSHMon.Core.Models;

[JsonConverter(typeof(CamelCaseEnumJsonConverter<SnapshotConnectionStatus>))]
public enum SnapshotConnectionStatus
{
    Connecting,
    Connected,
    Disconnected,
    Error
}

/// <summary>
/// Small history payload used by SQLite HistoryStore and AlertEvaluator.
/// Matches macOS <c>BasicHistorySample</c>.
/// </summary>
public sealed record BasicHistorySample
{
    public Guid HostId { get; init; }
    public DateTimeOffset SampledAt { get; init; }
    public Guid? SessionId { get; init; }
    public double? CpuPercent { get; init; }
    public double? MemoryPercent { get; init; }
    public string? NetworkSourceId { get; init; }
    public double? ReceiveBytesPerSecond { get; init; }
    public double? SendBytesPerSecond { get; init; }
    public string? DiskSourceId { get; init; }
    public double? ReadBytesPerSecond { get; init; }
    public double? WriteBytesPerSecond { get; init; }
    public double? TemperatureCelsius { get; init; }
    public double? VolumePercent { get; init; }

    public BasicHistorySample(
        Guid hostId,
        DateTimeOffset sampledAt,
        Guid? sessionId = null,
        double? cpuPercent = null,
        double? memoryPercent = null,
        string? networkSourceId = null,
        double? receiveBytesPerSecond = null,
        double? sendBytesPerSecond = null,
        string? diskSourceId = null,
        double? readBytesPerSecond = null,
        double? writeBytesPerSecond = null,
        double? temperatureCelsius = null,
        double? volumePercent = null)
    {
        HostId = hostId;
        SampledAt = sampledAt;
        SessionId = sessionId;
        CpuPercent = SnapshotValidation.ValidPercent(cpuPercent);
        MemoryPercent = SnapshotValidation.ValidPercent(memoryPercent);
        NetworkSourceId = networkSourceId;
        ReceiveBytesPerSecond = SnapshotValidation.ValidRate(receiveBytesPerSecond);
        SendBytesPerSecond = SnapshotValidation.ValidRate(sendBytesPerSecond);
        DiskSourceId = diskSourceId;
        ReadBytesPerSecond = SnapshotValidation.ValidRate(readBytesPerSecond);
        WriteBytesPerSecond = SnapshotValidation.ValidRate(writeBytesPerSecond);
        TemperatureCelsius = SnapshotValidation.ValidTemperature(temperatureCelsius);
        VolumePercent = SnapshotValidation.ValidPercent(volumePercent);
    }

    [JsonIgnore]
    public double?[] NumericValues =>
    [
        CpuPercent,
        MemoryPercent,
        ReceiveBytesPerSecond,
        SendBytesPerSecond,
        ReadBytesPerSecond,
        WriteBytesPerSecond,
        TemperatureCelsius,
        VolumePercent
    ];

    [JsonIgnore]
    public bool IsValid
    {
        get
        {
            if (NetworkSourceId is not null && Encoding.UTF8.GetByteCount(NetworkSourceId) > 512)
            {
                return false;
            }

            if (DiskSourceId is not null && Encoding.UTF8.GetByteCount(DiskSourceId) > 512)
            {
                return false;
            }

            if (CpuPercent is double cpu && (!double.IsFinite(cpu) || cpu is < 0 or > 100))
            {
                return false;
            }

            if (MemoryPercent is double mem && (!double.IsFinite(mem) || mem is < 0 or > 100))
            {
                return false;
            }

            if (VolumePercent is double vol && (!double.IsFinite(vol) || vol is < 0 or > 100))
            {
                return false;
            }

            if (ReceiveBytesPerSecond is double rx && (!double.IsFinite(rx) || rx < 0))
            {
                return false;
            }

            if (SendBytesPerSecond is double tx && (!double.IsFinite(tx) || tx < 0))
            {
                return false;
            }

            if (ReadBytesPerSecond is double rd && (!double.IsFinite(rd) || rd < 0))
            {
                return false;
            }

            if (WriteBytesPerSecond is double wr && (!double.IsFinite(wr) || wr < 0))
            {
                return false;
            }

            if (TemperatureCelsius is double temp && (!double.IsFinite(temp) || temp is < -100 or > 250))
            {
                return false;
            }

            return true;
        }
    }
}

public static class SnapshotValidation
{
    public static double? ValidPercent(double? value) =>
        value is double d && double.IsFinite(d) && d is >= 0 and <= 100 ? d : null;

    public static double? ValidRate(double? value) =>
        value is double d && double.IsFinite(d) && d >= 0 ? d : null;

    public static double? ValidTemperature(double? value) =>
        value is double d && double.IsFinite(d) && d is >= -100 and <= 250 ? d : null;
}

public sealed record SnapshotPoint
{
    [JsonPropertyName("sampledAt")]
    public DateTimeOffset SampledAt { get; init; }

    private readonly double? _value;

    [JsonPropertyName("value")]
    public double? Value
    {
        get => _value;
        init => _value = SnapshotValidation.ValidPercent(value);
    }

    public SnapshotPoint()
    {
    }

    public SnapshotPoint(DateTimeOffset sampledAt, double? value)
    {
        SampledAt = sampledAt;
        Value = value;
    }
}

/// <summary>
/// Public, glanceable values only. Never carries SSH credentials or network addresses.
/// Matches macOS <c>HostSnapshot</c>.
/// </summary>
public sealed record HostSnapshot
{
    public const int MaximumCurvePoints = 120;

    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; init; } = 1;

    [JsonPropertyName("hostID")]
    public Guid HostId { get; init; }

    private readonly string _name = string.Empty;

    [JsonPropertyName("name")]
    public string Name
    {
        get => _name;
        init => _name = SanitizeName(value ?? string.Empty);
    }

    [JsonPropertyName("status")]
    public SnapshotConnectionStatus Status { get; init; }

    [JsonPropertyName("sampledAt")]
    public DateTimeOffset? SampledAt { get; init; }

    private readonly double? _cpuPercent;

    [JsonPropertyName("cpuPercent")]
    public double? CpuPercent
    {
        get => _cpuPercent;
        init => _cpuPercent = SnapshotValidation.ValidPercent(value);
    }

    private readonly double? _memoryPercent;

    [JsonPropertyName("memoryPercent")]
    public double? MemoryPercent
    {
        get => _memoryPercent;
        init => _memoryPercent = SnapshotValidation.ValidPercent(value);
    }

    private readonly double? _temperatureCelsius;

    [JsonPropertyName("temperatureCelsius")]
    public double? TemperatureCelsius
    {
        get => _temperatureCelsius;
        init => _temperatureCelsius = SnapshotValidation.ValidTemperature(value);
    }

    private readonly double? _receiveBytesPerSecond;

    [JsonPropertyName("receiveBytesPerSecond")]
    public double? ReceiveBytesPerSecond
    {
        get => _receiveBytesPerSecond;
        init => _receiveBytesPerSecond = SnapshotValidation.ValidRate(value);
    }

    private readonly double? _sendBytesPerSecond;

    [JsonPropertyName("sendBytesPerSecond")]
    public double? SendBytesPerSecond
    {
        get => _sendBytesPerSecond;
        init => _sendBytesPerSecond = SnapshotValidation.ValidRate(value);
    }

    private readonly double? _diskPercent;

    [JsonPropertyName("diskPercent")]
    public double? DiskPercent
    {
        get => _diskPercent;
        init => _diskPercent = SnapshotValidation.ValidPercent(value);
    }

    private readonly List<SnapshotPoint> _cpuHistory = [];

    [JsonPropertyName("cpuHistory")]
    public List<SnapshotPoint> CpuHistory
    {
        get => _cpuHistory;
        init => _cpuHistory = TrimPoints(value, MaximumCurvePoints);
    }

    private readonly List<SnapshotPoint> _memoryHistory = [];

    [JsonPropertyName("memoryHistory")]
    public List<SnapshotPoint> MemoryHistory
    {
        get => _memoryHistory;
        init => _memoryHistory = TrimPoints(value, MaximumCurvePoints);
    }

    public static bool IsForbiddenNameRune(Rune rune)
    {
        int v = rune.Value;
        if (v <= 0x1F || (v >= 0x7F && v <= 0x9F))
        {
            return true;
        }

        if (v is 0x2028 or 0x2029 or 0xFEFF || (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069))
        {
            return true;
        }

        return false;
    }

    public static string SanitizeName(string raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }

        var sb = new StringBuilder();
        int runeCount = 0;
        foreach (var rune in raw.EnumerateRunes())
        {
            if (IsForbiddenNameRune(rune))
            {
                continue;
            }

            if (runeCount >= 128)
            {
                break;
            }

            sb.Append(rune.ToString());
            runeCount++;
        }

        string trimmed = sb.ToString().Trim();
        if (Encoding.UTF8.GetByteCount(trimmed) <= 1024)
        {
            return trimmed;
        }

        var bounded = new StringBuilder();
        int byteCount = 0;
        foreach (var rune in trimmed.EnumerateRunes())
        {
            int nextBytes = rune.Utf8SequenceLength;
            if (byteCount + nextBytes > 1024)
            {
                break;
            }

            bounded.Append(rune.ToString());
            byteCount += nextBytes;
        }

        return bounded.ToString();
    }

    public HostSnapshot TrimmingHistory(int maxPoints)
    {
        int limit = Math.Clamp(maxPoints, 0, MaximumCurvePoints);
        if (CpuHistory.Count <= limit && MemoryHistory.Count <= limit)
        {
            return this;
        }

        return this with
        {
            CpuHistory = TrimPoints(CpuHistory, limit),
            MemoryHistory = TrimPoints(MemoryHistory, limit)
        };
    }

    public bool IsStale(DateTimeOffset? now = null, double maximumAgeSeconds = 30)
    {
        if (Status != SnapshotConnectionStatus.Connected || !SampledAt.HasValue
            || !double.IsFinite(maximumAgeSeconds) || maximumAgeSeconds <= 0)
        {
            return true;
        }

        double age = ((now ?? DateTimeOffset.UtcNow) - SampledAt.Value).TotalSeconds;
        return age > maximumAgeSeconds || age < -5;
    }

    [JsonIgnore]
    public bool IsValid
    {
        get
        {
            if (SchemaVersion != 1)
            {
                return false;
            }

            if (Encoding.UTF8.GetByteCount(Name) > 1024)
            {
                return false;
            }

            foreach (var rune in Name.EnumerateRunes())
            {
                if (IsForbiddenNameRune(rune))
                {
                    return false;
                }
            }

            if (CpuHistory.Count > MaximumCurvePoints || MemoryHistory.Count > MaximumCurvePoints)
            {
                return false;
            }

            if (CpuHistory.Any(p => p.Value is double v && (!double.IsFinite(v) || v is < 0 or > 100)))
            {
                return false;
            }

            if (MemoryHistory.Any(p => p.Value is double v && (!double.IsFinite(v) || v is < 0 or > 100)))
            {
                return false;
            }

            return true;
        }
    }

    private static List<SnapshotPoint> TrimPoints(IEnumerable<SnapshotPoint>? points, int limit)
    {
        if (points is null || limit <= 0)
        {
            return [];
        }

        var list = points.Where(p => p is not null).ToList();
        if (list.Count <= limit)
        {
            return list;
        }

        return list.GetRange(list.Count - limit, limit);
    }
}

/// <summary>
/// Transport catalog shared with mobile/watch clients. Matches macOS <c>WatchCatalog</c>.
/// </summary>
public sealed record WatchCatalog
{
    public const int MaximumBytes = 4_194_304;
    public const int MaximumHosts = 128;
    public const string Path = "/v1/snapshots";

    private static readonly JsonSerializerOptions WireOptions = CreateWireOptions();

    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; init; } = 1;

    [JsonPropertyName("generatedAt")]
    public DateTimeOffset GeneratedAt { get; init; } = DateTimeOffset.UtcNow;

    [JsonPropertyName("hosts")]
    public List<HostSnapshot> Hosts { get; init; } = [];

    [JsonIgnore]
    public bool IsValid =>
        SchemaVersion == 1
        && Hosts is not null
        && Hosts.Count <= MaximumHosts
        && Hosts.All(h => h is not null && h.IsValid)
        && Hosts.Select(h => h.HostId).Distinct().Count() == Hosts.Count;

    public byte[] Encode()
    {
        if (!IsValid)
        {
            throw new InvalidOperationException("WatchCatalog payload failed validation.");
        }

        byte[] data = JsonSerializer.SerializeToUtf8Bytes(this, WireOptions);
        if (data.Length > MaximumBytes)
        {
            throw new InvalidOperationException("WatchCatalog exceeds 4 MiB limit.");
        }

        return data;
    }

    public static WatchCatalog Decode(ReadOnlySpan<byte> data)
    {
        if (data.Length > MaximumBytes)
        {
            throw new InvalidDataException("WatchCatalog exceeds 4 MiB limit.");
        }

        var catalog = JsonSerializer.Deserialize<WatchCatalog>(data, WireOptions);
        if (catalog is null || !catalog.IsValid)
        {
            throw new InvalidDataException("Invalid WatchCatalog payload.");
        }

        return catalog;
    }

    private static JsonSerializerOptions CreateWireOptions()
    {
        var options = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = true,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
        };
        options.Converters.Add(new UnixMillisecondsDateTimeOffsetConverter());
        return options;
    }

    private sealed class UnixMillisecondsDateTimeOffsetConverter : JsonConverter<DateTimeOffset>
    {
        public override DateTimeOffset Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            if (reader.TokenType == JsonTokenType.Number && reader.TryGetDouble(out double ms) && double.IsFinite(ms))
            {
                double minMs = DateTimeOffset.MinValue.ToUnixTimeMilliseconds();
                double maxMs = DateTimeOffset.MaxValue.ToUnixTimeMilliseconds();
                double clampedMs = Math.Clamp(ms, minMs, maxMs);
                return DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(clampedMs));
            }

            if (reader.TokenType == JsonTokenType.String
                && DateTimeOffset.TryParse(reader.GetString(), out var parsed))
            {
                return parsed;
            }

            throw new JsonException("Invalid WatchCatalog timestamp.");
        }

        public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options)
        {
            writer.WriteNumberValue(value.ToUnixTimeMilliseconds());
        }
    }
}
