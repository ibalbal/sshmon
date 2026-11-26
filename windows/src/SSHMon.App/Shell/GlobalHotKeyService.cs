using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;

namespace SSHMon.App.Shell;

/// <summary>
/// Registers system-wide Win32 hotkeys (default Ctrl+Alt+M for toggling desktop residency)
/// backed by a dedicated message-only Win32 window (<c>HWND_MESSAGE</c>) so closing or recreating
/// <see cref="Window"/> instances never tears down the hotkey registration.
/// </summary>
public sealed class GlobalHotKeyService : IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    private static readonly IntPtr HWND_MESSAGE = new(-3);

    public const uint MOD_ALT = 0x0001;
    public const uint MOD_CONTROL = 0x0002;
    public const uint MOD_SHIFT = 0x0004;
    public const uint MOD_NOREPEAT = 0x4000;
    public const uint VK_M = 0x4D;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    private readonly int _hotkeyId = 0x534D; // "SM"
    private HwndSource? _source;
    private IntPtr _hwnd;
    private bool _registered;
    private bool _disposed;

    public bool IsRegistered => _registered;

    public event Action? Triggered;

    /// <summary>
    /// Creates a dedicated <c>HWND_MESSAGE</c> sink and registers the global hotkey.
    /// </summary>
    public bool Register(uint modifiers = MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, uint vk = VK_M)
    {
        if (_disposed) return false;

        Detach();

        var parameters = new HwndSourceParameters("SSHMonHotKeySink")
        {
            ParentWindow = HWND_MESSAGE,
            Width = 0,
            Height = 0,
            WindowStyle = 0
        };

        _source = new HwndSource(parameters);
        _hwnd = _source.Handle;
        if (_hwnd == IntPtr.Zero)
        {
            AppLog.Error("Failed to create HWND_MESSAGE sink for global hotkey.");
            Detach();
            return false;
        }

        _source.AddHook(WndProc);
        _registered = RegisterHotKey(_hwnd, _hotkeyId, modifiers, vk);
        if (_registered)
        {
            AppLog.Info($"Global hotkey registered (id=0x{_hotkeyId:X}, modifiers=0x{modifiers:X}, vk=0x{vk:X}).");
        }
        else
        {
            int error = Marshal.GetLastWin32Error();
            AppLog.Error($"RegisterHotKey failed (id=0x{_hotkeyId:X}, modifiers=0x{modifiers:X}, vk=0x{vk:X}, win32Error={error}).");
            Detach();
        }

        return _registered;
    }

    /// <summary>
    /// Backward-compatible wrapper that registers via the service's own <c>HWND_MESSAGE</c> sink
    /// (independent of <paramref name="hostWindow"/> lifetime).
    /// </summary>
    public bool AttachAndRegister(Window? hostWindow = null, uint modifiers = MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, uint vk = VK_M) =>
        Register(modifiers, vk);

    public void SetEnabled(bool enabled)
    {
        if (enabled)
            _ = Register();
        else
            Detach();
    }

    public void SetEnabled(Window? hostWindow, bool enabled) => SetEnabled(enabled);

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_HOTKEY && wParam == new IntPtr(_hotkeyId))
        {
            try
            {
                Triggered?.Invoke();
            }
            catch (Exception ex)
            {
                AppLog.Error("GlobalHotKeyService.Triggered handler failed", ex);
            }
            handled = true;
        }
        return IntPtr.Zero;
    }

    public void Detach()
    {
        if (_registered && _hwnd != IntPtr.Zero)
        {
            if (!UnregisterHotKey(_hwnd, _hotkeyId))
            {
                int error = Marshal.GetLastWin32Error();
                AppLog.Error($"UnregisterHotKey failed (id=0x{_hotkeyId:X}, win32Error={error}).");
            }
            _registered = false;
        }

        if (_source is not null)
        {
            _source.RemoveHook(WndProc);
            _source.Dispose();
            _source = null;
        }

        _hwnd = IntPtr.Zero;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Detach();
    }
}
