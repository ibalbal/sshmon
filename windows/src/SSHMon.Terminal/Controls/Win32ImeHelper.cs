using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;

namespace SSHMon.Terminal.Controls;

/// <summary>
/// Positions the native Windows IMM32 IME composition &amp; candidate window precisely at the
/// terminal cursor cell so Chinese/Japanese/Korean input follows the active prompt smoothly.
/// </summary>
internal static class Win32ImeHelper
{
    private const uint CFS_POINT = 0x0002;
    private const uint CFS_CANDIDATEPOS = 0x0040;
    private const uint CFS_EXCLUDE = 0x0080;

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

    public static void UpdateCursorPosition(Visual element, Point localCursorTopLeftDip, double cellHeightDip)
    {
        try
        {
            if (PresentationSource.FromVisual(element) is not HwndSource source || source.Handle == IntPtr.Zero)
            {
                return;
            }

            Point rootDip = element.TransformToAncestor(source.RootVisual).Transform(localCursorTopLeftDip);
            var dpi = VisualTreeHelper.GetDpi(element);
            int px = (int)Math.Round(rootDip.X * dpi.DpiScaleX);
            int py = (int)Math.Round(rootDip.Y * dpi.DpiScaleY);
            int lineHeightPx = Math.Max(12, (int)Math.Round(cellHeightDip * dpi.DpiScaleY));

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

                var candForm = new CANDIDATEFORM
                {
                    dwIndex = 0,
                    dwStyle = CFS_EXCLUDE,
                    ptCurrentPos = new POINT { X = px, Y = py + lineHeightPx },
                    rcArea = new RECT
                    {
                        Left = px,
                        Top = py,
                        Right = px + 2,
                        Bottom = py + lineHeightPx
                    }
                };
                ImmSetCandidateWindow(himc, ref candForm);

                var candPos = new CANDIDATEFORM
                {
                    dwIndex = 0,
                    dwStyle = CFS_CANDIDATEPOS,
                    ptCurrentPos = new POINT { X = px, Y = py + lineHeightPx }
                };
                ImmSetCandidateWindow(himc, ref candPos);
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
}
