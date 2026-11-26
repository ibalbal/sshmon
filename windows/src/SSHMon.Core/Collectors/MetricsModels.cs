using System.Text.Json.Serialization;
using SSHMon.Core.Models;

namespace SSHMon.Core.Collectors;

[JsonConverter(typeof(CamelCaseEnumJsonConverter<MetricAvailability>))]
public enum MetricAvailability
{
    Available,
    WarmingUp,
    Unavailable,
    PermissionDenied,
    NotInstalled,
    Stale,
    Error
}

public sealed record ModuleStatus(
    MetricAvailability Availability,
    string? Message = null,
    DateTimeOffset? SampledAt = null);

public sealed record HostInfo(
    string Hostname,
    string OperatingSystem,
    string Kernel,
    int CoreCount);

public sealed record CpuUsage(
    double? OverallPercent,
    IReadOnlyDictionary<string, double> PerCore,
    IReadOnlyList<double> LoadAverages);

public sealed record MemoryUsage(
    ulong TotalBytes,
    ulong AvailableBytes,
    ulong UsedBytes,
    ulong SwapTotalBytes,
    ulong SwapUsedBytes,
    ulong CachedBytes)
{
    public double UsedPercent => TotalBytes > 0 ? (double)UsedBytes / TotalBytes * 100.0 : 0.0;
}

public sealed record NetworkInterfaceMetrics(
    string Name,
    ulong ReceivedBytes,
    ulong TransmittedBytes,
    double? ReceiveBytesPerSecond,
    double? TransmitBytesPerSecond,
    ulong ReceiveErrors,
    ulong TransmitErrors,
    ulong ReceiveDrops,
    ulong TransmitDrops,
    IReadOnlyList<string> Addresses,
    bool IsVirtual)
{
    public string Id => Name;
}

public sealed record DiskUsageMetrics(
    string Name,
    int Major,
    int Minor,
    bool IsPartition,
    double? ReadBytesPerSecond,
    double? WriteBytesPerSecond,
    double? ReadIops,
    double? WriteIops,
    double? AverageReadLatencyMilliseconds,
    double? AverageWriteLatencyMilliseconds)
{
    public string Id => $"{Major}:{Minor}:{Name}";
}

public sealed record VolumeUsageMetrics(
    string Filesystem,
    string MountPoint,
    ulong TotalBytes,
    ulong UsedBytes,
    ulong AvailableBytes,
    double CapacityPercent)
{
    public string Id => $"{Filesystem}\0{MountPoint}";
}

public sealed record TemperatureReading(
    string Id,
    string Device,
    string Label,
    double Celsius,
    bool IsCpuCandidate);

public sealed record ProcessUsageMetrics(
    int Pid,
    ulong StartTimeTicks,
    string Name,
    /// <summary>Percentage of whole host CPU capacity, normalized to 0..100.</summary>
    double? CpuPercent,
    ulong ResidentBytes,
    string State)
{
    public string Id => $"{Pid}:{StartTimeTicks}";
}

public sealed record ContainerUsageMetrics(
    string Id,
    string Name,
    string State,
    string Status,
    double? CpuPercent,
    ulong? MemoryBytes,
    ulong? MemoryLimitBytes,
    double? MemoryPercent);

public sealed record MetricsSnapshot(
    DateTimeOffset ReceivedAt,
    double ServerUptime,
    long Sequence,
    HostInfo? Host,
    CpuUsage? Cpu,
    MemoryUsage? Memory,
    IReadOnlyList<NetworkInterfaceMetrics> Networks,
    IReadOnlyList<DiskUsageMetrics> Disks,
    IReadOnlyList<VolumeUsageMetrics> Volumes,
    IReadOnlyList<TemperatureReading> Temperatures,
    IReadOnlyList<ProcessUsageMetrics> Processes,
    IReadOnlyList<ContainerUsageMetrics> Containers,
    IReadOnlyDictionary<string, ModuleStatus> Modules,
    IReadOnlyList<string> Diagnostics);

/// <summary>
/// Raw temperature entry inside an SM2 JSON frame.
/// </summary>
public sealed class RawTemperature
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("device")]
    public string Device { get; set; } = string.Empty;

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("value")]
    public string Value { get; set; } = string.Empty;
}

/// <summary>
/// Direct process entry emitted by macOS / sshmon-netd collectors.
/// </summary>
public sealed class DirectProcess
{
    [JsonPropertyName("pid")]
    public int Pid { get; set; }

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("state")]
    public string State { get; set; } = string.Empty;

    [JsonPropertyName("cpuPercent")]
    public double CpuPercent { get; set; }

    [JsonPropertyName("rssKilobytes")]
    public ulong RssKilobytes { get; set; }
}

/// <summary>
/// One decoded <c>SM2\t{json}</c> wire frame. Matches macOS <c>LinuxRawFrame</c>.
/// </summary>
public sealed class RawMetricsFrame
{
    [JsonPropertyName("kind")]
    public string Kind { get; set; } = string.Empty;

    [JsonPropertyName("sequence")]
    public long Sequence { get; set; }

    [JsonPropertyName("uptime")]
    public double Uptime { get; set; }

    [JsonPropertyName("bootID")]
    public string BootId { get; set; } = string.Empty;

    [JsonPropertyName("hostname")]
    public string? Hostname { get; set; }

    [JsonPropertyName("operatingSystem")]
    public string? OperatingSystem { get; set; }

    [JsonPropertyName("kernel")]
    public string? Kernel { get; set; }

    [JsonPropertyName("coreCount")]
    public int? CoreCount { get; set; }

    [JsonPropertyName("clockTicks")]
    public int? ClockTicks { get; set; }

    [JsonPropertyName("pageSize")]
    public int? PageSize { get; set; }

    [JsonPropertyName("cpu")]
    public List<string>? Cpu { get; set; }

    [JsonPropertyName("cpuPercent")]
    public double? CpuPercent { get; set; }

    [JsonPropertyName("load")]
    public string? Load { get; set; }

    [JsonPropertyName("memory")]
    public List<string>? Memory { get; set; }

    [JsonPropertyName("network")]
    public List<string>? Network { get; set; }

    [JsonPropertyName("diskstats")]
    public List<string>? Diskstats { get; set; }

    [JsonPropertyName("partitionNames")]
    public List<string>? PartitionNames { get; set; }

    [JsonPropertyName("interfaceLines")]
    public List<string>? InterfaceLines { get; set; }

    [JsonPropertyName("temperatures")]
    public List<RawTemperature>? Temperatures { get; set; }

    [JsonPropertyName("volumeLines")]
    public List<string>? VolumeLines { get; set; }

    [JsonPropertyName("processes")]
    public List<string>? Processes { get; set; }

    [JsonPropertyName("directProcesses")]
    public List<DirectProcess>? DirectProcesses { get; set; }

    [JsonPropertyName("containerList")]
    public List<string>? ContainerList { get; set; }

    [JsonPropertyName("containerStats")]
    public List<string>? ContainerStats { get; set; }

    [JsonPropertyName("state")]
    public string? State { get; set; }

    [JsonPropertyName("message")]
    public string? Message { get; set; }

    [JsonPropertyName("truncated")]
    public bool? Truncated { get; set; }
}

public enum MonitorDockSupplementKind
{
    Temperature,
    Sampled,
    Stale,
    Connecting,
    Disconnected,
    Waiting
}

/// <summary>
/// Compact dock supplement resolution matching macOS <c>MonitorDockSupplement</c>.
/// </summary>
public readonly record struct MonitorDockSupplement(
    MonitorDockSupplementKind Kind,
    double? TemperatureCelsius = null,
    int? SampledSeconds = null)
{
    public static MonitorDockSupplement Resolve(
        bool isMonitoring,
        bool connecting,
        DateTimeOffset? lastSampleAt,
        TemperatureReading? temperature,
        ModuleStatus? temperatureStatus,
        DateTimeOffset now)
    {
        if (connecting)
        {
            return new MonitorDockSupplement(MonitorDockSupplementKind.Connecting);
        }

        if (!isMonitoring)
        {
            return new MonitorDockSupplement(MonitorDockSupplementKind.Disconnected);
        }

        if (!lastSampleAt.HasValue)
        {
            return new MonitorDockSupplement(MonitorDockSupplementKind.Waiting);
        }

        double age = (now - lastSampleAt.Value).TotalSeconds;
        if (!double.IsFinite(age) || age < -2)
        {
            return new MonitorDockSupplement(MonitorDockSupplementKind.Waiting);
        }

        if (age > 6)
        {
            return new MonitorDockSupplement(MonitorDockSupplementKind.Stale);
        }

        if (temperature is not null
            && temperature.IsCpuCandidate
            && double.IsFinite(temperature.Celsius)
            && temperatureStatus is not null
            && temperatureStatus.Availability == MetricAvailability.Available
            && temperatureStatus.SampledAt.HasValue)
        {
            double sensorAge = (now - temperatureStatus.SampledAt.Value).TotalSeconds;
            if (double.IsFinite(sensorAge) && sensorAge is >= -2 and <= 20)
            {
                return new MonitorDockSupplement(MonitorDockSupplementKind.Temperature, TemperatureCelsius: temperature.Celsius);
            }
        }

        return new MonitorDockSupplement(MonitorDockSupplementKind.Sampled, SampledSeconds: (int)Math.Max(0, age));
    }
}
