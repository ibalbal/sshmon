using System;
using System.Net.NetworkInformation;
using System.Threading;
using Microsoft.Win32;

namespace SSHMon.App.Shell;

/// <summary>
/// Watches Windows suspend/resume (<see cref="SystemEvents.PowerModeChanged"/>) and
/// network interface/availability changes with 500ms thread-safe debouncing for rapid
/// interface/VPN/TUN bursts.
/// </summary>
public sealed class PowerAndNetworkWatcher : IDisposable
{
    private const int NetworkDebounceMs = 500;

    private readonly object _gate = new();
    private Timer? _routeDebounceTimer;
    private Timer? _availabilityDebounceTimer;
    private bool _pendingAvailability;
    private bool _hasPendingAvailability;
    private bool _disposed;
    private bool _started;

    public event Action? SystemSuspending;
    public event Action? SystemResumed;
    public event Action<bool>? NetworkAvailabilityChanged;
    public event Action? NetworkRouteChanged;

    public void Start()
    {
        lock (_gate)
        {
            if (_disposed || _started) return;
            _started = true;
            SystemEvents.PowerModeChanged += OnPowerModeChanged;
            NetworkChange.NetworkAvailabilityChanged += OnNetworkAvailabilityChanged;
            NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
        }
    }

    private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
    {
        lock (_gate)
        {
            if (_disposed) return;
        }

        switch (e.Mode)
        {
            case PowerModes.Suspend:
                SafeInvoke(SystemSuspending, nameof(SystemSuspending));
                break;
            case PowerModes.Resume:
                SafeInvoke(SystemResumed, nameof(SystemResumed));
                break;
        }
    }

    private void OnNetworkAvailabilityChanged(object? sender, NetworkAvailabilityEventArgs e)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _pendingAvailability = e.IsAvailable;
            _hasPendingAvailability = true;
            _availabilityDebounceTimer ??= new Timer(OnAvailabilityDebounceElapsed, null, Timeout.Infinite, Timeout.Infinite);
            _availabilityDebounceTimer.Change(NetworkDebounceMs, Timeout.Infinite);
        }
    }

    private void OnNetworkAddressChanged(object? sender, EventArgs e)
    {
        lock (_gate)
        {
            if (_disposed) return;
            _routeDebounceTimer ??= new Timer(OnRouteDebounceElapsed, null, Timeout.Infinite, Timeout.Infinite);
            _routeDebounceTimer.Change(NetworkDebounceMs, Timeout.Infinite);
        }
    }

    private void OnAvailabilityDebounceElapsed(object? state)
    {
        bool available;
        lock (_gate)
        {
            if (_disposed || !_hasPendingAvailability) return;
            available = _pendingAvailability;
            _hasPendingAvailability = false;
        }

        SafeInvoke(NetworkAvailabilityChanged, available, nameof(NetworkAvailabilityChanged));
    }

    private void OnRouteDebounceElapsed(object? state)
    {
        lock (_gate)
        {
            if (_disposed) return;
        }

        SafeInvoke(NetworkRouteChanged, nameof(NetworkRouteChanged));
    }

    private static void SafeInvoke(Action? handler, string eventName)
    {
        if (handler is null) return;
        try
        {
            handler();
        }
        catch (Exception ex)
        {
            AppLog.Error($"PowerAndNetworkWatcher.{eventName} handler failed", ex);
        }
    }

    private static void SafeInvoke<T>(Action<T>? handler, T arg, string eventName)
    {
        if (handler is null) return;
        try
        {
            handler(arg);
        }
        catch (Exception ex)
        {
            AppLog.Error($"PowerAndNetworkWatcher.{eventName} handler failed", ex);
        }
    }

    public void Dispose()
    {
        Timer? routeTimer;
        Timer? availabilityTimer;

        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;

            if (_started)
            {
                SystemEvents.PowerModeChanged -= OnPowerModeChanged;
                NetworkChange.NetworkAvailabilityChanged -= OnNetworkAvailabilityChanged;
                NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
                _started = false;
            }

            routeTimer = _routeDebounceTimer;
            _routeDebounceTimer = null;

            availabilityTimer = _availabilityDebounceTimer;
            _availabilityDebounceTimer = null;
            _hasPendingAvailability = false;
        }

        routeTimer?.Dispose();
        availabilityTimer?.Dispose();
    }
}
