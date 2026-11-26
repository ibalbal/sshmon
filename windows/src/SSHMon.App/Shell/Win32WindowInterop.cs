using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Drawing = System.Drawing;
using WinForms = System.Windows.Forms;

namespace SSHMon.App.Shell;

/// <summary>
/// Native Windows 11 DWM & Win32 window interop:
/// Mica/Acrylic backdrop, rounded corners, click-through (WS_EX_TRANSPARENT),
/// toolwindow exclusion from Alt+Tab, no-activate hover flyouts, foreground activation,
/// reduced-motion detection, and multi-monitor bounds clamping.
/// </summary>
public static class Win32WindowInterop
{
    private const int GWL_EXSTYLE = -20;
    private const int WS_EX_TRANSPARENT = 0x00000020;
    private const int WS_EX_TOOLWINDOW = 0x00000080;
    private const int WS_EX_APPWINDOW = 0x00040000;
    private const int WS_EX_NOACTIVATE = 0x08000000;

    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWA_SYSTEMBACKDROP_TYPE = 38;

    private const int DWMWCP_ROUND = 2;
    private const int DWMSBT_MAINWINDOW = 2;      // Mica
    private const int DWMSBT_TRANSIENTWINDOW = 3; // Acrylic

    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOZORDER = 0x0004;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_FRAMECHANGED = 0x0020;

    private const uint MONITOR_DEFAULTTONEAREST = 0x00000002;
    private const int MDT_EFFECTIVE_DPI = 0;
    private static readonly IntPtr HWND_TOPMOST = new(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

    [DllImport("shcore.dll")]
    private static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    public static void ApplyWindows11Chrome(Window window, bool darkMode, bool useAcrylic = false)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;

        int dark = darkMode ? 1 : 0;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));

        // Layered WPF windows (AllowsTransparency=True) manage their own alpha/corner clipping;
        // forcing DWM rounded corners or Mica/Acrylic backdrop causes black/clipped artifacts.
        if (window.AllowsTransparency)
        {
            return;
        }

        int corner = DWMWCP_ROUND;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref corner, sizeof(int));

        int backdrop = useAcrylic ? DWMSBT_TRANSIENTWINDOW : DWMSBT_MAINWINDOW;
        _ = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, ref backdrop, sizeof(int));
    }

    public static void SetClickThrough(Window window, bool enabled)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        if (enabled)
            exStyle |= WS_EX_TRANSPARENT;
        else
            exStyle &= ~WS_EX_TRANSPARENT;
        _ = SetWindowLong(hwnd, GWL_EXSTYLE, exStyle);
        _ = SetWindowPos(hwnd, IntPtr.Zero, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }

    public static void SetFloatingToolWindow(Window window, bool noActivate = false)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        exStyle |= WS_EX_TOOLWINDOW;
        exStyle &= ~WS_EX_APPWINDOW;
        if (noActivate)
            exStyle |= WS_EX_NOACTIVATE;
        else
            exStyle &= ~WS_EX_NOACTIVATE;
        _ = SetWindowLong(hwnd, GWL_EXSTYLE, exStyle);
        _ = SetWindowPos(hwnd, IntPtr.Zero, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }

    /// <summary>
    /// Brings a WPF window (such as <c>TrayCommandFlyoutWindow</c>) reliably to the foreground
    /// even when invoked from a WinForms tray icon or global hotkey.
    /// </summary>
    public static bool BringToForeground(Window window)
    {
        if (window is null) return false;
        var hwnd = new WindowInteropHelper(window).Handle;
        bool foregrounded = hwnd != IntPtr.Zero && SetForegroundWindow(hwnd);
        _ = window.Activate();
        return foregrounded;
    }

    /// <summary>
    /// Returns <see langword="true"/> when Windows animations / client-area motion are disabled.
    /// </summary>
    public static bool IsReducedMotionEnabled() => !SystemParameters.ClientAreaAnimation;

    /// <summary>
    /// Validates that <paramref name="window"/> sits on a currently connected monitor's working area
    /// and clamps its bounds onto the nearest visible <see cref="WinForms.Screen.WorkingArea"/> if it
    /// drifted off-screen after monitor disconnect or DPI changes.
    /// </summary>
    public static void EnsureWindowOnVisibleScreen(Window window)
    {
        if (window is null || window.WindowState == WindowState.Maximized) return;

        var screens = WinForms.Screen.AllScreens;
        if (screens.Length == 0) return;

        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd != IntPtr.Zero && GetWindowRect(hwnd, out var rect))
        {
            int width = Math.Max(1, rect.Right - rect.Left);
            int height = Math.Max(1, rect.Bottom - rect.Top);
            var winRect = new Drawing.Rectangle(rect.Left, rect.Top, width, height);

            if (IsReasonablyVisibleOnAnyScreen(winRect, screens))
            {
                return;
            }

            var targetScreen = WinForms.Screen.FromRectangle(winRect);
            var work = targetScreen.WorkingArea;
            if (work.Width <= 0 || work.Height <= 0) return;

            int clampedW = Math.Min(width, work.Width);
            int clampedH = Math.Min(height, work.Height);
            int maxX = Math.Max(work.Left, work.Right - clampedW);
            int maxY = Math.Max(work.Top, work.Bottom - clampedH);
            int clampedX = Math.Clamp(rect.Left, work.Left, maxX);
            int clampedY = Math.Clamp(rect.Top, work.Top, maxY);

            _ = SetWindowPos(hwnd, IntPtr.Zero, clampedX, clampedY, clampedW, clampedH, SWP_NOZORDER | SWP_NOACTIVATE);
            return;
        }

        // Pre-handle fallback using DIP coordinates
        if (!double.IsFinite(window.Left) || !double.IsFinite(window.Top)) return;

        double dipW = window.ActualWidth > 1 ? window.ActualWidth : (double.IsFinite(window.Width) && window.Width > 1 ? window.Width : 320);
        double dipH = window.ActualHeight > 1 ? window.ActualHeight : (double.IsFinite(window.Height) && window.Height > 1 ? window.Height : 200);

        var dpi = VisualTreeHelper.GetDpi(window);
        double scaleX = dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0;
        double scaleY = dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0;

        var approxRect = new Drawing.Rectangle(
            (int)Math.Round(window.Left * scaleX),
            (int)Math.Round(window.Top * scaleY),
            Math.Max(1, (int)Math.Round(dipW * scaleX)),
            Math.Max(1, (int)Math.Round(dipH * scaleY)));

        if (IsReasonablyVisibleOnAnyScreen(approxRect, screens))
        {
            return;
        }

        var nearestScreen = WinForms.Screen.FromRectangle(approxRect);
        var workArea = nearestScreen.WorkingArea;
        if (workArea.Width <= 0 || workArea.Height <= 0) return;

        double targetScale = GetDpiScaleForPhysicalPoint(workArea.Left + workArea.Width / 2, workArea.Top + workArea.Height / 2);
        double workLeftDip = workArea.Left / targetScale;
        double workTopDip = workArea.Top / targetScale;
        double workWidthDip = workArea.Width / targetScale;
        double workHeightDip = workArea.Height / targetScale;

        double clampedDipW = Math.Min(dipW, workWidthDip);
        double clampedDipH = Math.Min(dipH, workHeightDip);

        if (double.IsFinite(window.Width) && window.Width > workWidthDip)
        {
            window.Width = clampedDipW;
        }
        if (double.IsFinite(window.Height) && window.Height > workHeightDip)
        {
            window.Height = clampedDipH;
        }

        window.Left = Math.Clamp(window.Left, workLeftDip, Math.Max(workLeftDip, workLeftDip + workWidthDip - clampedDipW));
        window.Top = Math.Clamp(window.Top, workTopDip, Math.Max(workTopDip, workTopDip + workHeightDip - clampedDipH));
    }

    private static bool IsReasonablyVisibleOnAnyScreen(Drawing.Rectangle winRect, WinForms.Screen[] screens)
    {
        int minVisibleW = Math.Min(64, Math.Max(16, winRect.Width));
        int minVisibleH = Math.Min(32, Math.Max(16, winRect.Height));

        for (int i = 0; i < screens.Length; i++)
        {
            var work = screens[i].WorkingArea;
            var overlap = Drawing.Rectangle.Intersect(winRect, work);
            if (overlap.Width >= minVisibleW && overlap.Height >= minVisibleH && winRect.Top >= work.Top - 8)
            {
                return true;
            }
        }
        return false;
    }

    public static double GetDpiScaleForPhysicalPoint(int physX, int physY)
    {
        try
        {
            IntPtr hMonitor = MonitorFromPoint(new POINT { X = physX, Y = physY }, MONITOR_DEFAULTTONEAREST);
            if (hMonitor != IntPtr.Zero && GetDpiForMonitor(hMonitor, MDT_EFFECTIVE_DPI, out uint dpiX, out _) == 0 && dpiX >= 72)
            {
                return dpiX / 96.0;
            }
        }
        catch
        {
            // Fallback on older systems without Shcore.dll
        }
        return 1.0;
    }

    public static bool MoveTopmostWindowPhysical(Window window, int physX, int physY, int physWidth, int physHeight)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return false;
        return SetWindowPos(hwnd, HWND_TOPMOST, physX, physY, Math.Max(1, physWidth), Math.Max(1, physHeight), SWP_NOACTIVATE);
    }
}
