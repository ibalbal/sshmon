namespace SSHMon.Terminal.Engine;

public enum TerminalColorKind : byte
{
    Default = 0,
    Ansi16 = 1,
    Palette256 = 2,
    TrueColorRgb = 3
}

/// <summary>
/// Represents a terminal foreground or background color supporting Default, 16 ANSI,
/// 256-color xterm palette, and 24-bit TrueColor RGB.
/// </summary>
public readonly record struct TerminalColor
{
    public TerminalColorKind Kind { get; }
    public byte Index { get; }
    public byte R { get; }
    public byte G { get; }
    public byte B { get; }

    public static TerminalColor Default => default;

    private TerminalColor(TerminalColorKind kind, byte index, byte r, byte g, byte b)
    {
        Kind = kind;
        Index = index;
        R = r;
        G = g;
        B = b;
    }

    public static TerminalColor FromAnsi(byte index)
        => new(TerminalColorKind.Ansi16, (byte)(index & 0x0F), 0, 0, 0);

    public static TerminalColor FromPalette256(byte index)
        => index < 16
            ? FromAnsi(index)
            : new TerminalColor(TerminalColorKind.Palette256, index, 0, 0, 0);

    public static TerminalColor FromRgb(byte r, byte g, byte b)
        => new(TerminalColorKind.TrueColorRgb, 0, r, g, b);

    /// <summary>
    /// Resolves this color to a packed 0xRRGGBB integer using the provided 16-entry ANSI palette
    /// and default RGB fallback.
    /// </summary>
    public uint ResolveRgb(ReadOnlySpan<uint> ansi16Palette, uint defaultRgb, bool boldAsBright = false)
    {
        switch (Kind)
        {
            case TerminalColorKind.Default:
                return defaultRgb;

            case TerminalColorKind.Ansi16:
            {
                int idx = Index;
                if (boldAsBright && idx < 8)
                {
                    idx += 8;
                }
                return idx < ansi16Palette.Length ? ansi16Palette[idx] : defaultRgb;
            }

            case TerminalColorKind.Palette256:
                return ResolveXterm256(Index, ansi16Palette, defaultRgb);

            case TerminalColorKind.TrueColorRgb:
                return ((uint)R << 16) | ((uint)G << 8) | B;

            default:
                return defaultRgb;
        }
    }

    public static uint ResolveXterm256(byte index, ReadOnlySpan<uint> ansi16Palette, uint defaultRgb)
    {
        if (index < 16)
        {
            return index < ansi16Palette.Length ? ansi16Palette[index] : defaultRgb;
        }

        if (index < 232)
        {
            int cube = index - 16;
            int rIdx = cube / 36;
            int gIdx = (cube / 6) % 6;
            int bIdx = cube % 6;

            uint r = rIdx == 0 ? 0u : (uint)(55 + rIdx * 40);
            uint g = gIdx == 0 ? 0u : (uint)(55 + gIdx * 40);
            uint b = bIdx == 0 ? 0u : (uint)(55 + bIdx * 40);
            return (r << 16) | (g << 8) | b;
        }

        uint gray = (uint)(8 + (index - 232) * 10);
        return (gray << 16) | (gray << 8) | gray;
    }
}
