using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using System.Linq;
using System.Runtime.CompilerServices;
using SSHMon.Core.Collectors;
using SSHMon.Core.Models;

namespace SSHMon.App.ViewModels;

public sealed class CoreHeatCell
{
    public int CoreIndex { get; init; }
    public string Label { get; init; } = string.Empty;
    public double Percent { get; init; }
    public string PercentText => $"{Math.Round(Percent):0}%";
    public string HeatTone => Percent >= 85 ? "coral" : Percent >= 65 ? "copper" : Percent >= 35 ? "blue" : "mint";
    public double BarOpacity => Math.Clamp(0.22 + (Percent / 100.0) * 0.78, 0.22, 1.0);
}

public sealed class ContainerItemViewModel
{
    public string Id { get; init; } = string.Empty;
    public string Name { get; init; } = string.Empty;
    public string State { get; init; } = string.Empty;
    public string Status { get; init; } = string.Empty;
    public bool IsRunning => string.Equals(State, "running", StringComparison.OrdinalIgnoreCase);
    public string CpuText { get; init; } = "--";
    public string MemText { get; init; } = "--";
    public string SummaryText => $"{CpuText} · {MemText}";
}

public sealed class ProcessItemViewModel
{
    public int Pid { get; init; }
    public string Name { get; init; } = string.Empty;
    public string State { get; init; } = string.Empty;
    public string CpuText { get; init; } = "--";
    public string MemText { get; init; } = "--";
    public string SummaryText => $"{CpuText} · {MemText}";
}

public sealed class VolumeItemViewModel
{
    public string MountPoint { get; init; } = "/";
    public string Filesystem { get; init; } = string.Empty;
    public double CapacityPercent { get; init; }
    public string CapacityText => $"{Math.Round(CapacityPercent):0}%";
    public string UsageText { get; init; } = string.Empty;
    public string Tone => CapacityPercent >= 90 ? "coral" : CapacityPercent >= 78 ? "copper" : "mint";
}

/// <summary>
/// Per-host live telemetry ViewModel implementing <see cref="IHostCardState"/> for both
/// WorkspaceWindow and Desktop Residency windows.
/// </summary>
public sealed class HostItemViewModel : IHostCardState
{
    private const int HistoryCapacity = 60;

    private readonly Queue<double?> _cpuRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _memRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _netUpRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _netDownRing = new(HistoryCapacity + 1);

    private ServerDefinition _server;
    private string _routeSummary;
    private string _osSummary = "等待采集…";
    private bool _isOnline;
    private bool _isConnecting;
    private bool _hasAlert;
    private bool _hostKeyChanged;
    private bool _isStarred;
    private bool _isMonitoringDesired;
    private string _alertMessage = string.Empty;
    private string _diagnosticMessage = string.Empty;
    private int? _rttMs;
    private MetricsSnapshot? _latestSnapshot;

    private IReadOnlyList<double?> _cpuHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double?> _memHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double?> _netUpHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double?> _netDownHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double> _perCoreCpuPercents = Array.Empty<double>();

    public event PropertyChangedEventHandler? PropertyChanged;

    public HostItemViewModel(ServerDefinition server, string routeSummary, bool isStarred = false)
    {
        _server = server ?? throw new ArgumentNullException(nameof(server));
        _routeSummary = routeSummary;
        _isStarred = isStarred;
        CurrentSessionId = Guid.NewGuid();
    }

    public Guid Id => _server.Id;
    public Guid CurrentSessionId { get; private set; }
    public DateTimeOffset? LastSampledAt => _latestSnapshot?.ReceivedAt;

    public ServerDefinition Server
    {
        get => _server;
        private set
        {
            _server = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(DisplayName));
            OnPropertyChanged(nameof(EndpointSummary));
        }
    }

    public string DisplayName => _server.DisplayName;

    public string EndpointSummary => _server.IsPeerSelfHost && !string.IsNullOrWhiteSpace(_server.PeerNodeId)
        ? $"mesh://{_server.PeerNodeId}"
        : string.IsNullOrWhiteSpace(_server.Username)
            ? $"{_server.Host}:{_server.Port}"
            : $"{_server.Username}@{_server.Host}:{_server.Port}";

    public string RouteSummary
    {
        get => _routeSummary;
        private set => SetField(ref _routeSummary, value);
    }

    public string OsSummary
    {
        get => _osSummary;
        private set => SetField(ref _osSummary, value);
    }

    public bool IsOnline
    {
        get => _isOnline;
        private set
        {
            if (SetField(ref _isOnline, value))
            {
                OnPropertyChanged(nameof(StatusTone));
                OnPropertyChanged(nameof(StatusLabel));
            }
        }
    }

    public bool IsConnecting
    {
        get => _isConnecting;
        private set
        {
            if (SetField(ref _isConnecting, value))
            {
                OnPropertyChanged(nameof(StatusTone));
                OnPropertyChanged(nameof(StatusLabel));
            }
        }
    }

    public bool HasAlert
    {
        get => _hasAlert;
        private set
        {
            if (SetField(ref _hasAlert, value))
            {
                OnPropertyChanged(nameof(StatusTone));
                OnPropertyChanged(nameof(StatusLabel));
            }
        }
    }

    public bool HostKeyChanged
    {
        get => _hostKeyChanged;
        private set
        {
            if (SetField(ref _hostKeyChanged, value))
            {
                OnPropertyChanged(nameof(StatusTone));
                OnPropertyChanged(nameof(StatusLabel));
            }
        }
    }

    public bool IsStarred
    {
        get => _isStarred;
        set => SetField(ref _isStarred, value);
    }

    public bool IsMonitoringDesired
    {
        get => _isMonitoringDesired;
        set => SetField(ref _isMonitoringDesired, value);
    }

    public string AlertMessage
    {
        get => _alertMessage;
        private set => SetField(ref _alertMessage, value);
    }

    public string DiagnosticMessage
    {
        get => _diagnosticMessage;
        private set => SetField(ref _diagnosticMessage, value);
    }

    public string StatusTone =>
        HostKeyChanged || HasAlert ? "coral"
        : IsConnecting ? "copper"
        : IsOnline ? "mint"
        : "muted";

    public string StatusLabel =>
        HostKeyChanged ? "指纹变更"
        : HasAlert ? "告警"
        : IsConnecting ? "连接中"
        : IsOnline ? "在线"
        : "离线";

    public MetricsSnapshot? LatestSnapshot
    {
        get => _latestSnapshot;
        private set => SetField(ref _latestSnapshot, value);
    }

    public double? CpuPercent => _latestSnapshot?.Cpu?.OverallPercent;
    public double? MemoryPercent => _latestSnapshot?.Memory?.UsedPercent;
    public double? DiskPercent => PrimaryVolume?.CapacityPercent;
    public double? TemperatureCelsius => PrimaryTemperature?.Celsius;
    public double? NetworkUpBps => PrimaryNetwork?.TransmitBytesPerSecond;
    public double? NetworkDownBps => PrimaryNetwork?.ReceiveBytesPerSecond;

    public string CpuText => CpuPercent.HasValue ? $"{Math.Round(CpuPercent.Value):0}%" : "--";
    public string MemoryText => MemoryPercent.HasValue ? $"{Math.Round(MemoryPercent.Value):0}%" : "--";

    public string MemoryRatioText
    {
        get
        {
            var mem = _latestSnapshot?.Memory;
            if (mem is null || mem.TotalBytes == 0) return "-- / --";
            return $"{FormatGiB(mem.UsedBytes)} / {FormatGiB(mem.TotalBytes)}";
        }
    }

    public string SwapText
    {
        get
        {
            var mem = _latestSnapshot?.Memory;
            if (mem is null || mem.SwapTotalBytes == 0) return "Swap 未启用";
            return $"Swap {FormatBytes(mem.SwapUsedBytes)} / {FormatBytes(mem.SwapTotalBytes)}";
        }
    }

    public string NetworkUpText => NetworkUpBps.HasValue ? $"↑ {FormatRate(NetworkUpBps.Value)}" : "↑ --";
    public string NetworkDownText => NetworkDownBps.HasValue ? $"↓ {FormatRate(NetworkDownBps.Value)}" : "↓ --";
    public string NetworkInterfaceLabel => PrimaryNetwork?.Name ?? "eth0";

    public string DiskText => DiskPercent.HasValue ? $"{Math.Round(DiskPercent.Value):0}%" : "--";

    public string DiskMountSummary
    {
        get
        {
            var vol = PrimaryVolume;
            if (vol is null) return "/ · --";
            return $"{vol.MountPoint} · {FormatBytes(vol.UsedBytes)} / {FormatBytes(vol.TotalBytes)}";
        }
    }

    public string DiskIoText
    {
        get
        {
            var disk = PrimaryDisk;
            if (disk is null) return "R -- · W --";
            string r = disk.ReadBytesPerSecond.HasValue ? FormatRate(disk.ReadBytesPerSecond.Value) : "--";
            string w = disk.WriteBytesPerSecond.HasValue ? FormatRate(disk.WriteBytesPerSecond.Value) : "--";
            return $"R {r} · W {w}";
        }
    }

    public string RttText => _rttMs.HasValue ? $"{_rttMs.Value}ms" : (IsOnline ? "<5ms" : "--");

    public string TempText => TemperatureCelsius.HasValue ? $"{Math.Round(TemperatureCelsius.Value):0}°C" : "--";

    public string LoadText
    {
        get
        {
            var loads = _latestSnapshot?.Cpu?.LoadAverages;
            if (loads is null || loads.Count == 0) return "Load --";
            return "Load " + string.Join(" · ", loads.Take(3).Select(v => v.ToString("0.00", CultureInfo.InvariantCulture)));
        }
    }

    public string UptimeText => _latestSnapshot is { ServerUptime: > 0 } s ? FormatUptime(s.ServerUptime) : "--";

    public string CompactMetricsText => IsOnline
        ? $"{CpuText} · {MemoryText}"
        : (IsConnecting ? "连接中…" : "离线");

    public IReadOnlyList<double?> CpuHistory60s => _cpuHistory60s;
    public IReadOnlyList<double?> MemHistory60s => _memHistory60s;
    public IReadOnlyList<double?> NetUpHistory60s => _netUpHistory60s;
    public IReadOnlyList<double?> NetDownHistory60s => _netDownHistory60s;
    public IReadOnlyList<double> PerCoreCpuPercents => _perCoreCpuPercents;

    public ObservableCollection<CoreHeatCell> PerCoreHeatmap { get; } = [];
    public ObservableCollection<ContainerItemViewModel> TopContainers { get; } = [];
    public ObservableCollection<ProcessItemViewModel> TopProcesses { get; } = [];
    public ObservableCollection<VolumeItemViewModel> Volumes { get; } = [];

    public bool HasContainers => TopContainers.Count > 0;
    public bool HasProcesses => TopProcesses.Count > 0;

    private NetworkInterfaceMetrics? PrimaryNetwork
    {
        get
        {
            var nets = _latestSnapshot?.Networks;
            if (nets is null || nets.Count == 0) return null;
            return nets.FirstOrDefault(n => !n.IsVirtual) ?? nets[0];
        }
    }

    private VolumeUsageMetrics? PrimaryVolume
    {
        get
        {
            var vols = _latestSnapshot?.Volumes;
            if (vols is null || vols.Count == 0) return null;
            return vols.FirstOrDefault(v => v.MountPoint == "/") ?? vols[0];
        }
    }

    private DiskUsageMetrics? PrimaryDisk
    {
        get
        {
            var disks = _latestSnapshot?.Disks;
            if (disks is null || disks.Count == 0) return null;
            return disks.FirstOrDefault(d => !d.IsPartition) ?? disks[0];
        }
    }

    private TemperatureReading? PrimaryTemperature
    {
        get
        {
            var temps = _latestSnapshot?.Temperatures;
            if (temps is null || temps.Count == 0) return null;
            return temps.FirstOrDefault(t => t.IsCpuCandidate) ?? temps[0];
        }
    }

    public void UpdateServer(ServerDefinition server, string routeSummary)
    {
        Server = server;
        RouteSummary = routeSummary;
    }

    public void SetConnecting(string? message = null)
    {
        CurrentSessionId = Guid.NewGuid();
        IsConnecting = true;
        IsOnline = false;
        HostKeyChanged = false;
        DiagnosticMessage = message ?? "正在建立 SSH/Mesh 通道…";
        OnPropertyChanged(nameof(CompactMetricsText));
        OnPropertyChanged(nameof(RttText));
    }

    public void SetOffline(string? diagnostic = null, bool hostKeyChanged = false)
    {
        IsConnecting = false;
        IsOnline = false;
        HostKeyChanged = hostKeyChanged;
        DiagnosticMessage = diagnostic ?? string.Empty;

        // Preserve disconnect gap in sparklines (null breaks stroke)
        PushRing(_cpuRing, null);
        PushRing(_memRing, null);
        PushRing(_netUpRing, null);
        PushRing(_netDownRing, null);
        PublishHistories();

        OnPropertyChanged(nameof(CompactMetricsText));
        OnPropertyChanged(nameof(RttText));
    }

    public void UpdateRtt(int rttMs)
    {
        _rttMs = Math.Max(1, rttMs);
        OnPropertyChanged(nameof(RttText));
    }

    public void SetAlertState(bool hasAlert, string? message)
    {
        HasAlert = hasAlert;
        AlertMessage = hasAlert ? (message ?? string.Empty) : string.Empty;
    }

    public void ApplySnapshot(MetricsSnapshot snapshot)
    {
        LatestSnapshot = snapshot;
        IsConnecting = false;
        IsOnline = true;
        HostKeyChanged = false;

        if (snapshot.Host is { } host)
        {
            string osShort = string.IsNullOrWhiteSpace(host.OperatingSystem) ? "Linux" : host.OperatingSystem;
            OsSummary = host.CoreCount > 0 ? $"{osShort} · {host.CoreCount}C" : osShort;
        }

        if (snapshot.Diagnostics.Count > 0)
        {
            DiagnosticMessage = snapshot.Diagnostics[0];
        }
        else if (!string.IsNullOrEmpty(DiagnosticMessage))
        {
            DiagnosticMessage = string.Empty;
        }

        PushRing(_cpuRing, CpuPercent);
        PushRing(_memRing, MemoryPercent);
        PushRing(_netUpRing, NetworkUpBps);
        PushRing(_netDownRing, NetworkDownBps);
        PublishHistories();

        UpdatePerCoreHeatmap(snapshot.Cpu);
        UpdateContainers(snapshot.Containers);
        UpdateProcesses(snapshot.Processes);
        UpdateVolumes(snapshot.Volumes);

        OnPropertyChanged(nameof(CpuPercent));
        OnPropertyChanged(nameof(MemoryPercent));
        OnPropertyChanged(nameof(DiskPercent));
        OnPropertyChanged(nameof(TemperatureCelsius));
        OnPropertyChanged(nameof(NetworkUpBps));
        OnPropertyChanged(nameof(NetworkDownBps));
        OnPropertyChanged(nameof(CpuText));
        OnPropertyChanged(nameof(MemoryText));
        OnPropertyChanged(nameof(MemoryRatioText));
        OnPropertyChanged(nameof(SwapText));
        OnPropertyChanged(nameof(NetworkUpText));
        OnPropertyChanged(nameof(NetworkDownText));
        OnPropertyChanged(nameof(NetworkInterfaceLabel));
        OnPropertyChanged(nameof(DiskText));
        OnPropertyChanged(nameof(DiskMountSummary));
        OnPropertyChanged(nameof(DiskIoText));
        OnPropertyChanged(nameof(RttText));
        OnPropertyChanged(nameof(TempText));
        OnPropertyChanged(nameof(LoadText));
        OnPropertyChanged(nameof(UptimeText));
        OnPropertyChanged(nameof(CompactMetricsText));
        OnPropertyChanged(nameof(LastSampledAt));
    }

    public BasicHistorySample? BuildHistorySample()
    {
        if (_latestSnapshot is null) return null;
        return new BasicHistorySample(
            hostId: Id,
            sampledAt: _latestSnapshot.ReceivedAt,
            sessionId: CurrentSessionId,
            cpuPercent: CpuPercent,
            memoryPercent: MemoryPercent,
            networkSourceId: PrimaryNetwork?.Id,
            receiveBytesPerSecond: NetworkDownBps,
            sendBytesPerSecond: NetworkUpBps,
            diskSourceId: PrimaryDisk?.Id,
            readBytesPerSecond: PrimaryDisk?.ReadBytesPerSecond,
            writeBytesPerSecond: PrimaryDisk?.WriteBytesPerSecond,
            temperatureCelsius: TemperatureCelsius,
            volumePercent: DiskPercent);
    }

    private void UpdatePerCoreHeatmap(CpuUsage? cpu)
    {
        if (cpu is null || cpu.PerCore.Count == 0)
        {
            return;
        }

        var ordered = cpu.PerCore
            .Select(kv => (Index: ParseCoreIndex(kv.Key), Key: kv.Key, Value: Math.Clamp(kv.Value, 0, 100)))
            .OrderBy(x => x.Index)
            .ThenBy(x => x.Key, StringComparer.Ordinal)
            .Take(16)
            .ToList();

        _perCoreCpuPercents = ordered.Select(x => x.Value).ToArray();
        OnPropertyChanged(nameof(PerCoreCpuPercents));

        PerCoreHeatmap.Clear();
        for (int i = 0; i < ordered.Count; i++)
        {
            PerCoreHeatmap.Add(new CoreHeatCell
            {
                CoreIndex = i,
                Label = $"C{i}",
                Percent = ordered[i].Value
            });
        }
    }

    private void UpdateContainers(IReadOnlyList<ContainerUsageMetrics> containers)
    {
        TopContainers.Clear();
        foreach (var c in containers.Take(3))
        {
            TopContainers.Add(new ContainerItemViewModel
            {
                Id = c.Id,
                Name = c.Name,
                State = c.State,
                Status = c.Status,
                CpuText = c.CpuPercent.HasValue ? $"{c.CpuPercent.Value:0.0}%" : "--",
                MemText = c.MemoryBytes.HasValue ? FormatBytes(c.MemoryBytes.Value) : "--"
            });
        }
        OnPropertyChanged(nameof(HasContainers));
    }

    private void UpdateProcesses(IReadOnlyList<ProcessUsageMetrics> processes)
    {
        TopProcesses.Clear();
        foreach (var p in processes.OrderByDescending(x => x.CpuPercent ?? 0).Take(3))
        {
            TopProcesses.Add(new ProcessItemViewModel
            {
                Pid = p.Pid,
                Name = p.Name,
                State = p.State,
                CpuText = p.CpuPercent.HasValue ? $"{p.CpuPercent.Value:0.0}%" : "--",
                MemText = FormatBytes(p.ResidentBytes)
            });
        }
        OnPropertyChanged(nameof(HasProcesses));
    }

    private void UpdateVolumes(IReadOnlyList<VolumeUsageMetrics> volumes)
    {
        Volumes.Clear();
        foreach (var v in volumes.Take(4))
        {
            Volumes.Add(new VolumeItemViewModel
            {
                MountPoint = v.MountPoint,
                Filesystem = v.Filesystem,
                CapacityPercent = v.CapacityPercent,
                UsageText = $"{FormatBytes(v.UsedBytes)} / {FormatBytes(v.TotalBytes)}"
            });
        }
    }

    private void PublishHistories()
    {
        _cpuHistory60s = _cpuRing.ToArray();
        _memHistory60s = _memRing.ToArray();
        _netUpHistory60s = _netUpRing.ToArray();
        _netDownHistory60s = _netDownRing.ToArray();
        OnPropertyChanged(nameof(CpuHistory60s));
        OnPropertyChanged(nameof(MemHistory60s));
        OnPropertyChanged(nameof(NetUpHistory60s));
        OnPropertyChanged(nameof(NetDownHistory60s));
    }

    private static void PushRing(Queue<double?> ring, double? value)
    {
        ring.Enqueue(value);
        while (ring.Count > HistoryCapacity)
        {
            ring.Dequeue();
        }
    }

    private static int ParseCoreIndex(string key)
    {
        if (key.StartsWith("cpu", StringComparison.OrdinalIgnoreCase) && int.TryParse(key[3..], out int idx))
        {
            return idx;
        }
        return int.MaxValue;
    }

    public static string FormatRate(double bytesPerSec)
    {
        if (!double.IsFinite(bytesPerSec) || bytesPerSec < 0) return "--";
        if (bytesPerSec >= 1024.0 * 1024 * 1024) return $"{bytesPerSec / (1024.0 * 1024 * 1024):0.0} GB/s";
        if (bytesPerSec >= 1024.0 * 1024) return $"{bytesPerSec / (1024.0 * 1024):0.1} MB/s";
        if (bytesPerSec >= 1024.0) return $"{bytesPerSec / 1024.0:0.0} KB/s";
        return $"{bytesPerSec:0} B/s";
    }

    public static string FormatBytes(ulong bytes)
    {
        if (bytes >= 1024UL * 1024 * 1024 * 1024) return $"{bytes / (1024.0 * 1024 * 1024 * 1024):0.1} TiB";
        if (bytes >= 1024UL * 1024 * 1024) return $"{bytes / (1024.0 * 1024 * 1024):0.1} GiB";
        if (bytes >= 1024UL * 1024) return $"{bytes / (1024.0 * 1024):0.0} MiB";
        if (bytes >= 1024UL) return $"{bytes / 1024.0:0.0} KiB";
        return $"{bytes} B";
    }

    private static string FormatGiB(ulong bytes) => $"{bytes / (1024.0 * 1024 * 1024):0.1} GiB";

    private static string FormatUptime(double seconds)
    {
        var ts = TimeSpan.FromSeconds(Math.Max(0, seconds));
        if (ts.Days > 0) return $"up {ts.Days}d {ts.Hours:00}h";
        if (ts.Hours > 0) return $"up {ts.Hours}h {ts.Minutes:00}m";
        return $"up {ts.Minutes}m";
    }

    private bool SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
}
