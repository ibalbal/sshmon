using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;

namespace SSHMon.App.Shell;

/// <summary>
/// Registers system-wide Win32 hotkeys (default Ctrl+Alt+M for toggling desktop residency).
/// </summary>
public sealed class GlobalHotKeyService : IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    public const uint MOD_ALT = 0x0001;
    public const uint MOD_CONTROL = 0x0002;
    public const uint MOD_SHIFT = 0x0004;
    public const uint MOD_NOREPEAT = 0x4000;
    public const uint VK_M = 0x4D;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    private HwndSource? _source;
    private IntPtr _hwnd;
    private int _hotkeyId = 0x534D; // "SM"
    private bool _registered;

    public event Action? Triggered;

    public bool AttachAndRegister(Window hostWindow, uint modifiers = MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, uint vk = VK_M)
    {
        Detach();
        _hwnd = new WindowInteropHelper(hostWindow).EnsureHandle();
        _source = HwndSource.FromHwnd(_hwnd);
        _source?.AddHook(WndProc);
        _registered = RegisterHotKey(_hwnd, _hotkeyId, modifiers, vk);
        return _registered;
    }

    public void SetEnabled(Window hostWindow, bool enabled)
    {
        if (enabled)
            AttachAndRegister(hostWindow);
        else
            Detach();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_HOTKEY && wParam.ToInt32() == _hotkeyId)
        {
            Triggered?.Invoke();
            handled = true;
        }
        return IntPtr.Zero;
    }

    public void Detach()
    {
        if (_registered && _hwnd != IntPtr.Zero)
        {
            _ = UnregisterHotKey(_hwnd, _hotkeyId);
            _registered = false;
        }
        if (_source != null)
        {
            _source.RemoveHook(WndProc);
            _source = null;
        }
    }

    public void Dispose() => Detach();
}
