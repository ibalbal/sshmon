using System.Text;
using SSHMon.Core.Alerts;
using SSHMon.Core.Collectors;
using SSHMon.Core.Mesh;
using SSHMon.Core.Models;
using SSHMon.Core.Sftp;

namespace SSHMon.Core.Demo;

/// <summary>
/// Full 6-server demonstration fleet (<c>production-01</c>, <c>production-02</c>, <c>mysql-01</c>,
/// <c>cache-01</c>, <c>worker-01</c>, <c>staging</c>) providing realistic 1Hz metrics fluctuation,
/// historical series with disconnect gaps, Docker containers &amp; processes, an interactive virtual
/// SFTP file system, demo alerts, and demo Mesh daemon status for full out-of-the-box evaluation.
/// </summary>
public sealed class DemoFleetService : IDisposable
{
    public sealed record DemoHostProfile(
        ServerDefinition Server,
        string OperatingSystem,
        string Kernel,
        int Cores,
        ulong MemoryTotalBytes,
        double BaseCpu,
        double BaseMemory,
        double BaseTemp,
        double BaseRxBytesPerSec,
        double BaseTxBytesPerSec,
        double BaseDiskReadBytesPerSec,
        double BaseDiskWriteBytesPerSec,
        double RootDiskUsedPercent,
        string PrimaryIp,
        bool TriggerDemoAlert = false);

    private readonly Dictionary<Guid, DemoHostProfile> _profiles = [];
    private readonly Dictionary<Guid, DemoVirtualSftp> _sftpByHost = [];
    private readonly Dictionary<Guid, long> _sequenceByHost = [];
    private readonly Dictionary<Guid, double> _uptimeByHost = [];
    private readonly Dictionary<Guid, MetricsSnapshot> _latestSnapshots = [];
    private readonly AlertEvaluator _alertEvaluator = new([
        new AlertRule(AlertMetric.Cpu, threshold: 88, consecutiveSamples: 3, cooldownSeconds: 60),
        new AlertRule(AlertMetric.Memory, threshold: 90, consecutiveSamples: 3, cooldownSeconds: 60),
        new AlertRule(AlertMetric.Disk, threshold: 90, consecutiveSamples: 3, cooldownSeconds: 60)
    ]);

    private CancellationTokenSource? _tickCts;
    private int _tickCount;

    public IReadOnlyList<ServerDefinition> Servers { get; }
    public IReadOnlyList<JumpChannel> JumpChannels { get; }
    public MeshDaemonStatus DemoMeshStatus { get; }

    public event Action<Guid, MetricsSnapshot>? SnapshotUpdated;
    public event Action<AlertEvent>? AlertRaised;

    public DemoFleetService()
    {
        var bastionId = Guid.Parse("11111111-1111-1111-1111-111111111001");
        JumpChannels =
        [
            new JumpChannel
            {
                Id = bastionId,
                Name = "prod-bastion-ap",
                Host = "bastion.demo.internal",
                Port = 2222,
                Username = "ops",
                Authentication = SshAuthenticationMethod.PrivateKey,
                IdentityFile = "~/.ssh/id_ed25519"
            }
        ];

        var profiles = new[]
        {
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220001"), Name = "production-01", Host = "10.20.1.11", Port = 22, Username = "ubuntu", Authentication = AuthenticationMethod.Agent, JumpChannelId = bastionId },
                "Ubuntu 24.04.1 LTS", "6.8.0-49-generic", 8, 32UL * 1024 * 1024 * 1024,
                BaseCpu: 38, BaseMemory: 61, BaseTemp: 52, BaseRxBytesPerSec: 18_500_000, BaseTxBytesPerSec: 24_200_000,
                BaseDiskReadBytesPerSec: 6_400_000, BaseDiskWriteBytesPerSec: 11_200_000, RootDiskUsedPercent: 54, PrimaryIp: "10.20.1.11/24"),
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220002"), Name = "production-02", Host = "10.20.1.12", Port = 22, Username = "ubuntu", Authentication = AuthenticationMethod.Agent, JumpChannelId = bastionId },
                "Ubuntu 24.04.1 LTS", "6.8.0-49-generic", 8, 32UL * 1024 * 1024 * 1024,
                BaseCpu: 44, BaseMemory: 66, BaseTemp: 55, BaseRxBytesPerSec: 21_100_000, BaseTxBytesPerSec: 27_800_000,
                BaseDiskReadBytesPerSec: 5_100_000, BaseDiskWriteBytesPerSec: 9_800_000, RootDiskUsedPercent: 58, PrimaryIp: "10.20.1.12/24"),
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220003"), Name = "mysql-01", Host = "10.20.2.21", Port = 22, Username = "dba", Authentication = AuthenticationMethod.Agent, JumpChannelId = bastionId },
                "Debian GNU/Linux 12 (bookworm)", "6.1.0-28-amd64", 16, 64UL * 1024 * 1024 * 1024,
                BaseCpu: 67, BaseMemory: 82, BaseTemp: 64, BaseRxBytesPerSec: 32_400_000, BaseTxBytesPerSec: 48_900_000,
                BaseDiskReadBytesPerSec: 42_000_000, BaseDiskWriteBytesPerSec: 68_500_000, RootDiskUsedPercent: 78, PrimaryIp: "10.20.2.21/24"),
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220004"), Name = "cache-01", Host = "10.20.2.31", Port = 22, Username = "redis", Authentication = AuthenticationMethod.Agent },
                "Alpine Linux 3.20", "6.6.63-0-lts", 4, 16UL * 1024 * 1024 * 1024,
                BaseCpu: 22, BaseMemory: 74, BaseTemp: 46, BaseRxBytesPerSec: 41_200_000, BaseTxBytesPerSec: 43_600_000,
                BaseDiskReadBytesPerSec: 1_200_000, BaseDiskWriteBytesPerSec: 2_800_000, RootDiskUsedPercent: 31, PrimaryIp: "10.20.2.31/24"),
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220005"), Name = "worker-01", Host = "10.20.3.41", Port = 22, Username = "worker", Authentication = AuthenticationMethod.Agent },
                "Rocky Linux 9.4", "5.14.0-427.el9.x86_64", 12, 32UL * 1024 * 1024 * 1024,
                BaseCpu: 86, BaseMemory: 79, BaseTemp: 76, BaseRxBytesPerSec: 9_400_000, BaseTxBytesPerSec: 6_200_000,
                BaseDiskReadBytesPerSec: 18_500_000, BaseDiskWriteBytesPerSec: 22_100_000, RootDiskUsedPercent: 91, PrimaryIp: "10.20.3.41/24",
                TriggerDemoAlert: true),
            new DemoHostProfile(
                new ServerDefinition { Id = Guid.Parse("22222222-2222-2222-2222-222222220006"), Name = "staging", Host = "10.20.9.50", Port = 22, Username = "dev", Authentication = AuthenticationMethod.Agent },
                "Ubuntu 24.04.1 LTS", "6.8.0-49-generic", 4, 8UL * 1024 * 1024 * 1024,
                BaseCpu: 14, BaseMemory: 42, BaseTemp: 41, BaseRxBytesPerSec: 1_800_000, BaseTxBytesPerSec: 1_400_000,
                BaseDiskReadBytesPerSec: 900_000, BaseDiskWriteBytesPerSec: 1_600_000, RootDiskUsedPercent: 39, PrimaryIp: "10.20.9.50/24")
        };

        Servers = profiles.Select(p => p.Server).ToList();
        foreach (var profile in profiles)
        {
            _profiles[profile.Server.Id] = profile;
            _sequenceByHost[profile.Server.Id] = 0;
            _uptimeByHost[profile.Server.Id] = 86_400 * (3 + (_profiles.Count * 2));
            _sftpByHost[profile.Server.Id] = new DemoVirtualSftp(profile.Server.Name);
            _latestSnapshots[profile.Server.Id] = GenerateSnapshot(profile, DateTimeOffset.UtcNow, tick: 0);
        }

        DemoMeshStatus = BuildDemoMeshStatus();
    }

    public MetricsSnapshot? GetLatestSnapshot(Guid hostId) =>
        _latestSnapshots.TryGetValue(hostId, out var snap) ? snap : null;

    public ISftpFileSystem GetVirtualSftp(Guid hostId) =>
        _sftpByHost.TryGetValue(hostId, out var fs)
            ? fs
            : throw new KeyNotFoundException($"Demo host {hostId} not found.");

    public void Start()
    {
        if (_tickCts is not null)
        {
            return;
        }

        _tickCts = new CancellationTokenSource();
        var ct = _tickCts.Token;
        _ = Task.Run(async () =>
        {
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
            try
            {
                while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
                {
                    StepOnce(DateTimeOffset.UtcNow);
                }
            }
            catch (OperationCanceledException)
            {
            }
        });
    }

    public void Stop()
    {
        _tickCts?.Cancel();
        _tickCts?.Dispose();
        _tickCts = null;
    }

    public void StepOnce(DateTimeOffset now)
    {
        int tick = Interlocked.Increment(ref _tickCount);
        foreach (var profile in _profiles.Values)
        {
            var snap = GenerateSnapshot(profile, now, tick);
            _latestSnapshots[profile.Server.Id] = snap;
            SnapshotUpdated?.Invoke(profile.Server.Id, snap);

            var histSample = new BasicHistorySample(
                hostId: profile.Server.Id,
                sampledAt: now,
                sessionId: profile.Server.Id,
                cpuPercent: snap.Cpu?.OverallPercent,
                memoryPercent: snap.Memory?.UsedPercent,
                networkSourceId: "eth0",
                receiveBytesPerSecond: snap.Networks.FirstOrDefault()?.ReceiveBytesPerSecond,
                sendBytesPerSecond: snap.Networks.FirstOrDefault()?.TransmitBytesPerSecond,
                diskSourceId: "nvme0n1",
                readBytesPerSecond: snap.Disks.FirstOrDefault()?.ReadBytesPerSecond,
                writeBytesPerSecond: snap.Disks.FirstOrDefault()?.WriteBytesPerSecond,
                temperatureCelsius: snap.Temperatures.FirstOrDefault(t => t.IsCpuCandidate)?.Celsius,
                volumePercent: snap.Volumes.FirstOrDefault()?.CapacityPercent);

            foreach (var alert in _alertEvaluator.Evaluate(histSample, now))
            {
                AlertRaised?.Invoke(alert);
            }
        }
    }

    /// <summary>
    /// Generates realistic historical series including an intentional disconnect gap
    /// so UI charts can demonstrate gap-preserving rendering.
    /// </summary>
    public IReadOnlyList<BasicHistorySample> GenerateHistorySamples(Guid hostId, TimeSpan window, DateTimeOffset? until = null)
    {
        if (!_profiles.TryGetValue(hostId, out var profile))
        {
            return [];
        }

        DateTimeOffset end = until ?? DateTimeOffset.UtcNow;
        int stepSeconds = window.TotalHours <= 1.5 ? 10 : 60;
        int totalPoints = Math.Max(10, (int)(window.TotalSeconds / stepSeconds));
        var sessionA = Guid.NewGuid();
        var sessionB = Guid.NewGuid();
        int gapStart = totalPoints / 3;
        int gapEnd = gapStart + Math.Max(3, totalPoints / 18);

        var samples = new List<BasicHistorySample>(totalPoints);
        for (int i = 0; i <= totalPoints; i++)
        {
            if (i >= gapStart && i <= gapEnd)
            {
                // Intentional disconnect gap
                continue;
            }

            DateTimeOffset ts = end.AddSeconds(-(totalPoints - i) * stepSeconds);
            double wave = Math.Sin(i * 0.27) * 6.5 + Math.Cos(i * 0.11) * 3.2;
            double cpu = Math.Clamp(profile.BaseCpu + wave, 1, 99);
            double mem = Math.Clamp(profile.BaseMemory + Math.Sin(i * 0.08) * 2.5, 5, 98);
            double rx = Math.Max(0, profile.BaseRxBytesPerSec * (1.0 + Math.Sin(i * 0.35) * 0.35));
            double tx = Math.Max(0, profile.BaseTxBytesPerSec * (1.0 + Math.Cos(i * 0.31) * 0.32));

            samples.Add(new BasicHistorySample(
                hostId: hostId,
                sampledAt: ts,
                sessionId: i < gapStart ? sessionA : sessionB,
                cpuPercent: cpu,
                memoryPercent: mem,
                networkSourceId: "eth0",
                receiveBytesPerSecond: rx,
                sendBytesPerSecond: tx,
                diskSourceId: "nvme0n1",
                readBytesPerSecond: profile.BaseDiskReadBytesPerSec,
                writeBytesPerSecond: profile.BaseDiskWriteBytesPerSec,
                temperatureCelsius: profile.BaseTemp + Math.Sin(i * 0.15) * 2.0,
                volumePercent: profile.RootDiskUsedPercent));
        }

        return samples;
    }

    private MetricsSnapshot GenerateSnapshot(DemoHostProfile p, DateTimeOffset now, int tick)
    {
        long seq = _sequenceByHost[p.Server.Id] = _sequenceByHost[p.Server.Id] + 1;
        double uptime = _uptimeByHost[p.Server.Id] = _uptimeByHost[p.Server.Id] + 1.0;

        // Periodic spike on worker-01 to demonstrate alert trigger + recovery
        double spike = p.TriggerDemoAlert && (tick % 30 is >= 5 and <= 11) ? 9.0 : 0.0;
        double cpuOverall = Math.Clamp(p.BaseCpu + Math.Sin(tick * 0.45 + p.Cores) * 5.2 + spike, 1, 99.4);

        var perCore = new Dictionary<string, double>(p.Cores, StringComparer.Ordinal);
        for (int c = 0; c < p.Cores; c++)
        {
            perCore[$"cpu{c}"] = Math.Clamp(cpuOverall + Math.Sin(tick * 0.6 + c * 1.1) * 8.0, 0.5, 100);
        }

        double memPct = Math.Clamp(p.BaseMemory + Math.Sin(tick * 0.12 + p.Cores) * 1.8, 5, 97);
        ulong memUsed = (ulong)(p.MemoryTotalBytes * (memPct / 100.0));
        ulong memAvail = p.MemoryTotalBytes - memUsed;

        double rx = Math.Max(0, p.BaseRxBytesPerSec * (1.0 + Math.Sin(tick * 0.5) * 0.25));
        double tx = Math.Max(0, p.BaseTxBytesPerSec * (1.0 + Math.Cos(tick * 0.4) * 0.22));
        double rd = Math.Max(0, p.BaseDiskReadBytesPerSec * (1.0 + Math.Sin(tick * 0.33) * 0.3));
        double wr = Math.Max(0, p.BaseDiskWriteBytesPerSec * (1.0 + Math.Cos(tick * 0.29) * 0.28));
        double temp = Math.Clamp(p.BaseTemp + Math.Sin(tick * 0.2) * 2.4 + spike * 0.6, 28, 94);

        ulong rootTotal = 500UL * 1024 * 1024 * 1024;
        ulong rootUsed = (ulong)(rootTotal * (p.RootDiskUsedPercent / 100.0));

        var ok = new ModuleStatus(MetricAvailability.Available, null, now);
        var modules = new Dictionary<string, ModuleStatus>(StringComparer.Ordinal)
        {
            ["cpu"] = ok,
            ["memory"] = ok,
            ["network"] = ok,
            ["disks"] = ok,
            ["volumes"] = ok,
            ["temperatures"] = ok,
            ["processes"] = ok,
            ["containers"] = ok
        };

        return new MetricsSnapshot(
            ReceivedAt: now,
            ServerUptime: uptime,
            Sequence: seq,
            Host: new HostInfo(p.Server.Name, p.OperatingSystem, p.Kernel, p.Cores),
            Cpu: new CpuUsage(cpuOverall, perCore, [Math.Round(cpuOverall / 100.0 * p.Cores, 2), Math.Round(cpuOverall / 105.0 * p.Cores, 2), Math.Round(cpuOverall / 115.0 * p.Cores, 2)]),
            Memory: new MemoryUsage(p.MemoryTotalBytes, memAvail, memUsed, 4UL * 1024 * 1024 * 1024, 512UL * 1024 * 1024, memAvail / 2),
            Networks:
            [
                new NetworkInterfaceMetrics("eth0", (ulong)(seq * rx), (ulong)(seq * tx), rx, tx, 0, 0, 0, 0, [p.PrimaryIp], false),
                new NetworkInterfaceMetrics("lo", 1_024_000, 1_024_000, 1_200, 1_200, 0, 0, 0, 0, ["127.0.0.1/8"], true)
            ],
            Disks:
            [
                new DiskUsageMetrics("nvme0n1", 259, 0, false, rd, wr, rd / 16384.0, wr / 16384.0, 0.45, 0.82)
            ],
            Volumes:
            [
                new VolumeUsageMetrics("/dev/nvme0n1p2", "/", rootTotal, rootUsed, rootTotal - rootUsed, p.RootDiskUsedPercent),
                new VolumeUsageMetrics("/dev/nvme0n1p3", "/data", 2000UL * 1024 * 1024 * 1024, 920UL * 1024 * 1024 * 1024, 1080UL * 1024 * 1024 * 1024, 46.0)
            ],
            Temperatures:
            [
                new TemperatureReading("/sys/class/hwmon/hwmon0/temp1_input", "coretemp", "Package id 0", temp, true),
                new TemperatureReading("/sys/class/hwmon/hwmon1/temp1_input", "nvme", "Composite", Math.Max(32, temp - 11), false)
            ],
            Processes: BuildDemoProcesses(p, cpuOverall),
            Containers: BuildDemoContainers(p, cpuOverall),
            Modules: modules,
            Diagnostics: []);
    }

    private static IReadOnlyList<ProcessUsageMetrics> BuildDemoProcesses(DemoHostProfile p, double cpu) =>
    [
        new ProcessUsageMetrics(1042, 1200, p.Server.Name.StartsWith("mysql") ? "mysqld" : p.Server.Name.StartsWith("cache") ? "redis-server" : "api-gateway", Math.Round(cpu * 0.46, 1), 2_400_000_000, "R"),
        new ProcessUsageMetrics(1884, 2400, "envoy", Math.Round(cpu * 0.18, 1), 620_000_000, "S"),
        new ProcessUsageMetrics(2210, 3100, "otel-collector", Math.Round(cpu * 0.09, 1), 310_000_000, "S"),
        new ProcessUsageMetrics(3091, 4500, "dockerd", Math.Round(cpu * 0.05, 1), 245_000_000, "S")
    ];

    private static IReadOnlyList<ContainerUsageMetrics> BuildDemoContainers(DemoHostProfile p, double cpu) =>
    [
        new ContainerUsageMetrics("a1b2c3d4e5f6", $"{p.Server.Name}-app", "running", "Up 14 days", Math.Round(cpu * 0.52, 1), 1_610_612_736, 4_294_967_296, 37.5),
        new ContainerUsageMetrics("f6e5d4c3b2a1", "nginx-ingress", "running", "Up 14 days", Math.Round(cpu * 0.12, 1), 134_217_728, 536_870_912, 25.0),
        new ContainerUsageMetrics("998877665544", "node-exporter", "running", "Up 14 days", Math.Round(cpu * 0.03, 1), 46_137_344, 268_435_456, 17.2)
    ];

    private static MeshDaemonStatus BuildDemoMeshStatus() => new()
    {
        Running = true,
        Version = "0.8.0",
        Pid = Environment.ProcessId,
        LoggedIn = true,
        ServerUrl = MeshDaemonController.DefaultServerUrl,
        SignalConnected = true,
        SelfNodeId = "node-win-demo-01",
        SelfPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDemoWindowsKey",
        SelfNatType = MeshNatType.EasyCone,
        SelfPolicy = new MeshNodeSelfPolicy { AllowHostMetrics = true, AllowHostPty = false, ActAsConnector = true, SubnetPolicy = new MeshSubnetPolicy { Mode = MeshSubnetMode.LanAuto } },
        User = new MeshUserInfo { Id = "user-demo", Username = "demo", Role = "user", MaxNodes = 20, RelayKbpsCap = 8192 },
        Peers =
        [
            new MeshPeerRuntimeStatus
            {
                Node = new MeshNodeInfo { Id = "node-lab-ubuntu", Name = "HomeLab Ubuntu", Hostname = "homelab", OsType = "linux", Version = "0.8.0", Online = true, NatType = MeshNatType.EasyCone, ActAsConnector = true, SubnetPolicy = new MeshSubnetPolicy { Mode = MeshSubnetMode.LanAuto }, LanSubnets = ["10.20.0.0/16"] },
                LinkType = MeshLinkType.Direct,
                RttMillis = 4
            },
            new MeshPeerRuntimeStatus
            {
                Node = new MeshNodeInfo { Id = "node-office-mac", Name = "Office Mac Studio", Hostname = "mac-studio", OsType = "darwin", Version = "0.8.0", Online = true, NatType = MeshNatType.HardSymmetric, AllowHostMetrics = true, AllowHostPty = true },
                LinkType = MeshLinkType.Relay,
                RttMillis = 24
            }
        ]
    };

    public void Dispose() => Stop();
}

/// <summary>
/// In-memory virtual SFTP filesystem for demo hosts, supporting browsing, text editing,
/// directory creation, renaming, chmod, and recursive deletion.
/// </summary>
public sealed class DemoVirtualSftp : ISftpFileSystem
{
    private sealed class VirtualNode
    {
        public string Name { get; set; } = string.Empty;
        public bool IsDirectory { get; set; }
        public uint Permissions { get; set; }
        public DateTimeOffset ModifiedAt { get; set; } = DateTimeOffset.UtcNow;
        public byte[] Content { get; set; } = [];
        public Dictionary<string, VirtualNode> Children { get; } = new(StringComparer.Ordinal);
    }

    private readonly object _lock = new();
    private readonly VirtualNode _root = new() { Name = "/", IsDirectory = true, Permissions = 0x41ED };

    public bool IsConnected => true;

    public DemoVirtualSftp(string hostName)
    {
        SeedDirectory("/etc/nginx", [
            ("nginx.conf", $"# Demo nginx configuration for {hostName}\nworker_processes auto;\nevents {{ worker_connections 4096; }}\n", 0x81A4)
        ]);
        SeedDirectory("/var/log/app", [
            ("access.log", $"2026-11-25T07:00:00Z INFO {hostName} GET /health 200 1.2ms\n2026-11-25T07:01:00Z INFO {hostName} POST /v1/orders 201 14.8ms\n", 0x81A4),
            ("error.log", $"2026-11-25T06:55:12Z WARN {hostName} upstream retry succeeded in 42ms\n", 0x81A4)
        ]);
        SeedDirectory("/srv/app", [
            ("docker-compose.yml", $"services:\n  app:\n    image: ghcr.io/demo/{hostName}:latest\n    restart: unless-stopped\n", 0x81A4),
            ("README.md", $"# {hostName}\n\nSSH Mon Windows Demo Server.\n", 0x81A4)
        ]);
    }

    private void SeedDirectory(string path, IEnumerable<(string Name, string Text, uint Perms)> files)
    {
        var dir = EnsureDirLocked(path);
        foreach (var (name, text, perms) in files)
        {
            dir.Children[name] = new VirtualNode
            {
                Name = name,
                IsDirectory = false,
                Permissions = perms,
                Content = Encoding.UTF8.GetBytes(text),
                ModifiedAt = DateTimeOffset.UtcNow.AddMinutes(-15)
            };
        }
    }

    private VirtualNode EnsureDirLocked(string path)
    {
        string norm = SftpPath.Normalize(path);
        var current = _root;
        foreach (string seg in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (!current.Children.TryGetValue(seg, out var next))
            {
                next = new VirtualNode { Name = seg, IsDirectory = true, Permissions = 0x41ED };
                current.Children[seg] = next;
            }

            current = next;
        }

        return current;
    }

    private VirtualNode? FindNodeLocked(string path)
    {
        string norm = SftpPath.Normalize(path);
        if (norm == "/") return _root;
        var current = _root;
        foreach (string seg in norm.Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (!current.IsDirectory || !current.Children.TryGetValue(seg, out var next))
            {
                return null;
            }

            current = next;
        }

        return current;
    }

    public Task<string> GetRealPathAsync(string path, CancellationToken cancellationToken = default) =>
        Task.FromResult(string.IsNullOrWhiteSpace(path) || path == "." ? "/srv/app" : SftpPath.Normalize(path));

    public Task<IReadOnlyList<SftpDirectoryEntry>> ListDirectoryAsync(string directoryPath, CancellationToken cancellationToken = default)
    {
        string norm = SftpPath.Normalize(directoryPath);
        lock (_lock)
        {
            var node = FindNodeLocked(norm) ?? throw SftpException.RemoteFailure("路径不存在", 2);
            if (!node.IsDirectory) throw SftpException.RemoteFailure("目标不是目录", 4);

            var list = node.Children.Values
                .OrderByDescending(n => n.IsDirectory)
                .ThenBy(n => n.Name, StringComparer.Ordinal)
                .Select(n => new SftpDirectoryEntry(
                    n.Name,
                    SftpPath.Join(norm, n.Name),
                    n.IsDirectory ? SftpEntryKind.Directory : SftpEntryKind.RegularFile,
                    TargetIsDirectory: false,
                    Size: n.IsDirectory ? null : (ulong)n.Content.Length,
                    Permissions: n.Permissions,
                    ModifiedAt: n.ModifiedAt))
                .ToList();
            return Task.FromResult<IReadOnlyList<SftpDirectoryEntry>>(list);
        }
    }

    public Task CreateDirectoryAsync(string remotePath, uint permissions = 0x1ED, CancellationToken cancellationToken = default)
    {
        lock (_lock)
        {
            var dir = EnsureDirLocked(remotePath);
            dir.Permissions = 0x4000u | (permissions & 0x0FFFu);
        }

        return Task.CompletedTask;
    }

    public Task RenameAsync(string oldPath, string newPath, bool overwrite = false, CancellationToken cancellationToken = default)
    {
        string src = SftpPath.Normalize(oldPath);
        string dst = SftpPath.Normalize(newPath);
        lock (_lock)
        {
            var srcParent = FindNodeLocked(SftpPath.Parent(src)) ?? throw SftpException.RemoteFailure("源父目录不存在", 2);
            string srcName = SftpPath.FileName(src);
            if (!srcParent.Children.TryGetValue(srcName, out var item))
            {
                throw SftpException.RemoteFailure("源文件不存在", 2);
            }

            var dstParent = FindNodeLocked(SftpPath.Parent(dst)) ?? throw SftpException.RemoteFailure("目标父目录不存在", 2);
            string dstName = SftpPath.ValidateSingleName(SftpPath.FileName(dst));
            if (!overwrite && dstParent.Children.ContainsKey(dstName))
            {
                throw SftpException.RemoteFailure("目标文件已存在", 4);
            }

            srcParent.Children.Remove(srcName);
            item.Name = dstName;
            dstParent.Children[dstName] = item;
        }

        return Task.CompletedTask;
    }

    public Task SetPermissionsAsync(string remotePath, uint permissions, CancellationToken cancellationToken = default)
    {
        lock (_lock)
        {
            var node = FindNodeLocked(remotePath) ?? throw SftpException.RemoteFailure("路径不存在", 2);
            node.Permissions = (node.IsDirectory ? 0x4000u : 0x8000u) | (permissions & 0x0FFFu);
        }

        return Task.CompletedTask;
    }

    public Task DeleteFileAsync(string remotePath, CancellationToken cancellationToken = default)
    {
        string norm = SftpPath.Normalize(remotePath);
        lock (_lock)
        {
            var parent = FindNodeLocked(SftpPath.Parent(norm)) ?? throw SftpException.RemoteFailure("路径不存在", 2);
            parent.Children.Remove(SftpPath.FileName(norm));
        }

        return Task.CompletedTask;
    }

    public Task DeleteDirectoryRecursiveAsync(string remotePath, int maxDepth = 32, CancellationToken cancellationToken = default) =>
        DeleteFileAsync(remotePath, cancellationToken);

    public Task<(string Text, uint? Permissions)> ReadTextFileAsync(
        string remotePath,
        ulong maxBytes = SftpService.MaxEditableTextBytes,
        CancellationToken cancellationToken = default)
    {
        lock (_lock)
        {
            var node = FindNodeLocked(remotePath) ?? throw SftpException.RemoteFailure("文件不存在", 2);
            if ((ulong)node.Content.Length > maxBytes) throw SftpException.FileTooLarge(maxBytes);
            if (Array.IndexOf(node.Content, (byte)0) >= 0) throw SftpException.BinaryNotEditable();
            return Task.FromResult((Encoding.UTF8.GetString(node.Content), (uint?)node.Permissions));
        }
    }

    public Task WriteTextFileAsync(string text, string remotePath, uint? permissions = null, CancellationToken cancellationToken = default)
    {
        string norm = SftpPath.Normalize(remotePath);
        lock (_lock)
        {
            var parent = EnsureDirLocked(SftpPath.Parent(norm));
            string name = SftpPath.ValidateSingleName(SftpPath.FileName(norm));
            parent.Children[name] = new VirtualNode
            {
                Name = name,
                IsDirectory = false,
                Permissions = 0x8000u | ((permissions ?? 0x1A4u) & 0x0FFFu),
                Content = Encoding.UTF8.GetBytes(text),
                ModifiedAt = DateTimeOffset.UtcNow
            };
        }

        return Task.CompletedTask;
    }

    public async Task<Guid> EnqueueUploadAsync(
        string localPath,
        string remoteDirectory,
        UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        var taskId = Guid.NewGuid();
        byte[] bytes = await File.ReadAllBytesAsync(localPath, cancellationToken).ConfigureAwait(false);
        string name = SftpPath.ValidateSingleName(Path.GetFileName(localPath));
        string remoteDir = SftpPath.Normalize(remoteDirectory);
        string targetPath = SftpPath.Join(remoteDir, name);

        lock (_lock)
        {
            var parent = EnsureDirLocked(remoteDir);
            if (parent.Children.ContainsKey(name))
            {
                if (conflictResolution == UploadConflictResolution.Skip)
                {
                    onProgress?.Invoke(new SftpTransferProgress(taskId, SftpTransferDirection.Upload, localPath, targetPath, SftpTransferStatus.Skipped, 0, (ulong)bytes.Length));
                    return taskId;
                }

                if (conflictResolution == UploadConflictResolution.KeepBoth)
                {
                    name = SftpDirectoryEntry.UniqueNonConflictingName(name, parent.Children.Keys.ToHashSet(StringComparer.Ordinal));
                    targetPath = SftpPath.Join(remoteDir, name);
                }
            }

            parent.Children[name] = new VirtualNode
            {
                Name = name,
                IsDirectory = false,
                Permissions = 0x81A4,
                Content = bytes,
                ModifiedAt = DateTimeOffset.UtcNow
            };
        }

        onProgress?.Invoke(new SftpTransferProgress(taskId, SftpTransferDirection.Upload, localPath, targetPath, SftpTransferStatus.Completed, (ulong)bytes.Length, (ulong)bytes.Length));
        return taskId;
    }

    public async Task<Guid> EnqueueDownloadAsync(
        string remotePath,
        string localPath,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        var taskId = Guid.NewGuid();
        byte[] bytes;
        lock (_lock)
        {
            var node = FindNodeLocked(remotePath) ?? throw SftpException.RemoteFailure("文件不存在", 2);
            bytes = node.Content.ToArray();
        }

        await File.WriteAllBytesAsync(localPath, bytes, cancellationToken).ConfigureAwait(false);
        onProgress?.Invoke(new SftpTransferProgress(taskId, SftpTransferDirection.Download, localPath, remotePath, SftpTransferStatus.Completed, (ulong)bytes.Length, (ulong)bytes.Length));
        return taskId;
    }

    public async Task<IReadOnlyList<Guid>> EnqueueUploadDirectoryAsync(
        string localDirectoryPath,
        string remoteParentDirectory,
        UploadConflictResolution conflictResolution = UploadConflictResolution.Overwrite,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(localDirectoryPath) || !Directory.Exists(localDirectoryPath))
        {
            throw SftpException.LocalFile("本地目录不存在。");
        }

        string trimmedLocal = localDirectoryPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string dirName = SftpPath.ValidateSingleName(Path.GetFileName(trimmedLocal));
        string remoteRoot = SftpPath.Join(SftpPath.Normalize(remoteParentDirectory), dirName);

        var taskIds = new List<Guid>();
        await UploadDirectoryCoreAsync(new DirectoryInfo(trimmedLocal), remoteRoot, conflictResolution, onProgress, taskIds, 32, cancellationToken).ConfigureAwait(false);
        return taskIds;
    }

    private async Task UploadDirectoryCoreAsync(
        DirectoryInfo localDir,
        string remoteDir,
        UploadConflictResolution conflictResolution,
        Action<SftpTransferProgress>? onProgress,
        List<Guid> taskIds,
        int remainingDepth,
        CancellationToken ct)
    {
        if (remainingDepth < 0)
        {
            throw SftpException.LocalFile("本地目录层级过深，已中止递归上传。");
        }

        ct.ThrowIfCancellationRequested();
        await CreateDirectoryAsync(remoteDir, 0x1EDu, ct).ConfigureAwait(false);

        foreach (var file in localDir.EnumerateFiles())
        {
            ct.ThrowIfCancellationRequested();
            if ((file.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                continue;
            }

            taskIds.Add(await EnqueueUploadAsync(file.FullName, remoteDir, conflictResolution, onProgress, ct).ConfigureAwait(false));
        }

        foreach (var subDir in localDir.EnumerateDirectories())
        {
            ct.ThrowIfCancellationRequested();
            if ((subDir.Attributes & FileAttributes.ReparsePoint) != 0)
            {
                continue;
            }

            string subName = SftpPath.ValidateSingleName(subDir.Name);
            await UploadDirectoryCoreAsync(subDir, SftpPath.Join(remoteDir, subName), conflictResolution, onProgress, taskIds, remainingDepth - 1, ct).ConfigureAwait(false);
        }
    }

    public async Task<IReadOnlyList<Guid>> EnqueueDownloadDirectoryAsync(
        string remoteDirectoryPath,
        string localParentDirectory,
        Action<SftpTransferProgress>? onProgress = null,
        CancellationToken cancellationToken = default)
    {
        string normRemote = SftpPath.Normalize(remoteDirectoryPath);
        string folderName = normRemote == "/" ? "root" : SftpPath.ValidateSingleName(SftpPath.FileName(normRemote));
        string localRoot = Path.GetFullPath(Path.Combine(localParentDirectory, folderName));
        Directory.CreateDirectory(localRoot);

        var taskIds = new List<Guid>();
        await DownloadDirectoryCoreAsync(normRemote, localRoot, localRoot, onProgress, taskIds, 32, cancellationToken).ConfigureAwait(false);
        return taskIds;
    }

    private async Task DownloadDirectoryCoreAsync(
        string remoteDir,
        string localDir,
        string localRootFull,
        Action<SftpTransferProgress>? onProgress,
        List<Guid> taskIds,
        int remainingDepth,
        CancellationToken ct)
    {
        if (remainingDepth < 0)
        {
            throw SftpException.RemoteFailure("远端目录层级过深，已中止递归下载。");
        }

        ct.ThrowIfCancellationRequested();
        var entries = await ListDirectoryAsync(remoteDir, ct).ConfigureAwait(false);
        foreach (var entry in entries)
        {
            ct.ThrowIfCancellationRequested();
            string safeName = SftpPath.ValidateSingleName(entry.Name);
            string localChild = SftpService.EnsurePathInsideRoot(localRootFull, Path.Combine(localDir, safeName));
            if (entry.Kind == SftpEntryKind.Directory)
            {
                Directory.CreateDirectory(localChild);
                await DownloadDirectoryCoreAsync(entry.Path, localChild, localRootFull, onProgress, taskIds, remainingDepth - 1, ct).ConfigureAwait(false);
            }
            else if (entry.Kind == SftpEntryKind.RegularFile)
            {
                taskIds.Add(await EnqueueDownloadAsync(entry.Path, localChild, onProgress, ct).ConfigureAwait(false));
            }
        }
    }
}
