using SSHMon.Core.Alerts;
using SSHMon.Core.Models;
using Xunit;

namespace SSHMon.Tests.Core;

public sealed class AlertEvaluatorTests
{
    [Fact]
    public void TriggersAfterConsecutiveSamplesAndEnforcesHysteresisAndCooldown()
    {
        var hostId = Guid.NewGuid();
        var session1 = Guid.NewGuid();
        var session2 = Guid.NewGuid();
        var t0 = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);

        var evaluator = new AlertEvaluator([
            new AlertRule(AlertMetric.Cpu, threshold: 90, recoveryThreshold: 85, consecutiveSamples: 3, cooldownSeconds: 300, maximumSampleAgeSeconds: 10),
            new AlertRule(AlertMetric.Disk, threshold: 90, consecutiveSamples: 2, cooldownSeconds: 60)
        ]);

        // 2 samples above threshold -> not triggered yet
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0, session1, cpuPercent: 92), t0));
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(1), session1, cpuPercent: 93), t0.AddSeconds(1)));

        // 3rd sample -> triggers
        var triggered = evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(2), session1, cpuPercent: 95), t0.AddSeconds(2));
        Assert.Single(triggered);
        Assert.Equal(AlertEventKind.Triggered, triggered[0].Kind);
        Assert.Equal(AlertMetric.Cpu, triggered[0].Metric);

        // 87% is inside hysteresis band (85..90) -> must NOT recover
        for (int i = 3; i <= 6; i++)
        {
            Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(i), session1, cpuPercent: 87), t0.AddSeconds(i)));
        }

        // 3 samples <= 85% -> recovers
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(7), session1, cpuPercent: 85), t0.AddSeconds(7)));
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(8), session1, cpuPercent: 82), t0.AddSeconds(8)));
        var recovered = evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(9), session1, cpuPercent: 80), t0.AddSeconds(9));
        Assert.Single(recovered);
        Assert.Equal(AlertEventKind.Recovered, recovered[0].Kind);

        // Disconnect and reconnect under new session within cooldown (300s) -> cooldown must STILL block re-trigger!
        evaluator.Disconnect(hostId);
        for (int i = 10; i <= 15; i++)
        {
            Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(i), session2, cpuPercent: 98), t0.AddSeconds(i)));
        }

        // After cooldown expires -> triggers again
        var tAfter = t0.AddSeconds(310);
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, tAfter, session2, cpuPercent: 95), tAfter));
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, tAfter.AddSeconds(1), session2, cpuPercent: 96), tAfter.AddSeconds(1)));
        var retriggered = evaluator.Evaluate(new BasicHistorySample(hostId, tAfter.AddSeconds(2), session2, cpuPercent: 97), tAfter.AddSeconds(2));
        Assert.Single(retriggered);
        Assert.Equal(AlertEventKind.Triggered, retriggered[0].Kind);
    }

    [Fact]
    public void RejectsFutureOutOfOrderAndStaleSamplesWithoutCorruptingState()
    {
        var hostId = Guid.NewGuid();
        var session = Guid.NewGuid();
        var t0 = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);

        var evaluator = new AlertEvaluator([
            new AlertRule(AlertMetric.Memory, threshold: 90, consecutiveSamples: 2, cooldownSeconds: 60, maximumSampleAgeSeconds: 10)
        ]);

        // Future sample (+30s) must be rejected and NOT advance LastSample
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(30), session, memoryPercent: 99), t0));

        // Legitimate samples at t0 and t0+1 must still work!
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0, session, memoryPercent: 95), t0));

        // Out-of-order / duplicate sample at t0 must be ignored
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0, session, memoryPercent: 95), t0.AddSeconds(1)));

        // Valid t0+1 triggers
        var events = evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(1), session, memoryPercent: 96), t0.AddSeconds(1));
        Assert.Single(events);
        Assert.Equal(AlertEventKind.Triggered, events[0].Kind);

        // Stale sample (age 25s > 10s) cannot trigger recovery
        Assert.Empty(evaluator.Evaluate(new BasicHistorySample(hostId, t0.AddSeconds(5), session, memoryPercent: 10), t0.AddSeconds(30)));
    }

    [Fact]
    public async Task ThreadSafeUnderParallelEvaluateDisconnectAndRuleUpdates()
    {
        var evaluator = new AlertEvaluator([
            new AlertRule(AlertMetric.Cpu, threshold: 80, consecutiveSamples: 2, cooldownSeconds: 10),
            new AlertRule(AlertMetric.Memory, threshold: 85, consecutiveSamples: 2, cooldownSeconds: 10)
        ]);

        var hostIds = Enumerable.Range(0, 8).Select(_ => Guid.NewGuid()).ToArray();
        var t0 = new DateTimeOffset(2026, 11, 25, 12, 0, 0, TimeSpan.Zero);

        var tasks = new List<Task>();
        for (int w = 0; w < 8; w++)
        {
            int workerIdx = w;
            tasks.Add(Task.Run(() =>
            {
                var session = Guid.NewGuid();
                for (int i = 0; i < 200; i++)
                {
                    var ts = t0.AddSeconds(i);
                    var hostId = hostIds[(workerIdx + i) % hostIds.Length];
                    _ = evaluator.Evaluate(
                        new BasicHistorySample(hostId, ts, session, cpuPercent: (i % 2 == 0) ? 95 : 40, memoryPercent: 90),
                        ts);

                    if (i % 25 == 0)
                    {
                        evaluator.Disconnect(hostId);
                    }

                    if (i % 40 == 0)
                    {
                        evaluator.Rules = [
                            new AlertRule(AlertMetric.Cpu, threshold: 80, consecutiveSamples: 2, cooldownSeconds: 10),
                            new AlertRule(AlertMetric.Memory, threshold: 85, consecutiveSamples: 2, cooldownSeconds: 10)
                        ];
                    }
                }
            }));
        }

        await Task.WhenAll(tasks);
    }
}
