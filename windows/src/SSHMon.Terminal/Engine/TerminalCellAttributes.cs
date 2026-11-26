using System.Text;

namespace SSHMon.Terminal.Engine;

[Flags]
public enum TerminalCellFlags : ushort
{
    None = 0,
    Bold = 1 << 0,
    Dim = 1 << 1,
    Italic = 1 << 2,
    Underline = 1 << 3,
    Blink = 1 << 4,
    Inverse = 1 << 5,
    Invisible = 1 << 6,
    Strikethrough = 1 << 7,
    WideChar = 1 << 8,
    WideCharContinuation = 1 << 9
}

/// <summary>
/// Visual attributes for a single terminal character cell.
/// </summary>
public readonly record struct TerminalCellAttributes(
    TerminalColor Foreground,
    TerminalColor Background,
    TerminalCellFlags Flags)
{
    public static TerminalCellAttributes Default => new(TerminalColor.Default, TerminalColor.Default, TerminalCellFlags.None);

    public bool IsBold => (Flags & TerminalCellFlags.Bold) != 0;
    public bool IsDim => (Flags & TerminalCellFlags.Dim) != 0;
    public bool IsItalic => (Flags & TerminalCellFlags.Italic) != 0;
    public bool IsUnderline => (Flags & TerminalCellFlags.Underline) != 0;
    public bool IsBlink => (Flags & TerminalCellFlags.Blink) != 0;
    public bool IsInverse => (Flags & TerminalCellFlags.Inverse) != 0;
    public bool IsInvisible => (Flags & TerminalCellFlags.Invisible) != 0;
    public bool IsStrikethrough => (Flags & TerminalCellFlags.Strikethrough) != 0;
    public bool IsWide => (Flags & TerminalCellFlags.WideChar) != 0;
    public bool IsWideContinuation => (Flags & TerminalCellFlags.WideCharContinuation) != 0;

    public TerminalCellAttributes WithFlag(TerminalCellFlags flag, bool enabled)
    {
        var next = enabled ? (Flags | flag) : (Flags & ~flag);
        return new TerminalCellAttributes(Foreground, Background, next);
    }

    public TerminalCellAttributes WithForeground(TerminalColor fg)
        => new(fg, Background, Flags);

    public TerminalCellAttributes WithBackground(TerminalColor bg)
        => new(Foreground, bg, Flags);

    /// <summary>
    /// Returns attributes stripped of cell-specific width markers (suitable for pen / erase fills).
    /// </summary>
    public TerminalCellAttributes WithoutWidthFlags()
        => new(Foreground, Background, Flags & ~(TerminalCellFlags.WideChar | TerminalCellFlags.WideCharContinuation));
}

/// <summary>
/// A single cell in the terminal grid.
/// </summary>
public struct TerminalCell
{
    public int CodePoint;
    public string? Grapheme;
    public TerminalCellAttributes Attributes;
    public byte Width;

    public static TerminalCell Empty => new()
    {
        CodePoint = ' ',
        Grapheme = null,
        Attributes = TerminalCellAttributes.Default,
        Width = 1
    };

    public static TerminalCell CreateBlank(TerminalCellAttributes pen) => new()
    {
        CodePoint = ' ',
        Grapheme = null,
        Attributes = pen.WithoutWidthFlags(),
        Width = 1
    };

    public static TerminalCell CreateContinuation(TerminalCellAttributes pen) => new()
    {
        CodePoint = 0,
        Grapheme = null,
        Attributes = pen.WithoutWidthFlags().WithFlag(TerminalCellFlags.WideCharContinuation, true),
        Width = 0
    };

    public readonly bool IsWideContinuation => Width == 0 || Attributes.IsWideContinuation;

    public readonly bool IsEmptySpace =>
        !IsWideContinuation &&
        Grapheme == null &&
        (CodePoint == 0 || CodePoint == ' ');

    public readonly void AppendTo(StringBuilder sb)
    {
        if (IsWideContinuation)
        {
            return;
        }

        if (Grapheme is not null)
        {
            sb.Append(Grapheme);
            return;
        }

        if (CodePoint == 0)
        {
            sb.Append(' ');
        }
        else if (CodePoint <= 0xFFFF)
        {
            sb.Append((char)CodePoint);
        }
        else if (Rune.TryCreate(CodePoint, out var rune))
        {
            sb.Append(rune.ToString());
        }
        else
        {
            sb.Append('\uFFFD');
        }
    }
}
