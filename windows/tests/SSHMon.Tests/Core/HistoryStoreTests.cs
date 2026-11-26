using System.IO;
using SSHMon.Core.Models;
using SSHMon.Core.Persistence;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class HistoryStoreTests : IDisposable
{
    private readonly string _tempDir;

    public HistoryStoreTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "sshmon-hist-test-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public async Task AppendsRawAndMinuteAggregatesAndPreservesSessionGaps()
    {
        string dbPath = Path.Combine(_tempDir, "history.sqlite");
        await using var store = new HistoryStore(dbPath);

        var hostId = Guid.NewGuid();
        var sessionA = Guid.NewGuid();
        var sessionB = Guid.NewGuid();
        var baseTime = new DateTimeOffset(2026, 11, 25, 10, 0, 0, TimeSpan.Zero);

        // 3 samples in minute 0 under session A
        await store.AppendAsync([
            new BasicHistorySample(hostId, baseTime.AddSeconds(1), sessionA, cpuPercent: 20, memoryPercent: 50, networkSourceId: "eth0", receiveBytesPerSecond: 100),
            new BasicHistorySample(hostId, baseTime.AddSeconds(2), sessionA, cpuPercent: 40, memoryPercent: 60, networkSourceId: "eth0", receiveBytesPerSecond: 200),
            // Duplicate timestamp ignored
            new BasicHistorySample(hostId, baseTime.AddSeconds(2), sessionA, cpuPercent: 99, memoryPercent: 99, networkSourceId: "eth0", receiveBytesPerSecond: 999),
            // Disconnect gap, then new session B at minute 2
            new BasicHistorySample(hostId, baseTime.AddMinutes(2).AddSeconds(5), sessionB, cpuPercent: 80, memoryPercent: 70, networkSourceId: "eth0", receiveBytesPerSecond: 400)
        ], now: baseTime.AddMinutes(3));

        // 1h query uses raw samples
        var raw = await store.QueryAsync(hostId, baseTime, baseTime.AddMinutes(5), HistoryResolution.Automatic);
        Assert.Equal(3, raw.Count);
        Assert.Equal(20.0, raw[0].CpuPercent!.Value, precision: 2);
        Assert.Equal(40.0, raw[1].CpuPercent!.Value, precision: 2);
        Assert.Equal(sessionA, raw[0].SessionId);
        Assert.Equal(sessionB, raw[2].SessionId);

        // >1h query automatically selects minute table with averaged values
        var minutes = await store.QueryAsync(hostId, baseTime.AddHours(-2), baseTime.AddMinutes(5), HistoryResolution.Automatic);
        Assert.Equal(2, minutes.Count);
        Assert.Equal(30.0, minutes[0].CpuPercent!.Value, precision: 2); // avg(20, 40)
        Assert.Equal(55.0, minutes[0].MemoryPercent!.Value, precision: 2); // avg(50, 60)
        Assert.Equal(80.0, minutes[1].CpuPercent!.Value, precision: 2);
    }

    [Fact]
    public async Task MailboxEnqueueAndRetentionCleanupWork()
    {
        string dbPath = Path.Combine(_tempDir, "retention.sqlite");
        var retention = new HistoryRetention(RawIntervalSeconds: 60, SummaryIntervalSeconds: 120, MaximumRawRowsPerHost: 2, MaximumSummaryRowsPerHost: 2);
        await using var store = new HistoryStore(dbPath, retention);

        var hostId = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow;

        Assert.True(store.EnqueueSample(new BasicHistorySample(hostId, now.AddSeconds(-5), cpuPercent: 10)));
        Assert.True(store.EnqueueSample(new BasicHistorySample(hostId, now.AddSeconds(-4), cpuPercent: 20)));
        Assert.True(store.EnqueueSample(new BasicHistorySample(hostId, now.AddSeconds(-3), cpuPercent: 30)));

        await store.FlushMailboxAsync();
        await store.CleanupAsync(now);

        var rows = await store.QueryAsync(hostId, now.AddMinutes(-1), now.AddSeconds(5), HistoryResolution.Raw);
        Assert.Equal(2, rows.Count);
        Assert.Equal(20.0, rows[0].CpuPercent!.Value, precision: 2);
        Assert.Equal(30.0, rows[1].CpuPercent!.Value, precision: 2);

        // Future sample (> +5s) rejected
        await Assert.ThrowsAsync<HistoryStoreException>(() =>
            store.AppendAsync(new BasicHistorySample(hostId, now.AddSeconds(30), cpuPercent: 50), now));
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }
}
