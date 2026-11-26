using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;

namespace SSHMon.Terminal.Controls;

/// <summary>
/// Positions the native Windows IMM32 IME composition &amp; candidate window precisely at the
/// terminal cursor cell so Chinese/Japanese/Korean input follows the active prompt smoothly,
/// and inspects Win32 keyboard layout mappings for AltGr printable characters.
/// </summary>
internal static class Win32ImeHelper
{
    private const uint CFS_POINT = 0x0002;
    private const uint CFS_EXCLUDE = 0x0080;
    private const uint MAPVK_VK_TO_VSC = 0;
    private const uint TOUNICODE_DO_NOT_CHANGE_KEYBOARD_STATE = 0x0004;

    private static IntPtr _lastHwnd;
    private static int _lastPx = int.MinValue;
    private static int _lastPy = int.MinValue;
    private static int _lastLineHeightPx = int.MinValue;
    private static int _lastCompWidthPx = int.MinValue;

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

    [StructLayout(LayoutKind.Sequential)]
    private struct COMPOSITIONFORM
    {
        public uint dwStyle;
        public POINT ptCurrentPos;
        public RECT rcArea;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CANDIDATEFORM
    {
        public uint dwIndex;
        public uint dwStyle;
        public POINT ptCurrentPos;
        public RECT rcArea;
    }

    [DllImport("imm32.dll")]
    private static extern IntPtr ImmGetContext(IntPtr hWnd);

    [DllImport("imm32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImmReleaseContext(IntPtr hWnd, IntPtr hIMC);

    [DllImport("imm32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImmSetCompositionWindow(IntPtr hIMC, ref COMPOSITIONFORM lpCompForm);

    [DllImport("imm32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ImmSetCandidateWindow(IntPtr hIMC, ref CANDIDATEFORM lpCandidate);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetKeyboardState([Out] byte[] lpKeyState);

    [DllImport("user32.dll")]
    private static extern uint MapVirtualKey(uint uCode, uint uMapType);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int ToUnicode(
        uint wVirtKey,
        uint wScanCode,
        byte[] lpKeyState,
        [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pwszBuff,
        int cchBuff,
        uint wFlags);

    public static void ResetCache()
    {
        _lastHwnd = IntPtr.Zero;
        _lastPx = int.MinValue;
        _lastPy = int.MinValue;
        _lastLineHeightPx = int.MinValue;
        _lastCompWidthPx = int.MinValue;
    }

    public static void UpdateCursorPosition(
        Visual element,
        Point localCursorTopLeftDip,
        double cellHeightDip,
        double compositionWidthDip = 2.0)
    {
        try
        {
            if (PresentationSource.FromVisual(element) is not HwndSource source || source.Handle == IntPtr.Zero)
            {
                return;
            }

            var compositionTarget = source.CompositionTarget;
            if (compositionTarget is null || source.RootVisual is null)
            {
                return;
            }

            Point rootDip = element.TransformToAncestor(source.RootVisual).Transform(localCursorTopLeftDip);
            Matrix toDevice = compositionTarget.TransformToDevice;
            Point deviceOrigin = toDevice.Transform(rootDip);
            Vector deviceSize = toDevice.Transform(new Vector(Math.Max(2.0, compositionWidthDip), cellHeightDip));

            int px = (int)Math.Round(deviceOrigin.X);
            int py = (int)Math.Round(deviceOrigin.Y);
            int lineHeightPx = Math.Max(12, (int)Math.Round(Math.Abs(deviceSize.Y)));
            int compWidthPx = Math.Max(2, (int)Math.Round(Math.Abs(deviceSize.X)));

            // Skip redundant IMM32 calls when geometry hasn't changed (stops 530ms cursor-blink candidate flicker!)
            if (source.Handle == _lastHwnd &&
                px == _lastPx &&
                py == _lastPy &&
                lineHeightPx == _lastLineHeightPx &&
                compWidthPx == _lastCompWidthPx)
            {
                return;
            }

            IntPtr himc = ImmGetContext(source.Handle);
            if (himc == IntPtr.Zero)
            {
                return;
            }

            try
            {
                var compForm = new COMPOSITIONFORM
                {
                    dwStyle = CFS_POINT,
                    ptCurrentPos = new POINT { X = px, Y = py }
                };
                ImmSetCompositionWindow(himc, ref compForm);

                // Single CFS_EXCLUDE call with rcArea spanning the full inline composition width and
                // ptCurrentPos positioned cleanly below the active line.
                var candForm = new CANDIDATEFORM
                {
                    dwIndex = 0,
                    dwStyle = CFS_EXCLUDE,
                    ptCurrentPos = new POINT { X = px, Y = py + lineHeightPx },
                    rcArea = new RECT
                    {
                        Left = px,
                        Top = py,
                        Right = px + compWidthPx,
                        Bottom = py + lineHeightPx
                    }
                };
                ImmSetCandidateWindow(himc, ref candForm);

                _lastHwnd = source.Handle;
                _lastPx = px;
                _lastPy = py;
                _lastLineHeightPx = lineHeightPx;
                _lastCompWidthPx = compWidthPx;
            }
            finally
            {
                ImmReleaseContext(source.Handle, himc);
            }
        }
        catch
        {
            // Never crash rendering if IMM32 is unavailable in headless/test contexts
        }
    }

    /// <summary>
    /// Detects whether the active Windows keyboard layout translates the given key (with current modifiers,
    /// such as AltGr = Control+Alt on international keyboards) into a printable character.
    /// </summary>
    public static bool ProducesPrintableCharacter(Key key)
    {
        try
        {
            int vk = KeyInterop.VirtualKeyFromKey(key);
            if (vk <= 0)
            {
                return false;
            }

            byte[] keyState = new byte[256];
            if (!GetKeyboardState(keyState))
            {
                return false;
            }

            uint scanCode = MapVirtualKey((uint)vk, MAPVK_VK_TO_VSC);
            var sb = new StringBuilder(8);
            int rc = ToUnicode((uint)vk, scanCode, keyState, sb, sb.Capacity, TOUNICODE_DO_NOT_CHANGE_KEYBOARD_STATE);
            if (rc > 0 && sb.Length > 0)
            {
                char ch = sb[0];
                return !char.IsControl(ch);
            }
        }
        catch
        {
        }

        return false;
    }
}
