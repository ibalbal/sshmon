using System.Text.Json.Serialization;
using SSHMon.Core.Models;

namespace SSHMon.Core.Alerts;

[JsonConverter(typeof(CamelCaseEnumJsonConverter<AlertMetric>))]
public enum AlertMetric
{
    Cpu,
    Memory,
    Disk
}

[JsonConverter(typeof(CamelCaseEnumJsonConverter<AlertEventKind>))]
public enum AlertEventKind
{
    Triggered,
    Recovered
}

public sealed record AlertRule
{
    public AlertMetric Metric { get; init; }
    public double Threshold { get; init; }
    public double RecoveryThreshold { get; init; }
    public int ConsecutiveSamples { get; init; }
    public double CooldownSeconds { get; init; }
    public double MaximumSampleAgeSeconds { get; init; }

    public AlertRule(
        AlertMetric metric,
        double threshold = 90,
        double? recoveryThreshold = null,
        int consecutiveSamples = 3,
        double cooldownSeconds = 300,
        double maximumSampleAgeSeconds = 10)
    {
        Metric = metric;
        Threshold = threshold;
        RecoveryThreshold = recoveryThreshold ?? Math.Max(0, threshold - 5);
        ConsecutiveSamples = consecutiveSamples;
        CooldownSeconds = cooldownSeconds;
        MaximumSampleAgeSeconds = maximumSampleAgeSeconds;
    }

    public bool IsValid =>
        double.IsFinite(Threshold)
        && Threshold is >= 0 and <= 100
        && double.IsFinite(RecoveryThreshold)
        && RecoveryThreshold >= 0
        && RecoveryThreshold <= Threshold
        && ConsecutiveSamples is >= 1 and <= 10_000
        && double.IsFinite(CooldownSeconds)
        && CooldownSeconds >= 0
        && double.IsFinite(MaximumSampleAgeSeconds)
        && MaximumSampleAgeSeconds > 0;

    public static List<AlertRule> FromConfig(AlertRulesConfig config)
    {
        var clean = config.Sanitize();
        if (!clean.Enabled)
        {
            return [];
        }

        var rules = new List<AlertRule>(3);
        if (clean.CpuEnabled)
        {
            rules.Add(new AlertRule(AlertMetric.Cpu, clean.CpuThreshold, null, clean.ConsecutiveSamples, clean.CooldownSeconds, clean.MaximumSampleAgeSeconds));
        }

        if (clean.MemoryEnabled)
        {
            rules.Add(new AlertRule(AlertMetric.Memory, clean.MemoryThreshold, null, clean.ConsecutiveSamples, clean.CooldownSeconds, clean.MaximumSampleAgeSeconds));
        }

        if (clean.DiskEnabled)
        {
            rules.Add(new AlertRule(AlertMetric.Disk, clean.DiskThreshold, null, clean.ConsecutiveSamples, clean.CooldownSeconds, clean.MaximumSampleAgeSeconds));
        }

        return rules;
    }
}

public sealed record AlertEvent(
    Guid HostId,
    AlertMetric Metric,
    AlertEventKind Kind,
    double Value,
    DateTimeOffset SampledAt);

/// <summary>
/// Pure state machine for threshold alerting with 5% recovery hysteresis, consecutive-sample debounce,
/// cross-session cooldown persistence, and stale/out-of-order/future sample defense.
/// 100% parity with macOS <c>AlertEvaluator</c>.
/// </summary>
public sealed class AlertEvaluator
{
    private readonly record struct StateKey(Guid HostId, AlertMetric Metric);

    private struct MetricState
    {
        public Guid? SessionId;
        public DateTimeOffset? LastSample;
        public DateTimeOffset? LastEvent;
        public int Above;
        public int Below;
        public bool Active;
    }

    private readonly object _lock = new();
    private readonly Dictionary<StateKey, MetricState> _states = [];
    private List<AlertRule> _rules;

    public List<AlertRule> Rules
    {
        get
        {
            lock (_lock)
            {
                return [.. _rules];
            }
        }
        set
        {
            lock (_lock)
            {
                _rules = value is not null ? [.. value] : [];
            }
        }
    }

    public AlertEvaluator(IEnumerable<AlertRule>? rules = null)
    {
        _rules = rules is not null
            ? [.. rules]
            : [new AlertRule(AlertMetric.Cpu), new AlertRule(AlertMetric.Memory)];
    }

    public IReadOnlyList<AlertEvent> Evaluate(BasicHistorySample sample, DateTimeOffset? now = null)
    {
        if (!sample.IsValid)
        {
            return [];
        }

        DateTimeOffset currentTime = now ?? DateTimeOffset.UtcNow;
        var events = new List<AlertEvent>();

        lock (_lock)
        {
            var rulesSnapshot = _rules;
            foreach (var rule in rulesSnapshot)
            {
                if (!rule.IsValid)
                {
                    continue;
                }

                var key = new StateKey(sample.HostId, rule.Metric);
                if (!_states.TryGetValue(key, out var state))
                {
                    state = new MetricState { SessionId = sample.SessionId };
                }

                if (state.SessionId != sample.SessionId)
                {
                    state = new MetricState
                    {
                        SessionId = sample.SessionId,
                        LastEvent = state.LastEvent
                    };
                }

                double age = (currentTime - sample.SampledAt).TotalSeconds;
                if (age < -5)
                {
                    // Rejected future input must not move LastSample forward and suppress legitimate samples.
                    state.Above = 0;
                    state.Below = 0;
                    _states[key] = state;
                    continue;
                }

                // Duplicate and late/out-of-order samples never extend a streak or repeat events.
                if (state.LastSample.HasValue && sample.SampledAt <= state.LastSample.Value)
                {
                    continue;
                }

                double? value = rule.Metric switch
                {
                    AlertMetric.Cpu => sample.CpuPercent,
                    AlertMetric.Memory => sample.MemoryPercent,
                    AlertMetric.Disk => sample.VolumePercent,
                    _ => null
                };

                bool continuous = !state.LastSample.HasValue
                    || (sample.SampledAt - state.LastSample.Value).TotalSeconds <= rule.MaximumSampleAgeSeconds;
                if (!continuous)
                {
                    state.Above = 0;
                    state.Below = 0;
                }

                state.LastSample = sample.SampledAt;

                if (age < -5 || age > rule.MaximumSampleAgeSeconds || !value.HasValue)
                {
                    state.Above = 0;
                    state.Below = 0;
                    _states[key] = state;
                    continue;
                }

                double metricValue = value.Value;
                if (!state.Active)
                {
                    state.Above = metricValue >= rule.Threshold
                        ? Math.Min(rule.ConsecutiveSamples, state.Above + 1)
                        : 0;

                    if (state.Above >= rule.ConsecutiveSamples)
                    {
                        bool cooled = !state.LastEvent.HasValue
                            || (currentTime - state.LastEvent.Value).TotalSeconds >= rule.CooldownSeconds;
                        if (cooled)
                        {
                            events.Add(new AlertEvent(sample.HostId, rule.Metric, AlertEventKind.Triggered, metricValue, sample.SampledAt));
                            state.LastEvent = currentTime;
                            state.Active = true;
                            state.Above = 0;
                        }
                    }
                }
                else
                {
                    state.Below = metricValue <= rule.RecoveryThreshold
                        ? Math.Min(rule.ConsecutiveSamples, state.Below + 1)
                        : 0;

                    if (state.Below >= rule.ConsecutiveSamples)
                    {
                        events.Add(new AlertEvent(sample.HostId, rule.Metric, AlertEventKind.Recovered, metricValue, sample.SampledAt));
                        state.Active = false;
                        state.Below = 0;
                        state.Above = 0;
                    }
                }

                _states[key] = state;
            }
        }

        return events;
    }

    public void Disconnect(Guid hostId)
    {
        lock (_lock)
        {
            foreach (var key in _states.Keys.Where(k => k.HostId == hostId).ToList())
            {
                var existing = _states[key];
                _states[key] = new MetricState
                {
                    SessionId = null,
                    LastEvent = existing.LastEvent
                };
            }
        }
    }
}
