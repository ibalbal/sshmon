using System;
using System.Net.NetworkInformation;
using Microsoft.Win32;

namespace SSHMon.App.Shell;

/// <summary>
/// Watches Windows suspend/resume (SystemEvents.PowerModeChanged) and network interface/availability changes.
/// </summary>
public sealed class PowerAndNetworkWatcher : IDisposable
{
    private bool _disposed;
    private bool _started;

    public event Action? SystemSuspending;
    public event Action? SystemResumed;
    public event Action<bool>? NetworkAvailabilityChanged;
    public event Action? NetworkRouteChanged;

    public void Start()
    {
        if (_started) return;
        _started = true;
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
        NetworkChange.NetworkAvailabilityChanged += OnNetworkAvailabilityChanged;
        NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
    }

    private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
    {
        switch (e.Mode)
        {
            case PowerModes.Suspend:
                SystemSuspending?.Invoke();
                break;
            case PowerModes.Resume:
                SystemResumed?.Invoke();
                break;
        }
    }

    private void OnNetworkAvailabilityChanged(object? sender, NetworkAvailabilityEventArgs e)
    {
        NetworkAvailabilityChanged?.Invoke(e.IsAvailable);
    }

    private void OnNetworkAddressChanged(object? sender, EventArgs e)
    {
        NetworkRouteChanged?.Invoke();
    }

    public void Dispose()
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
    }
}
