using System.Diagnostics;

namespace SSHMon.Core.Security;

/// <summary>
/// Prevents SSH handshake storms against jump hosts and bastions (OpenSSH MaxStartups / Fail2Ban)
/// when waking from sleep or reconnecting multiple servers simultaneously.
/// Defaults match macOS <c>SSHHandshakeLimiter</c>: global concurrency 3, per-scope concurrency 2, 250ms minimum spacing.
/// </summary>
public sealed class HandshakeLimiter
{
    public static HandshakeLimiter Shared { get; } = new();

    private readonly int _maxGlobal;
    private readonly int _maxPerScope;
    private readonly TimeSpan _minimumSpacing;
    private readonly object _lock = new();
    private readonly Dictionary<string, int> _activeByScope = new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> _lastStartTimestampByScope = new(StringComparer.Ordinal);
    private readonly List<Waiter> _waiters = [];
    private int _activeGlobal;

    private sealed class Waiter
    {
        public string Scope { get; }
        public TaskCompletionSource<bool> Tcs { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public Waiter(string scope) => Scope = scope;
    }

    public HandshakeLimiter(int maxGlobal = 3, int maxPerScope = 2, TimeSpan? minimumSpacing = null)
    {
        _maxGlobal = Math.Max(1, maxGlobal);
        _maxPerScope = Math.Max(1, maxPerScope);
        _minimumSpacing = minimumSpacing ?? TimeSpan.FromMilliseconds(250);
        if (_minimumSpacing < TimeSpan.Zero)
        {
            _minimumSpacing = TimeSpan.Zero;
        }
    }

    public async Task<IDisposable> AcquireAsync(string scope, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        string normalizedScope = string.IsNullOrEmpty(scope) ? "default" : scope;

        Waiter? waiter = null;
        lock (_lock)
        {
            if (CanEnterImmediatelyLocked(normalizedScope))
            {
                EnterLocked(normalizedScope);
            }
            else
            {
                waiter = new Waiter(normalizedScope);
                _waiters.Add(waiter);
            }
        }

        if (waiter is not null)
        {
            using var reg = cancellationToken.Register(() => CancelWaiter(waiter));
            bool acquired = await waiter.Tcs.Task.ConfigureAwait(false);
            if (!acquired)
            {
                cancellationToken.ThrowIfCancellationRequested();
                throw new OperationCanceledException(cancellationToken);
            }
        }

        if (cancellationToken.IsCancellationRequested)
        {
            Release(normalizedScope);
            cancellationToken.ThrowIfCancellationRequested();
        }

        TimeSpan spacingDelay = TimeSpan.Zero;
        lock (_lock)
        {
            if (_minimumSpacing > TimeSpan.Zero
                && _lastStartTimestampByScope.TryGetValue(normalizedScope, out long prevTicks))
            {
                TimeSpan elapsed = Stopwatch.GetElapsedTime(prevTicks);
                if (elapsed < _minimumSpacing)
                {
                    spacingDelay = _minimumSpacing - elapsed;
                }
            }
        }

        if (spacingDelay > TimeSpan.Zero)
        {
            try
            {
                await Task.Delay(spacingDelay, cancellationToken).ConfigureAwait(false);
            }
            catch
            {
                Release(normalizedScope);
                throw;
            }
        }

        lock (_lock)
        {
            _lastStartTimestampByScope[normalizedScope] = Stopwatch.GetTimestamp();
        }

        return new Lease(this, normalizedScope);
    }

    private bool CanEnterImmediatelyLocked(string scope) =>
        _waiters.Count == 0
        && _activeGlobal < _maxGlobal
        && _activeByScope.GetValueOrDefault(scope) < _maxPerScope;

    private void EnterLocked(string scope)
    {
        _activeGlobal++;
        _activeByScope[scope] = _activeByScope.GetValueOrDefault(scope) + 1;
    }

    private void CancelWaiter(Waiter waiter)
    {
        bool removed;
        lock (_lock)
        {
            removed = _waiters.Remove(waiter);
        }

        if (removed)
        {
            waiter.Tcs.TrySetResult(false);
        }
    }

    private void Release(string scope)
    {
        List<Waiter>? toWake = null;
        lock (_lock)
        {
            _activeGlobal = Math.Max(0, _activeGlobal - 1);
            if (_activeByScope.TryGetValue(scope, out int current))
            {
                if (current <= 1)
                {
                    _activeByScope.Remove(scope);
                }
                else
                {
                    _activeByScope[scope] = current - 1;
                }
            }

            int idx = 0;
            while (idx < _waiters.Count && _activeGlobal < _maxGlobal)
            {
                var candidate = _waiters[idx];
                if (_activeByScope.GetValueOrDefault(candidate.Scope) < _maxPerScope)
                {
                    _waiters.RemoveAt(idx);
                    EnterLocked(candidate.Scope);
                    toWake ??= [];
                    toWake.Add(candidate);
                }
                else
                {
                    idx++;
                }
            }
        }

        if (toWake is not null)
        {
            foreach (var waiter in toWake)
            {
                waiter.Tcs.TrySetResult(true);
            }
        }
    }

    private sealed class Lease : IDisposable
    {
        private readonly HandshakeLimiter _owner;
        private readonly string _scope;
        private int _disposed;

        public Lease(HandshakeLimiter owner, string scope)
        {
            _owner = owner;
            _scope = scope;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) == 0)
            {
                _owner.Release(_scope);
            }
        }
    }
}
