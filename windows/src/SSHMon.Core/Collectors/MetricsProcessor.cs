using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace SSHMon.Core.Collectors;

internal static class UnitParser
{
    private static readonly Dictionary<string, double> ByteMultipliers = new(StringComparer.OrdinalIgnoreCase)
    {
        [""] = 1,
        ["b"] = 1,
        ["kb"] = 1e3,
        ["mb"] = 1e6,
        ["gb"] = 1e9,
        ["tb"] = 1e12,
        ["kib"] = 1_024,
        ["mib"] = 1_048_576,
        ["gib"] = 1_073_741_824,
        ["tib"] = 1_099_511_627_776
    };

    public static ulong? ParseBytes(string? input)
    {
        if (string.IsNullOrWhiteSpace(input))
        {
            return null;
        }

        string value = input.Trim();
        int idx = 0;
        while (idx < value.Length && "0123456789.eE+-".Contains(value[idx]))
        {
            idx++;
        }

        if (idx == 0)
        {
            return null;
        }

        string numberPart = value[..idx];
        if (!double.TryParse(numberPart, NumberStyles.Float, CultureInfo.InvariantCulture, out double number)
            || !double.IsFinite(number) || number < 0)
        {
            return null;
        }

        string suffix = value[idx..].Trim().ToLowerInvariant();
        if (!ByteMultipliers.TryGetValue(suffix, out double multiplier))
        {
            return null;
        }

        double scaled = number * multiplier;
        if (!double.IsFinite(scaled) || scaled >= ulong.MaxValue)
        {
            return null;
        }

        return (ulong)scaled;
    }

    public static double? ParsePercent(string? input)
    {
        if (string.IsNullOrWhiteSpace(input))
        {
            return null;
        }

        string clean = input.Replace("%", string.Empty, StringComparison.Ordinal).Trim();
        if (double.TryParse(clean, NumberStyles.Float, CultureInfo.InvariantCulture, out double value)
            && double.IsFinite(value) && value >= 0)
        {
            return value;
        }

        return null;
    }
}

internal readonly record struct LinuxProcessStat(
    int Pid,
    string Name,
    string State,
    ulong UserTicks,
    ulong SystemTicks,
    ulong StartTime,
    ulong RssPages)
{
    public static LinuxProcessStat? Parse(string line)
    {
        int opening = line.IndexOf('(');
        int closing = line.LastIndexOf(')');
        if (opening < 0 || closing <= opening)
        {
            return null;
        }

        if (!int.TryParse(line[..opening].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out int pid))
        {
            return null;
        }

        string[] fields = line[(closing + 1)..].Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (fields.Length < 22)
        {
            return null;
        }

        if (!ulong.TryParse(fields[11], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong user)
            || !ulong.TryParse(fields[12], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong system)
            || !ulong.TryParse(fields[19], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong start)
            || !ulong.TryParse(fields[21], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong pages))
        {
            return null;
        }

        return new LinuxProcessStat(
            pid,
            line[(opening + 1)..closing],
            fields[0],
            user,
            system,
            start,
            pages);
    }
}

/// <summary>
/// Stateful <c>bootID</c>/<c>uptime</c> metrics processor achieving 100% functional parity
/// with macOS <c>LinuxMetricsProcessor</c>.
/// </summary>
public sealed partial class MetricsProcessor
{
    [GeneratedRegex(@"^(.+?)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)%\s+(.+)$", RegexOptions.Compiled)]
    private static partial Regex VolumeLineRegex();

    private static readonly HashSet<string> ExcludedFilesystems = new(StringComparer.OrdinalIgnoreCase)
    {
        "tmpfs", "devtmpfs", "squashfs", "overlay", "aufs", "ramfs", "efivarfs",
        "devfs", "autofs", "nsfs", "proc", "sysfs", "cgroup", "cgroup2",
        "fuse.portal", "fuse.gvfsd-fuse", "none", "shm"
    };

    private static readonly string[] ExcludedMountPrefixes =
    [
        "/snap/", "/run/", "/dev/", "/proc/", "/sys/", "/boot/efi",
        "/var/lib/docker/overlay2/", "/var/lib/docker/containers/",
        "/var/lib/containers/storage/overlay", "/var/lib/kubelet/pods/",
        "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update",
        "/System/Volumes/xarts", "/System/Volumes/iSCPreboot", "/System/Volumes/Hardware"
    ];

    private static readonly HashSet<string> CpuThermalDrivers = new(StringComparer.OrdinalIgnoreCase)
    {
        "coretemp", "k10temp", "zenpower", "cpu_thermal", "cpu-thermal"
    };

    private static readonly string[] VirtualInterfacePrefixes =
    [
        "veth", "docker", "br-", "virbr", "tun", "tap", "lo0", "ap", "awdl", "llw", "utun", "bridge",
        "anpi", "gif", "stf", "pktap", "ipsec", "feth", "vlan", "xhc"
    ];

    private static readonly string[] AllModuleKeys =
        ["cpu", "memory", "network", "disks", "volumes", "temperatures", "processes", "containers"];

    private static readonly (string Name, double LimitSeconds)[] StaleChecks =
    [
        ("temperatures", 20.0),
        ("processes", 20.0),
        ("containers", 20.0),
        ("volumes", 90.0)
    ];

    private string? _bootId;
    private double? _basicUptime;
    private double? _diskUptime;
    private DateTimeOffset? _lastBasicReceivedAt;
    private Dictionary<string, ulong[]> _cpuCounters = new(StringComparer.Ordinal);
    private Dictionary<string, ulong[]> _networkCounters = new(StringComparer.Ordinal);
    private Dictionary<string, ulong[]> _diskCounters = new(StringComparer.Ordinal);
    private Dictionary<string, ulong> _processCounters = new(StringComparer.Ordinal);
    private double? _processUptime;
    private Dictionary<string, double> _moduleUptimes = new(StringComparer.Ordinal);
    private Dictionary<string, List<string>> _addresses = new(StringComparer.Ordinal);
    private int _coreCount = 1;
    private int _clockTicks;
    private int _pageSize;

    // Immutable replaced snapshot fields (never mutated in place once published into MetricsSnapshot)
    private bool _hasSnapshot;
    private DateTimeOffset _receivedAt;
    private double _serverUptime;
    private long _sequence;
    private HostInfo? _host;
    private CpuUsage? _cpu;
    private MemoryUsage? _memory;
    private IReadOnlyList<NetworkInterfaceMetrics> _networks = [];
    private IReadOnlyList<DiskUsageMetrics> _disks = [];
    private IReadOnlyList<VolumeUsageMetrics> _volumes = [];
    private IReadOnlyList<TemperatureReading> _temperatures = [];
    private IReadOnlyList<ProcessUsageMetrics> _processes = [];
    private IReadOnlyList<ContainerUsageMetrics> _containers = [];
    private Dictionary<string, ModuleStatus> _modules = new(StringComparer.Ordinal);
    private IReadOnlyList<string> _diagnostics = [];

    public void Reset()
    {
        _bootId = null;
        _basicUptime = null;
        _diskUptime = null;
        _lastBasicReceivedAt = null;
        _cpuCounters = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        _networkCounters = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        _diskCounters = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        _processCounters = new Dictionary<string, ulong>(StringComparer.Ordinal);
        _processUptime = null;
        _moduleUptimes = new Dictionary<string, double>(StringComparer.Ordinal);
        _addresses = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        _coreCount = 1;
        _clockTicks = 0;
        _pageSize = 0;

        _hasSnapshot = false;
        _host = null;
        _cpu = null;
        _memory = null;
        _networks = [];
        _disks = [];
        _volumes = [];
        _temperatures = [];
        _processes = [];
        _containers = [];
        _modules = new Dictionary<string, ModuleStatus>(StringComparer.Ordinal);
        _diagnostics = [];
    }

    public MetricsSnapshot? Process(
        RawMetricsFrame frame,
        DateTimeOffset? receivedAt = null,
        bool slowHibernated = false)
    {
        DateTimeOffset timestamp = receivedAt ?? DateTimeOffset.UtcNow;

        if (frame.Kind == "basic")
        {
            var cpuLines = frame.Cpu ?? [];
            var memoryLines = frame.Memory ?? [];
            double? directCpu = frame.CpuPercent is double dc && double.IsFinite(dc) && dc is >= 0 and <= 100
                ? dc
                : null;
            bool hasCpu = directCpu.HasValue || cpuLines.Any(l => ParseCpuLine(l)?.Name == "cpu");
            var (parsedMemory, memoryNote) = ParseMemory(memoryLines);
            bool hasMemory = parsedMemory is not null;
            bool hasNetwork = (frame.Network ?? []).Any(IsValidNetworkLine);

            if (!hasCpu && !hasMemory && !hasNetwork)
            {
                return null;
            }

            if (_bootId != frame.BootId || (_basicUptime.HasValue && frame.Uptime < _basicUptime.Value))
            {
                Reset();
            }

            _bootId = frame.BootId;
            int countedCores = cpuLines.Count(l => l.StartsWith("cpu", StringComparison.Ordinal) && !l.StartsWith("cpu ", StringComparison.Ordinal));
            _coreCount = Math.Max(1, frame.CoreCount ?? countedCores);
            _clockTicks = Math.Max(0, frame.ClockTicks ?? _clockTicks);
            _pageSize = Math.Max(0, frame.PageSize ?? _pageSize);

            var host = new HostInfo(
                Clean(frame.Hostname ?? string.Empty),
                Clean(frame.OperatingSystem ?? "Linux"),
                Clean(frame.Kernel ?? string.Empty),
                _coreCount);

            bool isDarwinHost = host.OperatingSystem.StartsWith("macOS ", StringComparison.Ordinal);
            double? rawElapsed = _basicUptime.HasValue ? frame.Uptime - _basicUptime.Value : null;
            double? receivedElapsed = _lastBasicReceivedAt.HasValue
                ? (timestamp - _lastBasicReceivedAt.Value).TotalSeconds
                : null;

            double? elapsed = ResolveElapsed(rawElapsed, receivedElapsed, isDarwinHost);

            if (!_hasSnapshot)
            {
                _hasSnapshot = true;
                var warming = new ModuleStatus(MetricAvailability.WarmingUp, "等待采样");
                _modules = AllModuleKeys.ToDictionary(k => k, _ => warming, StringComparer.Ordinal);
            }

            _host = host;

            var cpuUsage = UpdateCpu(cpuLines, frame.Load ?? string.Empty);
            if (directCpu.HasValue)
            {
                cpuUsage = cpuUsage with { OverallPercent = directCpu.Value };
            }

            _cpu = hasCpu ? cpuUsage : null;
            _memory = parsedMemory;
            SetModuleStatus("memory", parsedMemory is null ? MetricAvailability.Unavailable : MetricAvailability.Available, frame, timestamp, memoryNote);

            _networks = UpdateNetworks(frame.Network ?? [], elapsed);
            SetModuleStatus("cpu", hasCpu ? (_cpu?.OverallPercent is null ? MetricAvailability.WarmingUp : MetricAvailability.Available) : MetricAvailability.Unavailable, frame, timestamp);
            SetModuleStatus("network", _networks.Count == 0 ? MetricAvailability.Unavailable : MetricAvailability.Available, frame, timestamp);

            if (frame.Diskstats is not null)
            {
                double? rawDiskElapsed = _diskUptime.HasValue ? frame.Uptime - _diskUptime.Value : null;
                double? effectiveDiskElapsed = ResolveElapsed(rawDiskElapsed, receivedElapsed, isDarwinHost);
                var partitionSet = new HashSet<string>(frame.PartitionNames ?? [], StringComparer.Ordinal);
                _disks = UpdateDisks(frame.Diskstats, partitionSet, effectiveDiskElapsed);
                _diskUptime = frame.Uptime;
                SetModuleStatus(
                    "disks",
                    _disks.Count == 0 ? MetricAvailability.Unavailable : MetricAvailability.Available,
                    frame,
                    timestamp,
                    _disks.Count == 0 && isDarwinHost ? "未能读取磁盘 I/O 计数器" : null);
            }
            else if (_disks.Count == 0 && !_diskUptime.HasValue)
            {
                SetModuleStatus("disks", MetricAvailability.Unavailable, frame, timestamp, isDarwinHost ? "未能读取磁盘 I/O 计数器" : null);
            }

            _basicUptime = frame.Uptime;
            _lastBasicReceivedAt = timestamp;
            _receivedAt = timestamp;
            _serverUptime = frame.Uptime;
            _sequence = frame.Sequence;
        }
        else
        {
            if (!_hasSnapshot || _bootId != frame.BootId)
            {
                return null;
            }

            if (_moduleUptimes.TryGetValue(frame.Kind, out double prevModUptime) && frame.Uptime + 1 < prevModUptime)
            {
                return null;
            }

            var availability = ParseAvailability(frame.State);
            if (availability != MetricAvailability.Available)
            {
                SetModuleStatus(frame.Kind, availability, frame, timestamp, frame.Message);
            }
            else
            {
                switch (frame.Kind)
                {
                    case "temperatures":
                        _temperatures = ParseTemperatures(frame.Temperatures);
                        SetModuleStatus(
                            "temperatures",
                            _temperatures.Count > 0 ? MetricAvailability.Available : MetricAvailability.Unavailable,
                            frame,
                            timestamp,
                            _temperatures.Count > 0 ? null : "没有可读取的温度传感器");
                        break;

                    case "volumes":
                        _volumes = (frame.VolumeLines ?? [])
                            .Select(ParseVolume)
                            .Where(v => v is not null)
                            .Select(v => v!)
                            .ToList();
                        _addresses = ParseAddresses(frame.InterfaceLines ?? []);
                        if (_networks.Count > 0)
                        {
                            var updatedNetworks = new List<NetworkInterfaceMetrics>(_networks.Count);
                            for (int i = 0; i < _networks.Count; i++)
                            {
                                var net = _networks[i];
                                IReadOnlyList<string> addrs = _addresses.TryGetValue(net.Name, out var list) ? list.ToList() : [];
                                updatedNetworks.Add(net with { Addresses = addrs });
                            }

                            _networks = updatedNetworks;
                        }

                        SetModuleStatus(
                            "volumes",
                            _volumes.Count > 0 ? MetricAvailability.Available : MetricAvailability.Unavailable,
                            frame,
                            timestamp);
                        break;

                    case "processes":
                        UpdateProcesses(frame, timestamp);
                        break;

                    case "containers":
                        _containers = ParseContainers(frame);
                        SetModuleStatus("containers", MetricAvailability.Available, frame, timestamp);
                        break;

                    default:
                        return null;
                }
            }
        }

        if (_basicUptime.HasValue)
        {
            double current = _basicUptime.Value;
            foreach (var (name, limit) in StaleChecks)
            {
                if (_moduleUptimes.TryGetValue(name, out double last)
                    && current - last > limit
                    && _modules.TryGetValue(name, out var existingStatus)
                    && existingStatus.Availability == MetricAvailability.Available)
                {
                    string staleMsg = slowHibernated && name != "volumes"
                        ? "面板收起时慢指标自动休眠，悬停或展开详情即刻恢复"
                        : "慢模块数据已过期，等待下一次采样";
                    _modules[name] = existingStatus with { Availability = MetricAvailability.Stale, Message = staleMsg };
                }
            }
        }

        return BuildSnapshot();
    }

    public MetricsSnapshot? AddDiagnostic(string message)
    {
        if (!_hasSnapshot)
        {
            return null;
        }

        string safe = Clean(message);
        if (!_diagnostics.Contains(safe))
        {
            _diagnostics = [.. _diagnostics, safe];
        }

        return BuildSnapshot();
    }

    public MetricsSnapshot? SlowChannelEnded(string message, bool includeVolumes = false)
    {
        if (!_hasSnapshot)
        {
            return null;
        }

        string safe = Clean(message);
        string[] affected = includeVolumes
            ? ["temperatures", "processes", "containers", "volumes"]
            : ["temperatures", "processes", "containers"];
        foreach (string name in affected)
        {
            if (_modules.TryGetValue(name, out var status)
                && status.Availability is MetricAvailability.Available or MetricAvailability.WarmingUp or MetricAvailability.Stale)
            {
                _modules[name] = status with { Availability = MetricAvailability.Error, Message = safe };
            }
        }

        return BuildSnapshot();
    }

    private MetricsSnapshot BuildSnapshot() => new(
        ReceivedAt: _receivedAt,
        ServerUptime: _serverUptime,
        Sequence: _sequence,
        Host: _host,
        Cpu: _cpu,
        Memory: _memory,
        Networks: _networks,
        Disks: _disks,
        Volumes: _volumes,
        Temperatures: _temperatures,
        Processes: _processes,
        Containers: _containers,
        Modules: new Dictionary<string, ModuleStatus>(_modules, StringComparer.Ordinal),
        Diagnostics: _diagnostics);

    private void SetModuleStatus(
        string name,
        MetricAvailability availability,
        RawMetricsFrame frame,
        DateTimeOffset date,
        string? message = null)
    {
        _modules[name] = new ModuleStatus(availability, message is null ? null : Clean(message), date);
        _moduleUptimes[name] = frame.Uptime;
    }

    private static double? ResolveElapsed(double? rawElapsed, double? receivedElapsed, bool isDarwinHost)
    {
        if (!rawElapsed.HasValue)
        {
            return null;
        }

        if (rawElapsed.Value > 0)
        {
            return rawElapsed.Value;
        }

        if (isDarwinHost && rawElapsed.Value == 0 && receivedElapsed is >= 0.05)
        {
            return receivedElapsed.Value;
        }

        return rawElapsed.Value;
    }

    private static MetricAvailability ParseAvailability(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return MetricAvailability.Available;
        }

        return Enum.TryParse<MetricAvailability>(raw, ignoreCase: true, out var parsed)
            ? parsed
            : MetricAvailability.Error;
    }

    private static (string Name, ulong[] Counters)? ParseCpuLine(string line)
    {
        string[] fields = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (fields.Length < 5 || !fields[0].StartsWith("cpu", StringComparison.Ordinal))
        {
            return null;
        }

        int count = Math.Min(fields.Length - 1, 8);
        ulong[] values = new ulong[count];
        for (int i = 0; i < count; i++)
        {
            // Strict positional parsing: reject malformed lines instead of silently shifting columns
            if (!ulong.TryParse(fields[i + 1], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong v))
            {
                return null;
            }

            values[i] = v;
        }

        return (fields[0], values);
    }

    private CpuUsage UpdateCpu(List<string> lines, string load)
    {
        var next = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        var usage = new Dictionary<string, double>(StringComparer.Ordinal);

        foreach (string line in lines)
        {
            var parsed = ParseCpuLine(line);
            if (!parsed.HasValue)
            {
                continue;
            }

            var (name, counters) = parsed.Value;
            next[name] = counters;

            if (!_cpuCounters.TryGetValue(name, out var previous) || previous.Length != counters.Length)
            {
                continue;
            }

            // iowait (index 4) may decrease on Linux kernels; do not underflow or synthesize spikes.
            bool regressed = false;
            for (int i = 0; i < counters.Length; i++)
            {
                if (i != 4 && counters[i] < previous[i])
                {
                    regressed = true;
                    break;
                }
            }

            if (regressed)
            {
                continue;
            }

            double total = 0;
            double idle = 0;
            for (int i = 0; i < counters.Length; i++)
            {
                double delta = counters[i] >= previous[i] ? counters[i] - previous[i] : 0;
                total += delta;
                if (i == 3 || i == 4)
                {
                    idle += delta;
                }
            }

            if (total > 0)
            {
                usage[name] = Math.Clamp((total - idle) / total * 100.0, 0.0, 100.0);
            }
        }

        _cpuCounters = next;

        double? overall = usage.TryGetValue("cpu", out double totalCpu) ? totalCpu : null;
        var perCore = usage
            .Where(kv => kv.Key != "cpu")
            .ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.Ordinal);

        var loadAvgs = new List<double>(3);
        foreach (string token in load.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Take(3))
        {
            if (double.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out double d) && double.IsFinite(d))
            {
                loadAvgs.Add(d);
            }
        }

        return new CpuUsage(overall, perCore, loadAvgs);
    }

    private static (MemoryUsage? Usage, string? Note) ParseMemory(List<string> lines)
    {
        var values = new Dictionary<string, ulong>(StringComparer.Ordinal);
        foreach (string line in lines)
        {
            string[] fields = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length >= 2
                && fields[0].Length >= 2
                && ulong.TryParse(fields[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong raw)
                && raw <= ulong.MaxValue / 1024)
            {
                string key = fields[0][..^1]; // Drop trailing ':'
                values[key] = raw * 1024;
            }
        }

        if (!values.TryGetValue("MemTotal", out ulong total) || total == 0)
        {
            return (null, "缺少有效 MemTotal");
        }

        ulong available;
        string? note;
        if (values.TryGetValue("MemAvailable", out ulong memAvail))
        {
            available = Math.Min(memAvail, total);
            note = null;
        }
        else
        {
            double estimate = (double)(values.GetValueOrDefault("MemFree"))
                + values.GetValueOrDefault("Buffers")
                + values.GetValueOrDefault("Cached");
            available = (ulong)Math.Min(total, estimate);
            note = "内核未提供 MemAvailable，使用 Free + Buffers + Cached 估算";
        }

        ulong swapTotal = values.GetValueOrDefault("SwapTotal");
        ulong swapFree = values.TryGetValue("SwapFree", out ulong sf) ? sf : swapTotal;
        ulong swapUsed = swapTotal - Math.Min(swapTotal, swapFree);

        return (new MemoryUsage(
            TotalBytes: total,
            AvailableBytes: available,
            UsedBytes: total - available,
            SwapTotalBytes: swapTotal,
            SwapUsedBytes: swapUsed,
            CachedBytes: values.GetValueOrDefault("Cached")), note);
    }

    private static bool IsValidNetworkLine(string line)
    {
        int colon = line.LastIndexOf(':');
        if (colon < 0)
        {
            return false;
        }

        string[] fields = line[(colon + 1)..].Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (fields.Length < 16)
        {
            return false;
        }

        foreach (string f in fields)
        {
            if (!ulong.TryParse(f, NumberStyles.Integer, CultureInfo.InvariantCulture, out _))
            {
                return false;
            }
        }

        return true;
    }

    private List<NetworkInterfaceMetrics> UpdateNetworks(List<string> lines, double? elapsed)
    {
        var next = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        var result = new List<NetworkInterfaceMetrics>();

        foreach (string line in lines)
        {
            int colon = line.LastIndexOf(':');
            if (colon < 0)
            {
                continue;
            }

            string name = line[..colon].Trim();
            string[] tokens = line[(colon + 1)..].Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (tokens.Length < 16)
            {
                continue;
            }

            ulong[] arr = new ulong[tokens.Length];
            bool malformed = false;
            for (int i = 0; i < tokens.Length; i++)
            {
                // Strict positional parsing: reject malformed lines instead of silently shifting columns
                if (!ulong.TryParse(tokens[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong v))
                {
                    malformed = true;
                    break;
                }

                arr[i] = v;
            }

            if (malformed)
            {
                continue;
            }

            next[name] = arr;
            _networkCounters.TryGetValue(name, out var previous);

            string lowerName = name.ToLowerInvariant();
            bool isVirtual = lowerName == "lo"
                || VirtualInterfacePrefixes.Any(prefix => lowerName.StartsWith(prefix, StringComparison.Ordinal));

            IReadOnlyList<string> addrs = _addresses.TryGetValue(name, out var addrList) ? addrList.ToList() : [];
            result.Add(new NetworkInterfaceMetrics(
                Name: Clean(name),
                ReceivedBytes: arr[0],
                TransmittedBytes: arr[8],
                ReceiveBytesPerSecond: ComputeRate(arr[0], previous?[0], elapsed),
                TransmitBytesPerSecond: ComputeRate(arr[8], previous?[8], elapsed),
                ReceiveErrors: arr[2],
                TransmitErrors: arr[10],
                ReceiveDrops: arr[3],
                TransmitDrops: arr[11],
                Addresses: addrs,
                IsVirtual: isVirtual));
        }

        _networkCounters = next;
        result.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));
        return result;
    }

    private List<DiskUsageMetrics> UpdateDisks(List<string> lines, HashSet<string> partitions, double? elapsed)
    {
        var next = new Dictionary<string, ulong[]>(StringComparer.Ordinal);
        var result = new List<DiskUsageMetrics>();

        foreach (string line in lines)
        {
            string[] fields = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 14
                || !int.TryParse(fields[0], NumberStyles.Integer, CultureInfo.InvariantCulture, out int major)
                || !int.TryParse(fields[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out int minor))
            {
                continue;
            }

            string name = fields[2];
            int counterCount = fields.Length - 3;
            ulong[] arr = new ulong[counterCount];
            bool malformed = false;
            for (int i = 0; i < counterCount; i++)
            {
                // Strict positional parsing: reject malformed lines instead of silently shifting columns
                if (!ulong.TryParse(fields[i + 3], NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong v))
                {
                    malformed = true;
                    break;
                }

                arr[i] = v;
            }

            if (malformed || arr.Length < 11)
            {
                continue;
            }

            string key = $"{major}:{minor}:{name}";
            _diskCounters.TryGetValue(key, out var previous);
            next[key] = arr;

            double? reads = ComputeRate(arr[0], previous?[0], elapsed);
            double? writes = ComputeRate(arr[4], previous?[4], elapsed);
            double? readTicks = ComputeRate(arr[3], previous?[3], elapsed);
            double? writeTicks = ComputeRate(arr[7], previous?[7], elapsed);
            double? readSectors = ComputeRate(arr[2], previous?[2], elapsed);
            double? writeSectors = ComputeRate(arr[6], previous?[6], elapsed);

            result.Add(new DiskUsageMetrics(
                Name: Clean(name),
                Major: major,
                Minor: minor,
                IsPartition: partitions.Contains(name),
                ReadBytesPerSecond: readSectors.HasValue ? readSectors.Value * 512.0 : null,
                WriteBytesPerSecond: writeSectors.HasValue ? writeSectors.Value * 512.0 : null,
                ReadIops: reads,
                WriteIops: writes,
                AverageReadLatencyMilliseconds: reads is > 0 ? (readTicks ?? 0.0) / reads.Value : null,
                AverageWriteLatencyMilliseconds: writes is > 0 ? (writeTicks ?? 0.0) / writes.Value : null));
        }

        _diskCounters = next;
        result.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));
        return result;
    }

    private void UpdateProcesses(RawMetricsFrame frame, DateTimeOffset date)
    {
        if (frame.DirectProcesses is not null)
        {
            double divisor = Math.Max(1, _coreCount);
            var directResult = frame.DirectProcesses.Select(p =>
            {
                double cpu = double.IsFinite(p.CpuPercent) ? Math.Clamp(p.CpuPercent / divisor, 0.0, 100.0) : 0.0;
                ulong rssBytes = p.RssKilobytes <= ulong.MaxValue / 1024 ? p.RssKilobytes * 1024 : ulong.MaxValue;
                return new ProcessUsageMetrics(
                    Pid: p.Pid,
                    StartTimeTicks: 0,
                    Name: Clean(p.Name),
                    CpuPercent: cpu,
                    ResidentBytes: rssBytes,
                    State: Clean(p.State));
            }).ToList();

            directResult.Sort((lhs, rhs) =>
            {
                double lCpu = lhs.CpuPercent ?? -1;
                double rCpu = rhs.CpuPercent ?? -1;
                int cmp = rCpu.CompareTo(lCpu);
                if (cmp != 0)
                {
                    return cmp;
                }

                cmp = rhs.ResidentBytes.CompareTo(lhs.ResidentBytes);
                return cmp != 0 ? cmp : lhs.Pid.CompareTo(rhs.Pid);
            });

            _processes = directResult;
            SetModuleStatus("processes", MetricAvailability.Available, frame, date);
            return;
        }

        if (_clockTicks <= 0 || _pageSize <= 0)
        {
            SetModuleStatus("processes", MetricAvailability.Unavailable, frame, date, "无法确定 CLK_TCK 或 PAGESIZE");
            return;
        }

        double? elapsed = _processUptime.HasValue ? frame.Uptime - _processUptime.Value : null;
        var next = new Dictionary<string, ulong>(StringComparer.Ordinal);
        var result = new List<ProcessUsageMetrics>();

        foreach (string line in frame.Processes ?? [])
        {
            var parsed = LinuxProcessStat.Parse(line);
            if (!parsed.HasValue)
            {
                continue;
            }

            var proc = parsed.Value;
            if (proc.UserTicks > ulong.MaxValue - proc.SystemTicks
                || proc.RssPages > ulong.MaxValue / (ulong)_pageSize)
            {
                continue;
            }

            string key = $"{proc.Pid}:{proc.StartTime}";
            ulong ticks = proc.UserTicks + proc.SystemTicks;
            next[key] = ticks;

            ulong? prevTicks = _processCounters.TryGetValue(key, out ulong pt) ? pt : null;
            double? tickRate = ComputeRate(ticks, prevTicks, elapsed);
            double? cpu = tickRate.HasValue
                ? Math.Min(100.0, tickRate.Value / _clockTicks / _coreCount * 100.0)
                : null;

            result.Add(new ProcessUsageMetrics(
                Pid: proc.Pid,
                StartTimeTicks: proc.StartTime,
                Name: Clean(proc.Name),
                CpuPercent: cpu,
                ResidentBytes: proc.RssPages * (ulong)_pageSize,
                State: proc.State));
        }

        _processCounters = next;
        _processUptime = frame.Uptime;
        result.Sort((a, b) => (b.CpuPercent ?? -1).CompareTo(a.CpuPercent ?? -1));
        _processes = result;
        SetModuleStatus(
            "processes",
            MetricAvailability.Available,
            frame,
            date,
            frame.Truncated == true ? "进程超过 4096 项，仅采集前 4096 项；排行可能不完整" : null);
    }

    private static List<TemperatureReading> ParseTemperatures(List<RawTemperature>? rawList)
    {
        var result = new List<TemperatureReading>();
        if (rawList is null)
        {
            return result;
        }

        foreach (var item in rawList)
        {
            if (!double.TryParse(item.Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double raw)
                || !double.IsFinite(raw))
            {
                continue;
            }

            double celsius = raw / 1_000.0;
            if (celsius is < -100 or > 250)
            {
                continue;
            }

            bool isCpu = CpuThermalDrivers.Contains(item.Device ?? string.Empty);
            result.Add(new TemperatureReading(
                Id: Clean(item.Id),
                Device: Clean(item.Device),
                Label: Clean(item.Label),
                Celsius: celsius,
                IsCpuCandidate: isCpu));
        }

        return result;
    }

    private static VolumeUsageMetrics? ParseVolume(string line)
    {
        var match = VolumeLineRegex().Match(line);
        if (!match.Success)
        {
            return null;
        }

        if (!ulong.TryParse(match.Groups[2].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong total)
            || !ulong.TryParse(match.Groups[3].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong used)
            || !ulong.TryParse(match.Groups[4].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong available)
            || !double.TryParse(match.Groups[5].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out double percent)
            || total == 0
            || total > ulong.MaxValue / 1024
            || used > ulong.MaxValue / 1024
            || available > ulong.MaxValue / 1024)
        {
            return null;
        }

        string fs = Clean(match.Groups[1].Value);
        string mount = Clean(match.Groups[6].Value);
        string fsLower = fs.ToLowerInvariant();

        if (ExcludedFilesystems.Contains(fsLower))
        {
            return null;
        }

        if (fsLower.StartsWith("/dev/loop", StringComparison.Ordinal) && mount != "/")
        {
            return null;
        }

        if (mount is "/dev" or "/run" or "/proc" or "/sys")
        {
            return null;
        }

        if (ExcludedMountPrefixes.Any(prefix => mount.StartsWith(prefix, StringComparison.Ordinal)))
        {
            return null;
        }

        return new VolumeUsageMetrics(
            Filesystem: fs,
            MountPoint: mount,
            TotalBytes: total * 1024,
            UsedBytes: used * 1024,
            AvailableBytes: available * 1024,
            CapacityPercent: percent);
    }

    private static Dictionary<string, List<string>> ParseAddresses(List<string> lines)
    {
        var result = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        foreach (string line in lines)
        {
            string[] parts = line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length >= 4 && (parts[2] == "inet" || parts[2] == "inet6"))
            {
                string iface = parts[1];
                int atIdx = iface.IndexOf('@');
                if (atIdx >= 0)
                {
                    iface = iface[..atIdx];
                }

                if (!result.TryGetValue(iface, out var list))
                {
                    list = [];
                    result[iface] = list;
                }

                list.Add(Clean(parts[3]));
            }
        }

        return result;
    }

    private List<ContainerUsageMetrics> ParseContainers(RawMetricsFrame frame)
    {
        var statsById = new Dictionary<string, Dictionary<string, string>>(StringComparer.Ordinal);
        foreach (string line in frame.ContainerStats ?? [])
        {
            var obj = DecodeContainerLine(line);
            if (obj is not null && obj.TryGetValue("ID", out string? id) && !string.IsNullOrEmpty(id))
            {
                statsById[id] = obj;
            }
        }

        var result = new List<ContainerUsageMetrics>();
        foreach (string line in frame.ContainerList ?? [])
        {
            var value = DecodeContainerLine(line);
            if (value is null || !value.TryGetValue("ID", out string? id) || string.IsNullOrEmpty(id))
            {
                continue;
            }

            if (!statsById.TryGetValue(id, out var current))
            {
                current = statsById.FirstOrDefault(kv =>
                    id.StartsWith(kv.Key, StringComparison.Ordinal) || kv.Key.StartsWith(id, StringComparison.Ordinal)).Value;
            }

            string[]? memParts = current is not null && current.TryGetValue("MemUsage", out string? memUsage)
                ? memUsage.Split('/')
                : null;

            double? cpu = null;
            if (current is not null && current.TryGetValue("CPUPerc", out string? cpuPerc))
            {
                double? parsedCpu = UnitParser.ParsePercent(cpuPerc);
                if (parsedCpu.HasValue)
                {
                    cpu = Math.Min(100.0, parsedCpu.Value / _coreCount);
                }
            }

            string name = value.TryGetValue("Names", out string? n) ? n
                : current is not null && current.TryGetValue("Name", out string? cn) ? cn
                : id;

            result.Add(new ContainerUsageMetrics(
                Id: id,
                Name: Clean(name),
                State: Clean(value.GetValueOrDefault("State", "unknown")),
                Status: Clean(value.GetValueOrDefault("Status", string.Empty)),
                CpuPercent: cpu,
                MemoryBytes: memParts is { Length: >= 1 } ? UnitParser.ParseBytes(memParts[0]) : null,
                MemoryLimitBytes: memParts is { Length: >= 2 } ? UnitParser.ParseBytes(memParts[^1]) : null,
                MemoryPercent: current is not null && current.TryGetValue("MemPerc", out string? mp)
                    ? UnitParser.ParsePercent(mp)
                    : null));
        }

        return result;
    }

    private static Dictionary<string, string>? DecodeContainerLine(string line)
    {
        try
        {
            using var doc = JsonDocument.Parse(line);
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
            {
                return null;
            }

            var output = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var prop in doc.RootElement.EnumerateObject())
            {
                switch (prop.Value.ValueKind)
                {
                    case JsonValueKind.String:
                        output[prop.Name] = prop.Value.GetString() ?? string.Empty;
                        break;
                    case JsonValueKind.Array:
                        foreach (var elem in prop.Value.EnumerateArray())
                        {
                            if (elem.ValueKind == JsonValueKind.String)
                            {
                                output[prop.Name] = elem.GetString() ?? string.Empty;
                                break;
                            }
                        }

                        break;
                    case JsonValueKind.Number:
                        output[prop.Name] = prop.Value.GetRawText();
                        break;
                }
            }

            if (!output.ContainsKey("ID"))
            {
                if (output.TryGetValue("Id", out string? altId))
                {
                    output["ID"] = altId;
                }
                else if (output.TryGetValue("ContainerID", out string? containerId))
                {
                    output["ID"] = containerId;
                }
            }

            if (!output.ContainsKey("CPUPerc") && output.TryGetValue("CPU", out string? altCpu))
            {
                output["CPUPerc"] = altCpu;
            }

            return output;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static double? ComputeRate(ulong value, ulong? previous, double? elapsed)
    {
        if (!previous.HasValue || !elapsed.HasValue || !double.IsFinite(elapsed.Value) || elapsed.Value <= 0 || value < previous.Value)
        {
            return null;
        }

        return (value - previous.Value) / elapsed.Value;
    }

    private static string Clean(string? text) => SshOutputSanitizer.CleanSingleLine(text);
}
