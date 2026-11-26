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

public sealed class CoreHeatCell : INotifyPropertyChanged
{
    private int _coreIndex;
    private string _label = string.Empty;
    private double _percent;

    public event PropertyChangedEventHandler? PropertyChanged;

    public int CoreIndex
    {
        get => _coreIndex;
        set => SetField(ref _coreIndex, value);
    }

    public string Label
    {
        get => _label;
        set => SetField(ref _label, value);
    }

    public double Percent
    {
        get => _percent;
        set
        {
            if (Math.Abs(_percent - value) > 0.05 || double.IsNaN(_percent))
            {
                _percent = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(PercentText));
                OnPropertyChanged(nameof(HeatTone));
                OnPropertyChanged(nameof(BarOpacity));
            }
        }
    }

    public string PercentText => $"{Math.Round(_percent):0}%";
    public string HeatTone => _percent >= 85 ? "coral" : _percent >= 65 ? "copper" : _percent >= 35 ? "blue" : "mint";
    public double BarOpacity => Math.Clamp(0.22 + (_percent / 100.0) * 0.78, 0.22, 1.0);

    public void Update(int coreIndex, string label, double percent)
    {
        CoreIndex = coreIndex;
        Label = label;
        Percent = percent;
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

public sealed class ContainerItemViewModel : INotifyPropertyChanged
{
    private string _id = string.Empty;
    private string _name = string.Empty;
    private string _state = string.Empty;
    private string _status = string.Empty;
    private double? _cpuPercent;
    private ulong? _memoryBytes;
    private string _cpuText = "--";
    private string _memText = "--";

    public event PropertyChangedEventHandler? PropertyChanged;

    public string Id
    {
        get => _id;
        set => SetField(ref _id, value);
    }

    public string Name
    {
        get => _name;
        set => SetField(ref _name, value);
    }

    public string State
    {
        get => _state;
        set
        {
            if (SetField(ref _state, value))
            {
                OnPropertyChanged(nameof(IsRunning));
                OnPropertyChanged(nameof(StatusTone));
            }
        }
    }

    public string Status
    {
        get => _status;
        set => SetField(ref _status, value);
    }

    public double? CpuPercent
    {
        get => _cpuPercent;
        set => SetField(ref _cpuPercent, value);
    }

    public ulong? MemoryBytes
    {
        get => _memoryBytes;
        set => SetField(ref _memoryBytes, value);
    }

    public bool IsRunning => string.Equals(_state, "running", StringComparison.OrdinalIgnoreCase);
    public string StatusTone => IsRunning ? "mint" : "muted";

    public string CpuText
    {
        get => _cpuText;
        set
        {
            if (SetField(ref _cpuText, value))
            {
                OnPropertyChanged(nameof(SummaryText));
            }
        }
    }

    public string MemText
    {
        get => _memText;
        set
        {
            if (SetField(ref _memText, value))
            {
                OnPropertyChanged(nameof(SummaryText));
            }
        }
    }

    public string SummaryText => $"{_cpuText} · {_memText}";

    public void UpdateFrom(ContainerUsageMetrics c)
    {
        Id = c.Id;
        Name = c.Name;
        State = c.State;
        Status = c.Status;
        CpuPercent = c.CpuPercent;
        MemoryBytes = c.MemoryBytes;
        CpuText = c.CpuPercent.HasValue ? $"{c.CpuPercent.Value:0.0}%" : "--";
        MemText = c.MemoryBytes.HasValue ? HostItemViewModel.FormatBytes(c.MemoryBytes.Value) : "--";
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

public sealed class ProcessItemViewModel : INotifyPropertyChanged
{
    private int _pid;
    private string _name = string.Empty;
    private string _state = string.Empty;
    private double? _cpuPercent;
    private ulong _residentBytes;
    private string _cpuText = "--";
    private string _memText = "--";

    public event PropertyChangedEventHandler? PropertyChanged;

    public int Pid
    {
        get => _pid;
        set => SetField(ref _pid, value);
    }

    public string Name
    {
        get => _name;
        set => SetField(ref _name, value);
    }

    public string State
    {
        get => _state;
        set => SetField(ref _state, value);
    }

    public double? CpuPercent
    {
        get => _cpuPercent;
        set => SetField(ref _cpuPercent, value);
    }

    public ulong ResidentBytes
    {
        get => _residentBytes;
        set => SetField(ref _residentBytes, value);
    }

    public string CpuText
    {
        get => _cpuText;
        set
        {
            if (SetField(ref _cpuText, value))
            {
                OnPropertyChanged(nameof(SummaryText));
            }
        }
    }

    public string MemText
    {
        get => _memText;
        set
        {
            if (SetField(ref _memText, value))
            {
                OnPropertyChanged(nameof(SummaryText));
            }
        }
    }

    public string SummaryText => $"{_cpuText} · {_memText}";

    public void UpdateFrom(ProcessUsageMetrics p)
    {
        Pid = p.Pid;
        Name = p.Name;
        State = p.State;
        CpuPercent = p.CpuPercent;
        ResidentBytes = p.ResidentBytes;
        CpuText = p.CpuPercent.HasValue ? $"{p.CpuPercent.Value:0.0}%" : "--";
        MemText = HostItemViewModel.FormatBytes(p.ResidentBytes);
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

public sealed class VolumeItemViewModel : INotifyPropertyChanged
{
    private string _mountPoint = "/";
    private string _filesystem = string.Empty;
    private double _capacityPercent;
    private string _usageText = string.Empty;

    public event PropertyChangedEventHandler? PropertyChanged;

    public string MountPoint
    {
        get => _mountPoint;
        set => SetField(ref _mountPoint, value);
    }

    public string Filesystem
    {
        get => _filesystem;
        set => SetField(ref _filesystem, value);
    }

    public double CapacityPercent
    {
        get => _capacityPercent;
        set
        {
            if (Math.Abs(_capacityPercent - value) > 0.05 || double.IsNaN(_capacityPercent))
            {
                _capacityPercent = value;
                OnPropertyChanged();
                OnPropertyChanged(nameof(CapacityText));
                OnPropertyChanged(nameof(Tone));
            }
        }
    }

    public string CapacityText => $"{Math.Round(_capacityPercent):0}%";

    public string UsageText
    {
        get => _usageText;
        set => SetField(ref _usageText, value);
    }

    public string Tone => _capacityPercent >= 90 ? "coral" : _capacityPercent >= 78 ? "copper" : "mint";

    public void UpdateFrom(VolumeUsageMetrics v)
    {
        MountPoint = v.MountPoint;
        Filesystem = v.Filesystem;
        CapacityPercent = v.CapacityPercent;
        UsageText = $"{HostItemViewModel.FormatBytes(v.UsedBytes)} / {HostItemViewModel.FormatBytes(v.TotalBytes)}";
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

/// <summary>
/// Per-host live telemetry ViewModel implementing <see cref="IHostCardState"/> for both
/// WorkspaceWindow and Desktop Residency windows.
/// Uses in-place updates for core heatmap, containers, processes, and volumes to eliminate UI flicker.
/// </summary>
public sealed class HostItemViewModel : IHostCardState
{
    private const int HistoryCapacity = 60;
    private const int TopListLimit = 3;
    private const int ExpandedListLimit = 30;
    private const int VolumesLimit = 16;

    private readonly Queue<double?> _cpuRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _memRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _netUpRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _netDownRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _diskReadRing = new(HistoryCapacity + 1);
    private readonly Queue<double?> _diskWriteRing = new(HistoryCapacity + 1);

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
    private IReadOnlyList<double?> _diskReadHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double?> _diskWriteHistory60s = Array.Empty<double?>();
    private IReadOnlyList<double> _perCoreCpuPercents = Array.Empty<double>();

    private int _totalContainerCount;
    private int _runningContainerCount;
    private int _totalProcessCount;
    private bool _sortProcessesByMemory;

    private string? _selectedNetworkInterfaceId;
    private IReadOnlyList<string> _availableNetworkInterfaces = Array.Empty<string>();
    private string? _selectedVolumeMountPoint;
    private IReadOnlyList<string> _availableVolumeMountPoints = Array.Empty<string>();
    private string? _selectedDiskId;
    private IReadOnlyList<string> _availableDiskIds = Array.Empty<string>();
    private string? _selectedTemperatureSensorId;
    private IReadOnlyList<string> _availableTemperatureSensors = Array.Empty<string>();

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
                OnPropertyChanged(nameof(IsStale));
                OnPropertyChanged(nameof(SampleAgeText));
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
                OnPropertyChanged(nameof(SampleAgeText));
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
        private set
        {
            if (SetField(ref _diagnosticMessage, value))
            {
                OnPropertyChanged(nameof(HasDiagnostic));
            }
        }
    }

    public bool HasDiagnostic => !string.IsNullOrWhiteSpace(_diagnosticMessage);

    public bool IsStale => IsOnline && LastSampledAt.HasValue && (DateTimeOffset.UtcNow - LastSampledAt.Value).TotalSeconds > 10;

    public string SampleAgeText
    {
        get
        {
            if (!LastSampledAt.HasValue)
            {
                return IsConnecting ? "连接中…" : "--";
            }

            double secs = Math.Max(0, (DateTimeOffset.UtcNow - LastSampledAt.Value).TotalSeconds);
            if (secs < 2) return "刚刚";
            if (secs < 60) return $"{(int)Math.Floor(secs)}s 前";
            int mins = (int)Math.Floor(secs / 60);
            if (mins < 60) return $"{mins}m 前";
            return $"{(int)Math.Floor(secs / 3600)}h 前";
        }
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
    public double? DiskReadBps => PrimaryDisk?.ReadBytesPerSecond;
    public double? DiskWriteBps => PrimaryDisk?.WriteBytesPerSecond;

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

    public string SelectedNetworkDetailsText
    {
        get
        {
            var net = PrimaryNetwork;
            if (net is null) return "--";

            var parts = new List<string>(3);
            if (net.Addresses is { Count: > 0 })
            {
                parts.Add(string.Join(", ", net.Addresses.Take(2)));
            }

            parts.Add($"收 {FormatBytes(net.ReceivedBytes)} · 发 {FormatBytes(net.TransmittedBytes)}");

            ulong drops = net.ReceiveDrops + net.TransmitDrops;
            ulong errs = net.ReceiveErrors + net.TransmitErrors;
            if (drops > 0 || errs > 0)
            {
                parts.Add($"丢包 {drops} · 错 {errs}");
            }

            return string.Join(" · ", parts);
        }
    }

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

    public string SelectedDiskLabel => PrimaryDisk?.Name ?? "--";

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

    public int? RttMs => _rttMs;

    public string RttText => _rttMs.HasValue ? $"{_rttMs.Value}ms" : "--";

    public string RttTone =>
        !_rttMs.HasValue ? "muted"
        : _rttMs.Value < 50 ? "mint"
        : _rttMs.Value <= 150 ? "copper"
        : "coral";

    public string TempText => TemperatureCelsius.HasValue ? $"{Math.Round(TemperatureCelsius.Value):0}°C" : "--";

    public string SelectedTemperatureSensorLabel =>
        PrimaryTemperature is { } t ? FormatTemperatureSensorLabel(t) : "--";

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
    public IReadOnlyList<double?> DiskReadHistory60s => _diskReadHistory60s;
    public IReadOnlyList<double?> DiskWriteHistory60s => _diskWriteHistory60s;
    public IReadOnlyList<double> PerCoreCpuPercents => _perCoreCpuPercents;

    public ObservableCollection<CoreHeatCell> PerCoreHeatmap { get; } = [];
    public ObservableCollection<ContainerItemViewModel> TopContainers { get; } = [];
    public ObservableCollection<ContainerItemViewModel> AllContainers { get; } = [];
    public ObservableCollection<ProcessItemViewModel> TopProcesses { get; } = [];
    public ObservableCollection<ProcessItemViewModel> AllProcesses { get; } = [];
    public ObservableCollection<VolumeItemViewModel> Volumes { get; } = [];

    public int TotalContainerCount
    {
        get => _totalContainerCount;
        private set
        {
            if (SetField(ref _totalContainerCount, value))
            {
                OnPropertyChanged(nameof(HasMoreContainers));
            }
        }
    }

    public int RunningContainerCount
    {
        get => _runningContainerCount;
        private set => SetField(ref _runningContainerCount, value);
    }

    public bool HasContainers => TopContainers.Count > 0;
    public bool HasMoreContainers => _totalContainerCount > TopContainers.Count;

    public int TotalProcessCount
    {
        get => _totalProcessCount;
        private set
        {
            if (SetField(ref _totalProcessCount, value))
            {
                OnPropertyChanged(nameof(HasMoreProcesses));
            }
        }
    }

    public bool HasProcesses => TopProcesses.Count > 0;
    public bool HasMoreProcesses => _totalProcessCount > TopProcesses.Count;

    public bool SortProcessesByMemory
    {
        get => _sortProcessesByMemory;
        set
        {
            if (SetField(ref _sortProcessesByMemory, value))
            {
                UpdateProcesses(_latestSnapshot?.Processes ?? Array.Empty<ProcessUsageMetrics>());
            }
        }
    }

    // Per-module device selectors (auto-primary when null)

    public string? SelectedNetworkInterfaceId
    {
        get => _selectedNetworkInterfaceId;
        set
        {
            string? norm = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
            if (SetField(ref _selectedNetworkInterfaceId, norm))
            {
                OnPropertyChanged(nameof(NetworkInterfaceLabel));
                OnPropertyChanged(nameof(NetworkUpBps));
                OnPropertyChanged(nameof(NetworkDownBps));
                OnPropertyChanged(nameof(NetworkUpText));
                OnPropertyChanged(nameof(NetworkDownText));
                OnPropertyChanged(nameof(SelectedNetworkDetailsText));
            }
        }
    }

    public IReadOnlyList<string> AvailableNetworkInterfaces => _availableNetworkInterfaces;

    public string? SelectedVolumeMountPoint
    {
        get => _selectedVolumeMountPoint;
        set
        {
            string? norm = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
            if (SetField(ref _selectedVolumeMountPoint, norm))
            {
                OnPropertyChanged(nameof(DiskPercent));
                OnPropertyChanged(nameof(DiskText));
                OnPropertyChanged(nameof(DiskMountSummary));
            }
        }
    }

    public IReadOnlyList<string> AvailableVolumeMountPoints => _availableVolumeMountPoints;

    public string? SelectedDiskId
    {
        get => _selectedDiskId;
        set
        {
            string? norm = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
            if (SetField(ref _selectedDiskId, norm))
            {
                OnPropertyChanged(nameof(SelectedDiskLabel));
                OnPropertyChanged(nameof(DiskReadBps));
                OnPropertyChanged(nameof(DiskWriteBps));
                OnPropertyChanged(nameof(DiskIoText));
            }
        }
    }

    public IReadOnlyList<string> AvailableDiskIds => _availableDiskIds;

    public string? SelectedTemperatureSensorId
    {
        get => _selectedTemperatureSensorId;
        set
        {
            string? norm = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
            if (SetField(ref _selectedTemperatureSensorId, norm))
            {
                OnPropertyChanged(nameof(SelectedTemperatureSensorLabel));
                OnPropertyChanged(nameof(TemperatureCelsius));
                OnPropertyChanged(nameof(TempText));
            }
        }
    }

    public IReadOnlyList<string> AvailableTemperatureSensors => _availableTemperatureSensors;

    private NetworkInterfaceMetrics? PrimaryNetwork
    {
        get
        {
            var nets = _latestSnapshot?.Networks;
            if (nets is null || nets.Count == 0) return null;
            if (!string.IsNullOrWhiteSpace(_selectedNetworkInterfaceId))
            {
                var matched = nets.FirstOrDefault(n =>
                    string.Equals(n.Id, _selectedNetworkInterfaceId, StringComparison.Ordinal)
                    || string.Equals(n.Name, _selectedNetworkInterfaceId, StringComparison.Ordinal));
                if (matched is not null) return matched;
            }
            return nets.FirstOrDefault(n => !n.IsVirtual) ?? nets[0];
        }
    }

    private VolumeUsageMetrics? PrimaryVolume
    {
        get
        {
            var vols = _latestSnapshot?.Volumes;
            if (vols is null || vols.Count == 0) return null;
            if (!string.IsNullOrWhiteSpace(_selectedVolumeMountPoint))
            {
                var matched = vols.FirstOrDefault(v =>
                    string.Equals(v.MountPoint, _selectedVolumeMountPoint, StringComparison.Ordinal));
                if (matched is not null) return matched;
            }
            return vols.FirstOrDefault(v => v.MountPoint == "/") ?? vols[0];
        }
    }

    private DiskUsageMetrics? PrimaryDisk
    {
        get
        {
            var disks = _latestSnapshot?.Disks;
            if (disks is null || disks.Count == 0) return null;
            if (!string.IsNullOrWhiteSpace(_selectedDiskId))
            {
                var matched = disks.FirstOrDefault(d =>
                    string.Equals(d.Name, _selectedDiskId, StringComparison.Ordinal)
                    || string.Equals(d.Id, _selectedDiskId, StringComparison.Ordinal));
                if (matched is not null) return matched;
            }
            return disks.FirstOrDefault(d => !d.IsPartition) ?? disks[0];
        }
    }

    private TemperatureReading? PrimaryTemperature
    {
        get
        {
            var temps = _latestSnapshot?.Temperatures;
            if (temps is null || temps.Count == 0) return null;
            if (!string.IsNullOrWhiteSpace(_selectedTemperatureSensorId))
            {
                var matched = temps.FirstOrDefault(t =>
                    string.Equals(t.Id, _selectedTemperatureSensorId, StringComparison.Ordinal)
                    || string.Equals(FormatTemperatureSensorLabel(t), _selectedTemperatureSensorId, StringComparison.Ordinal)
                    || string.Equals(t.Label, _selectedTemperatureSensorId, StringComparison.Ordinal));
                if (matched is not null) return matched;
            }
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
        OnPropertyChanged(nameof(RttTone));
        OnPropertyChanged(nameof(SampleAgeText));
        OnPropertyChanged(nameof(IsStale));
    }

    public void SetOffline(string? diagnostic = null, bool hostKeyChanged = false)
    {
        IsConnecting = false;
        IsOnline = false;
        HostKeyChanged = hostKeyChanged;
        DiagnosticMessage = diagnostic ?? string.Empty;
        _rttMs = null;

        // Preserve disconnect gap in sparklines (null breaks stroke)
        PushRing(_cpuRing, null);
        PushRing(_memRing, null);
        PushRing(_netUpRing, null);
        PushRing(_netDownRing, null);
        PushRing(_diskReadRing, null);
        PushRing(_diskWriteRing, null);
        PublishHistories();

        OnPropertyChanged(nameof(CompactMetricsText));
        OnPropertyChanged(nameof(RttMs));
        OnPropertyChanged(nameof(RttText));
        OnPropertyChanged(nameof(RttTone));
        OnPropertyChanged(nameof(SampleAgeText));
        OnPropertyChanged(nameof(IsStale));
    }

    public void UpdateRtt(int rttMs)
    {
        int clamped = Math.Max(1, rttMs);
        if (_rttMs == clamped) return;
        _rttMs = clamped;
        OnPropertyChanged(nameof(RttMs));
        OnPropertyChanged(nameof(RttText));
        OnPropertyChanged(nameof(RttTone));
    }

    public void SetAlertState(bool hasAlert, string? message)
    {
        HasAlert = hasAlert;
        AlertMessage = hasAlert ? (message ?? string.Empty) : string.Empty;
    }

    public void RefreshFreshness()
    {
        OnPropertyChanged(nameof(SampleAgeText));
        OnPropertyChanged(nameof(IsStale));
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

        UpdateAvailableDeviceLists(snapshot);

        PushRing(_cpuRing, CpuPercent);
        PushRing(_memRing, MemoryPercent);
        PushRing(_netUpRing, NetworkUpBps);
        PushRing(_netDownRing, NetworkDownBps);
        PushRing(_diskReadRing, DiskReadBps);
        PushRing(_diskWriteRing, DiskWriteBps);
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
        OnPropertyChanged(nameof(DiskReadBps));
        OnPropertyChanged(nameof(DiskWriteBps));
        OnPropertyChanged(nameof(CpuText));
        OnPropertyChanged(nameof(MemoryText));
        OnPropertyChanged(nameof(MemoryRatioText));
        OnPropertyChanged(nameof(SwapText));
        OnPropertyChanged(nameof(NetworkUpText));
        OnPropertyChanged(nameof(NetworkDownText));
        OnPropertyChanged(nameof(NetworkInterfaceLabel));
        OnPropertyChanged(nameof(SelectedNetworkDetailsText));
        OnPropertyChanged(nameof(DiskText));
        OnPropertyChanged(nameof(DiskMountSummary));
        OnPropertyChanged(nameof(SelectedDiskLabel));
        OnPropertyChanged(nameof(DiskIoText));
        OnPropertyChanged(nameof(RttMs));
        OnPropertyChanged(nameof(RttText));
        OnPropertyChanged(nameof(RttTone));
        OnPropertyChanged(nameof(TempText));
        OnPropertyChanged(nameof(SelectedTemperatureSensorLabel));
        OnPropertyChanged(nameof(LoadText));
        OnPropertyChanged(nameof(UptimeText));
        OnPropertyChanged(nameof(CompactMetricsText));
        OnPropertyChanged(nameof(LastSampledAt));
        OnPropertyChanged(nameof(SampleAgeText));
        OnPropertyChanged(nameof(IsStale));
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

    private void UpdateAvailableDeviceLists(MetricsSnapshot snapshot)
    {
        string[] nextNets = snapshot.Networks.Select(n => n.Name).Distinct(StringComparer.Ordinal).ToArray();
        if (!_availableNetworkInterfaces.SequenceEqual(nextNets, StringComparer.Ordinal))
        {
            _availableNetworkInterfaces = nextNets;
            OnPropertyChanged(nameof(AvailableNetworkInterfaces));
        }

        string[] nextVols = snapshot.Volumes.Select(v => v.MountPoint).Distinct(StringComparer.Ordinal).ToArray();
        if (!_availableVolumeMountPoints.SequenceEqual(nextVols, StringComparer.Ordinal))
        {
            _availableVolumeMountPoints = nextVols;
            OnPropertyChanged(nameof(AvailableVolumeMountPoints));
        }

        string[] nextDisks = snapshot.Disks.Select(d => d.Name).Distinct(StringComparer.Ordinal).ToArray();
        if (!_availableDiskIds.SequenceEqual(nextDisks, StringComparer.Ordinal))
        {
            _availableDiskIds = nextDisks;
            OnPropertyChanged(nameof(AvailableDiskIds));
        }

        string[] nextTemps = snapshot.Temperatures.Select(FormatTemperatureSensorLabel).Distinct(StringComparer.Ordinal).ToArray();
        if (!_availableTemperatureSensors.SequenceEqual(nextTemps, StringComparer.Ordinal))
        {
            _availableTemperatureSensors = nextTemps;
            OnPropertyChanged(nameof(AvailableTemperatureSensors));
        }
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

        // Update in-place by CoreIndex to prevent UI container recreation
        for (int i = 0; i < ordered.Count; i++)
        {
            if (i < PerCoreHeatmap.Count)
            {
                PerCoreHeatmap[i].Update(i, $"C{i}", ordered[i].Value);
            }
            else
            {
                var cell = new CoreHeatCell();
                cell.Update(i, $"C{i}", ordered[i].Value);
                PerCoreHeatmap.Add(cell);
            }
        }

        while (PerCoreHeatmap.Count > ordered.Count)
        {
            PerCoreHeatmap.RemoveAt(PerCoreHeatmap.Count - 1);
        }
    }

    private void UpdateContainers(IReadOnlyList<ContainerUsageMetrics> containers)
    {
        var ordered = containers
            .OrderByDescending(c => string.Equals(c.State, "running", StringComparison.OrdinalIgnoreCase))
            .ThenByDescending(c => c.CpuPercent ?? 0)
            .ThenByDescending(c => c.MemoryBytes ?? 0)
            .ToList();

        var allSlice = ordered.Take(ExpandedListLimit).ToList();
        var topSlice = ordered.Take(TopListLimit).ToList();

        SyncCollectionInPlace(
            AllContainers,
            allSlice,
            item => item.Id,
            src => src.Id,
            CreateContainerVm,
            static (item, src) => item.UpdateFrom(src),
            StringComparer.Ordinal);

        SyncCollectionInPlace(
            TopContainers,
            topSlice,
            item => item.Id,
            src => src.Id,
            CreateContainerVm,
            static (item, src) => item.UpdateFrom(src),
            StringComparer.Ordinal);

        TotalContainerCount = containers.Count;
        RunningContainerCount = containers.Count(c => string.Equals(c.State, "running", StringComparison.OrdinalIgnoreCase));
        OnPropertyChanged(nameof(HasContainers));
        OnPropertyChanged(nameof(HasMoreContainers));
    }

    private void UpdateProcesses(IReadOnlyList<ProcessUsageMetrics> processes)
    {
        var ordered = _sortProcessesByMemory
            ? processes
                .OrderByDescending(x => x.ResidentBytes)
                .ThenByDescending(x => x.CpuPercent ?? 0)
                .ThenBy(x => x.Pid)
                .ToList()
            : processes
                .OrderByDescending(x => x.CpuPercent ?? 0)
                .ThenByDescending(x => x.ResidentBytes)
                .ThenBy(x => x.Pid)
                .ToList();

        var allSlice = ordered.Take(ExpandedListLimit).ToList();
        var topSlice = ordered.Take(TopListLimit).ToList();

        SyncCollectionInPlace(
            AllProcesses,
            allSlice,
            item => item.Pid,
            src => src.Pid,
            CreateProcessVm,
            static (item, src) => item.UpdateFrom(src));

        SyncCollectionInPlace(
            TopProcesses,
            topSlice,
            item => item.Pid,
            src => src.Pid,
            CreateProcessVm,
            static (item, src) => item.UpdateFrom(src));

        TotalProcessCount = processes.Count;
        OnPropertyChanged(nameof(HasProcesses));
        OnPropertyChanged(nameof(HasMoreProcesses));
    }

    private void UpdateVolumes(IReadOnlyList<VolumeUsageMetrics> volumes)
    {
        var slice = volumes.Take(VolumesLimit).ToList();
        SyncCollectionInPlace(
            Volumes,
            slice,
            item => item.MountPoint,
            src => src.MountPoint,
            CreateVolumeVm,
            static (item, src) => item.UpdateFrom(src),
            StringComparer.Ordinal);
    }

    private static ContainerItemViewModel CreateContainerVm(ContainerUsageMetrics c)
    {
        var vm = new ContainerItemViewModel();
        vm.UpdateFrom(c);
        return vm;
    }

    private static ProcessItemViewModel CreateProcessVm(ProcessUsageMetrics p)
    {
        var vm = new ProcessItemViewModel();
        vm.UpdateFrom(p);
        return vm;
    }

    private static VolumeItemViewModel CreateVolumeVm(VolumeUsageMetrics v)
    {
        var vm = new VolumeItemViewModel();
        vm.UpdateFrom(v);
        return vm;
    }

    /// <summary>
    /// Reconciles an <see cref="ObservableCollection{T}"/> in-place by stable key so existing WPF
    /// visual containers stay mounted (eliminating hover flicker and dropped clicks on 1Hz telemetry updates).
    /// </summary>
    private static void SyncCollectionInPlace<TItem, TSource, TKey>(
        ObservableCollection<TItem> target,
        IReadOnlyList<TSource> sources,
        Func<TItem, TKey> itemKeySelector,
        Func<TSource, TKey> sourceKeySelector,
        Func<TSource, TItem> createItem,
        Action<TItem, TSource> updateItem,
        IEqualityComparer<TKey>? comparer = null)
    {
        comparer ??= EqualityComparer<TKey>.Default;

        for (int i = 0; i < sources.Count; i++)
        {
            var src = sources[i];
            TKey desiredKey = sourceKeySelector(src);
            int existingIdx = -1;

            for (int j = i; j < target.Count; j++)
            {
                if (comparer.Equals(itemKeySelector(target[j]), desiredKey))
                {
                    existingIdx = j;
                    break;
                }
            }

            if (existingIdx >= 0)
            {
                if (existingIdx != i)
                {
                    target.Move(existingIdx, i);
                }
                updateItem(target[i], src);
            }
            else
            {
                target.Insert(i, createItem(src));
            }
        }

        while (target.Count > sources.Count)
        {
            target.RemoveAt(target.Count - 1);
        }
    }

    private void PublishHistories()
    {
        _cpuHistory60s = _cpuRing.ToArray();
        _memHistory60s = _memRing.ToArray();
        _netUpHistory60s = _netUpRing.ToArray();
        _netDownHistory60s = _netDownRing.ToArray();
        _diskReadHistory60s = _diskReadRing.ToArray();
        _diskWriteHistory60s = _diskWriteRing.ToArray();
        OnPropertyChanged(nameof(CpuHistory60s));
        OnPropertyChanged(nameof(MemHistory60s));
        OnPropertyChanged(nameof(NetUpHistory60s));
        OnPropertyChanged(nameof(NetDownHistory60s));
        OnPropertyChanged(nameof(DiskReadHistory60s));
        OnPropertyChanged(nameof(DiskWriteHistory60s));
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

    private static string FormatTemperatureSensorLabel(TemperatureReading reading)
    {
        if (string.IsNullOrWhiteSpace(reading.Label))
        {
            return string.IsNullOrWhiteSpace(reading.Device) ? reading.Id : reading.Device;
        }
        if (string.IsNullOrWhiteSpace(reading.Device))
        {
            return reading.Label;
        }
        return $"{reading.Device} · {reading.Label}";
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
