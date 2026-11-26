using System.Text;
using System.Text.Json;
using SSHMon.Core.Collectors;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class Sm2MetricsTests
{
    private static string FrameLine(object payload) =>
        "SM2\t" + JsonSerializer.Serialize(payload) + "\n";

    [Fact]
    public void Decoder_HandlesChunkedStreamAndLeadingPreamble()
    {
        var decoder = new Sm2FrameDecoder();
        string raw = "Welcome to Ubuntu 24.04\nLast login: Mon\n"
            + FrameLine(new { kind = "basic", sequence = 0, uptime = 100.5, bootID = "boot-1", coreCount = 2 });
        byte[] bytes = Encoding.UTF8.GetBytes(raw);

        var frames = new List<RawMetricsFrame>();
        for (int i = 0; i < bytes.Length; i += 7)
        {
            int len = Math.Min(7, bytes.Length - i);
            frames.AddRange(decoder.Append(bytes.AsSpan(i, len)));
        }

        decoder.Finish();
        Assert.Single(frames);
        Assert.Equal("basic", frames[0].Kind);
        Assert.Equal("boot-1", frames[0].BootId);
        Assert.Equal(100.5, frames[0].Uptime);
    }

    [Fact]
    public void Decoder_RejectsOversizedFrameAndExcessivePreamble()
    {
        var oversizedDecoder = new Sm2FrameDecoder();
        byte[] huge = new byte[Sm2FrameDecoder.MaximumFrameBytes + 16];
        Array.Fill(huge, (byte)'A');
        var ex = Assert.Throws<Sm2FrameException>(() => oversizedDecoder.Append(huge));
        Assert.Equal(Sm2FrameErrorKind.OversizedFrame, ex.Kind);

        var noisyDecoder = new Sm2FrameDecoder();
        string noise = new string('x', Sm2FrameDecoder.MaximumIgnoredPreambleBytes + 100) + "\n";
        var ex2 = Assert.Throws<Sm2FrameException>(() => noisyDecoder.Append(noise));
        Assert.Equal(Sm2FrameErrorKind.InvalidFrame, ex2.Kind);

        var incompleteDecoder = new Sm2FrameDecoder();
        incompleteDecoder.Append("SM2\t{\"kind\":\"basic\"");
        var ex3 = Assert.Throws<Sm2FrameException>(() => incompleteDecoder.Finish());
        Assert.Equal(Sm2FrameErrorKind.IncompleteFrame, ex3.Kind);
    }

    [Fact]
    public void Processor_ComputesCpuMemoryNetworkDiskVolumesTempsContainersProcesses()
    {
        var processor = new MetricsProcessor();
        var t0 = new DateTimeOffset(2026, 11, 25, 10, 0, 0, TimeSpan.Zero);

        var basic1 = new RawMetricsFrame
        {
            Kind = "basic",
            Sequence = 0,
            Uptime = 1000.0,
            BootId = "boot-abc",
            Hostname = "prod-01",
            OperatingSystem = "Ubuntu 24.04",
            Kernel = "6.8.0",
            CoreCount = 2,
            ClockTicks = 100,
            PageSize = 4096,
            Cpu =
            [
                "cpu  1000 0 200 8000 500 0 0 0",
                "cpu0 500 0 100 4000 250 0 0 0",
                "cpu1 500 0 100 4000 250 0 0 0"
            ],
            Load = "1.25 0.90 0.70 2/300 1234",
            Memory =
            [
                "MemTotal:       16384000 kB",
                "MemAvailable:    8192000 kB",
                "Cached:          2048000 kB",
                "SwapTotal:       2048000 kB",
                "SwapFree:        1536000 kB"
            ],
            Network =
            [
                "  eth0: 10000 100 0 0 0 0 0 0 20000 200 0 0 0 0 0 0",
                "  lo: 500 10 0 0 0 0 0 0 500 10 0 0 0 0 0 0",
                "  docker0: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0"
            ],
            Diskstats =
            [
                "259 0 nvme0n1 100 0 2000 50 200 0 4000 100 0 0 0",
                "259 1 nvme0n1p1 100 0 2000 50 200 0 4000 100 0 0 0"
            ],
            PartitionNames = ["nvme0n1p1"]
        };

        var snap1 = processor.Process(basic1, t0);
        Assert.NotNull(snap1);
        Assert.Equal(MetricAvailability.WarmingUp, snap1!.Modules["cpu"].Availability);
        Assert.Equal(50.0, snap1.Memory!.UsedPercent, precision: 2);
        Assert.Contains(snap1.Networks, n => n.Name == "eth0" && !n.IsVirtual);
        Assert.Contains(snap1.Networks, n => n.Name == "lo" && n.IsVirtual);
        Assert.Contains(snap1.Networks, n => n.Name == "docker0" && n.IsVirtual);

        // Second basic frame: +1s, iowait regresses slightly (500 -> 490) to verify no spike/underflow
        var basic2 = new RawMetricsFrame
        {
            Kind = "basic",
            Sequence = 1,
            Uptime = 1001.0,
            BootId = "boot-abc",
            Hostname = "prod-01",
            OperatingSystem = "Ubuntu 24.04",
            Kernel = "6.8.0",
            CoreCount = 2,
            ClockTicks = 100,
            PageSize = 4096,
            Cpu =
            [
                "cpu  1040 0 210 8050 490 0 0 0",
                "cpu0 520 0 105 4025 245 0 0 0",
                "cpu1 520 0 105 4025 245 0 0 0"
            ],
            Load = "1.30 0.92 0.71",
            Memory = basic1.Memory,
            Network =
            [
                "  eth0: 20000 110 0 0 0 0 0 0 50000 220 0 0 0 0 0 0",
                "  lo: 500 10 0 0 0 0 0 0 500 10 0 0 0 0 0 0"
            ],
            Diskstats =
            [
                "259 0 nvme0n1 110 0 2200 70 220 0 4400 140 0 0 0",
                "259 1 nvme0n1p1 110 0 2200 70 220 0 4400 140 0 0 0"
            ],
            PartitionNames = ["nvme0n1p1"]
        };

        var snap2 = processor.Process(basic2, t0.AddSeconds(1));
        Assert.NotNull(snap2);
        Assert.Equal(MetricAvailability.Available, snap2!.Modules["cpu"].Availability);
        // Delta active = 40 + 10 = 50, delta idle = 50 (+ 0 for regressed iowait) => 50%
        Assert.Equal(50.0, snap2.Cpu!.OverallPercent!.Value, precision: 2);
        var eth0 = snap2.Networks.Single(n => n.Name == "eth0");
        Assert.Equal(10_000.0, eth0.ReceiveBytesPerSecond!.Value, precision: 2);
        Assert.Equal(30_000.0, eth0.TransmitBytesPerSecond!.Value, precision: 2);

        var nvme = snap2.Disks.Single(d => d.Name == "nvme0n1");
        Assert.False(nvme.IsPartition);
        Assert.Equal(200 * 512.0, nvme.ReadBytesPerSecond!.Value, precision: 2);
        Assert.Equal(400 * 512.0, nvme.WriteBytesPerSecond!.Value, precision: 2);
        Assert.Equal(2.0, nvme.AverageReadLatencyMilliseconds!.Value, precision: 2);

        // Volumes frame with noise filtering + IP attachment
        var volFrame = new RawMetricsFrame
        {
            Kind = "volumes",
            Sequence = 0,
            Uptime = 1001.0,
            BootId = "boot-abc",
            VolumeLines =
            [
                "Filesystem 1024-blocks Used Available Capacity Mounted on",
                "/dev/nvme0n1p2 100000 40000 60000 40% /",
                "tmpfs 8000 100 7900 2% /run",
                "overlay 100000 40000 60000 40% /var/lib/docker/overlay2/abc/merged",
                "/dev/loop0 50000 50000 0 100% /snap/core22/123"
            ],
            InterfaceLines =
            [
                "2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0"
            ]
        };
        var snapVol = processor.Process(volFrame, t0.AddSeconds(1));
        Assert.Single(snapVol!.Volumes);
        Assert.Equal("/", snapVol.Volumes[0].MountPoint);
        Assert.Contains("10.0.0.10/24", snapVol.Networks.Single(n => n.Name == "eth0").Addresses);

        // Temperatures
        var tempFrame = new RawMetricsFrame
        {
            Kind = "temperatures",
            Sequence = 0,
            Uptime = 1001.0,
            BootId = "boot-abc",
            Temperatures =
            [
                new RawTemperature { Id = "/sys/class/hwmon/hwmon0/temp1_input", Device = "coretemp", Label = "Package id 0", Value = "56500" },
                new RawTemperature { Id = "/sys/class/hwmon/hwmon1/temp1_input", Device = "nvme", Label = "Composite", Value = "41000" }
            ]
        };
        var snapTemp = processor.Process(tempFrame, t0.AddSeconds(1));
        Assert.Equal(2, snapTemp!.Temperatures.Count);
        Assert.True(snapTemp.Temperatures.Single(t => t.Device == "coretemp").IsCpuCandidate);
        Assert.Equal(56.5, snapTemp.Temperatures.Single(t => t.Device == "coretemp").Celsius, precision: 2);
        Assert.False(snapTemp.Temperatures.Single(t => t.Device == "nvme").IsCpuCandidate);

        // Containers (CPU normalized by coreCount = 2: 120% -> 60%)
        var contFrame = new RawMetricsFrame
        {
            Kind = "containers",
            Sequence = 0,
            Uptime = 1001.0,
            BootId = "boot-abc",
            ContainerList = ["{\"ID\":\"abc123456789\",\"Names\":\"api\",\"State\":\"running\",\"Status\":\"Up 2h\"}"],
            ContainerStats = ["{\"ID\":\"abc123456789\",\"CPUPerc\":\"120.0%\",\"MemUsage\":\"512MiB / 2GiB\",\"MemPerc\":\"25.0%\"}"]
        };
        var snapCont = processor.Process(contFrame, t0.AddSeconds(1));
        Assert.Single(snapCont!.Containers);
        Assert.Equal(60.0, snapCont.Containers[0].CpuPercent!.Value, precision: 2);
        Assert.Equal(512UL * 1024 * 1024, snapCont.Containers[0].MemoryBytes);

        // Direct processes (macOS/netd style normalized by coreCount = 2: 150% -> 75%)
        var procFrame = new RawMetricsFrame
        {
            Kind = "processes",
            Sequence = 0,
            Uptime = 1001.0,
            BootId = "boot-abc",
            DirectProcesses =
            [
                new DirectProcess { Pid = 42, Name = "worker", State = "R", CpuPercent = 150.0, RssKilobytes = 1024 }
            ]
        };
        var snapProc = processor.Process(procFrame, t0.AddSeconds(1));
        Assert.Single(snapProc!.Processes);
        Assert.Equal(75.0, snapProc.Processes[0].CpuPercent!.Value, precision: 2);
        Assert.Equal(1024UL * 1024, snapProc.Processes[0].ResidentBytes);

        // Stale transition when uptime advances >20s with slowHibernated=true
        var basicLater = new RawMetricsFrame
        {
            Kind = "basic",
            Sequence = 25,
            Uptime = 1025.0,
            BootId = "boot-abc",
            CoreCount = 2,
            Cpu = basic2.Cpu,
            Memory = basic2.Memory,
            Network = basic2.Network
        };
        var snapStale = processor.Process(basicLater, t0.AddSeconds(25), slowHibernated: true);
        Assert.Equal(MetricAvailability.Stale, snapStale!.Modules["temperatures"].Availability);
        Assert.Contains("休眠", snapStale.Modules["temperatures"].Message);
    }

    [Fact]
    public void RemoteCollectorScripts_UseUnixLfLineEndings()
    {
        string basic = RemoteCollectorScripts.GetBasicScript();
        string slow = RemoteCollectorScripts.GetSlowScript();
        Assert.DoesNotContain("\r", basic);
        Assert.DoesNotContain("\r", slow);
        Assert.Contains("uname -s", basic);
        Assert.Contains("Darwin)", basic);
        Assert.Contains("Linux)", basic);
        // Cached static strings return identical references
        Assert.Same(basic, RemoteCollectorScripts.GetBasicScript());
        Assert.Same(slow, RemoteCollectorScripts.GetSlowScript());
    }

    [Fact]
    public void Processor_RejectsMalformedNumericColumnsInsteadOfShifting()
    {
        var processor = new MetricsProcessor();
        var t0 = new DateTimeOffset(2026, 11, 25, 10, 0, 0, TimeSpan.Zero);

        var frame = new RawMetricsFrame
        {
            Kind = "basic",
            Sequence = 0,
            Uptime = 500.0,
            BootId = "boot-malformed",
            CoreCount = 2,
            Cpu =
            [
                // Malformed CPU token ("bad" in column 2) MUST be rejected, not shifted!
                "cpu  1000 bad 200 8000 500 0 0 0",
                "cpu0 500 0 100 4000 250 0 0 0"
            ],
            Memory =
            [
                "MemTotal:       16384000 kB",
                "MemAvailable:    8192000 kB"
            ],
            Network =
            [
                // Malformed network token ("NaN" in col 2) MUST be rejected instead of shifting tx_bytes!
                "  eth0: 10000 NaN 0 0 0 0 0 0 20000 200 0 0 0 0 0 0 0",
                "  eth1: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0"
            ],
            Diskstats =
            [
                // Malformed disk counter ("err" in reads) MUST be rejected instead of shifting write sectors!
                "259 0 nvme0n1 err 0 2000 50 200 0 4000 100 0 0 0 0",
                "259 1 nvme1n1 100 0 2000 50 200 0 4000 100 0 0 0"
            ]
        };

        var snap = processor.Process(frame, t0);
        Assert.NotNull(snap);
        Assert.Null(snap!.Cpu);
        Assert.Equal(MetricAvailability.Unavailable, snap.Modules["cpu"].Availability);
        Assert.Single(snap.Networks);
        Assert.Equal("eth1", snap.Networks[0].Name);
        Assert.Single(snap.Disks);
        Assert.Equal("nvme1n1", snap.Disks[0].Name);
    }

    [Fact]
    public void SshOutputSanitizer_StripsOscCsiAndTwoByteEscSequences()
    {
        string dirty = "\u001B]0;Evil Title\u0007hello \u001B[31mworld\u001B[0m \u001B]52;c;YWJj\u001B\\ok \u001B(B\u001B7end";
        string cleaned = SshOutputSanitizer.Clean(dirty);
        Assert.Equal("hello world ok end", cleaned);
    }
}
