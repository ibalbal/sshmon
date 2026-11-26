using System.Windows.Media;

namespace SSHMon.Terminal.State;

/// <summary>
/// Complete terminal color scheme containing 16 ANSI colors, foreground/background,
/// cursor color, and selection highlight color.
/// </summary>
public sealed class TerminalTheme
{
    public string Id { get; }
    public string Name { get; }
    public string ShortName { get; }
    public bool IsDark { get; }
    public uint ForegroundRgb { get; }
    public uint BackgroundRgb { get; }
    public uint CursorRgb { get; }
    public uint SelectionRgb { get; }
    public double SelectionOpacity { get; }
    public uint[] AnsiPalette { get; }

    public TerminalTheme(
        string id,
        string name,
        string shortName,
        bool isDark,
        uint foregroundRgb,
        uint backgroundRgb,
        uint cursorRgb,
        uint selectionRgb,
        double selectionOpacity,
        uint[] ansiPalette)
    {
        if (ansiPalette.Length != 16)
        {
            throw new ArgumentException("ANSI palette must contain exactly 16 colors.", nameof(ansiPalette));
        }

        Id = id;
        Name = name;
        ShortName = shortName;
        IsDark = isDark;
        ForegroundRgb = foregroundRgb;
        BackgroundRgb = backgroundRgb;
        CursorRgb = cursorRgb;
        SelectionRgb = selectionRgb;
        SelectionOpacity = Math.Clamp(selectionOpacity, 0.05, 1.0);
        AnsiPalette = ansiPalette;
    }

    public static Color ToMediaColor(uint rgb, byte alpha = 255)
        => Color.FromArgb(
            alpha,
            (byte)((rgb >> 16) & 0xFF),
            (byte)((rgb >> 8) & 0xFF),
            (byte)(rgb & 0xFF));

    public Color ForegroundColor => ToMediaColor(ForegroundRgb);
    public Color BackgroundColor => ToMediaColor(BackgroundRgb);
    public Color CursorColor => ToMediaColor(CursorRgb);
    public Color SelectionColor => ToMediaColor(SelectionRgb, (byte)Math.Round(SelectionOpacity * 255));
}

/// <summary>
/// Built-in calibrated terminal color themes aligned with macOS SSH Mon and Fluent 2 Graphite/Quartz palettes,
/// including an Adaptive theme that follows the app's light/dark appearance.
/// </summary>
public static class TerminalThemes
{
    public const string AdaptiveThemeId = "adaptive";

    public static TerminalTheme Adaptive { get; } = new(
        id: AdaptiveThemeId,
        name: "自适应 (跟随外观)",
        shortName: "自适应",
        isDark: true,
        foregroundRgb: 0xDEE6ED,
        backgroundRgb: 0x111417,
        cursorRgb: 0xA6D9BA,
        selectionRgb: 0x5985A6,
        selectionOpacity: 0.42,
        ansiPalette: new uint[]
        {
            0x59636D, 0xE99991, 0xA2C8AA, 0xDCC28D, 0x96B7DA, 0xBFA8D6, 0x91C7C5, 0xD9E0E8,
            0x8995A2, 0xF0A49B, 0xB5D8BC, 0xE9D4A4, 0xADCBE9, 0xD0BDE3, 0xA8DAD5, 0xF0F4F8
        });

    public static TerminalTheme SshMonGraphite { get; } = new(
        id: "sshmon_graphite",
        name: "SSH Mon Graphite",
        shortName: "Graphite",
        isDark: true,
        foregroundRgb: 0xDEE6ED,
        backgroundRgb: 0x111417,
        cursorRgb: 0xA6D9BA,
        selectionRgb: 0x5985A6,
        selectionOpacity: 0.42,
        ansiPalette: new uint[]
        {
            0x59636D, 0xE99991, 0xA2C8AA, 0xDCC28D, 0x96B7DA, 0xBFA8D6, 0x91C7C5, 0xD9E0E8,
            0x8995A2, 0xF0A49B, 0xB5D8BC, 0xE9D4A4, 0xADCBE9, 0xD0BDE3, 0xA8DAD5, 0xF0F4F8
        });

    public static TerminalTheme SshMonQuartzLight { get; } = new(
        id: "sshmon_quartz_light",
        name: "SSH Mon Quartz Light",
        shortName: "Quartz Light",
        isDark: false,
        foregroundRgb: 0x1C232B,
        backgroundRgb: 0xF8F9FB,
        cursorRgb: 0x0F6CBD,
        selectionRgb: 0x93C5FD,
        selectionOpacity: 0.45,
        ansiPalette: new uint[]
        {
            0x24292F, 0xCF222E, 0x116329, 0x9A6700, 0x0969DA, 0x8250DF, 0x1B7C83, 0x57606A,
            0x6E7781, 0xA40E26, 0x1A7F37, 0x7D4E00, 0x0550AE, 0x6639BA, 0x136068, 0x1C232B
        });

    public static TerminalTheme Powerlevel10kDark { get; } = new(
        id: "p10k_dark",
        name: "Powerlevel10k Dark",
        shortName: "p10k Dark",
        isDark: true,
        foregroundRgb: 0xE6EDF3,
        backgroundRgb: 0x13161B,
        cursorRgb: 0x58D68D,
        selectionRgb: 0x388BFD,
        selectionOpacity: 0.34,
        ansiPalette: new uint[]
        {
            0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xD0D7DE,
            0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xFFFFFF
        });

    public static TerminalTheme CatppuccinMocha { get; } = new(
        id: "catppuccin_mocha",
        name: "Catppuccin Mocha",
        shortName: "Mocha",
        isDark: true,
        foregroundRgb: 0xCDD6F4,
        backgroundRgb: 0x1E1E2E,
        cursorRgb: 0xF5E0DC,
        selectionRgb: 0x585B70,
        selectionOpacity: 0.48,
        ansiPalette: new uint[]
        {
            0x45475A, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xBAC2DE,
            0x585B70, 0xF38BA8, 0xA6E3A1, 0xF9E2AF, 0x89B4FA, 0xF5C2E7, 0x94E2D5, 0xA6ADC8
        });

    public static TerminalTheme TokyoNight { get; } = new(
        id: "tokyo_night",
        name: "Tokyo Night",
        shortName: "Tokyo Night",
        isDark: true,
        foregroundRgb: 0xC0CAF5,
        backgroundRgb: 0x1A1B26,
        cursorRgb: 0x7AA2F7,
        selectionRgb: 0x33467C,
        selectionOpacity: 0.55,
        ansiPalette: new uint[]
        {
            0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
            0x565F89, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5
        });

    public static TerminalTheme Dracula { get; } = new(
        id: "dracula",
        name: "Dracula",
        shortName: "Dracula",
        isDark: true,
        foregroundRgb: 0xF8F8F2,
        backgroundRgb: 0x21222C,
        cursorRgb: 0xFF79C6,
        selectionRgb: 0x44475A,
        selectionOpacity: 0.55,
        ansiPalette: new uint[]
        {
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF
        });

    public static TerminalTheme SolarizedDark { get; } = new(
        id: "solarized_dark",
        name: "Solarized Dark",
        shortName: "Solarized",
        isDark: true,
        foregroundRgb: 0x93A1A1,
        backgroundRgb: 0x002B36,
        cursorRgb: 0x2AA198,
        selectionRgb: 0x073642,
        selectionOpacity: 0.72,
        ansiPalette: new uint[]
        {
            0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x586E75, 0xCB4B16, 0x859900, 0xB58900, 0x268BD2, 0x6C71C4, 0x2AA198, 0xFDF6E3
        });

    public static TerminalTheme CatppuccinLatte { get; } = new(
        id: "catppuccin_latte",
        name: "Catppuccin Latte",
        shortName: "Latte",
        isDark: false,
        foregroundRgb: 0x4C4F69,
        backgroundRgb: 0xEFF1F5,
        cursorRgb: 0xDC8A78,
        selectionRgb: 0xACB0BE,
        selectionOpacity: 0.42,
        ansiPalette: new uint[]
        {
            0x5C5F77, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x6C6F85,
            0x7C7F93, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0x4C4F69
        });

    public static IReadOnlyList<TerminalTheme> All { get; } = new[]
    {
        Adaptive,
        SshMonGraphite,
        SshMonQuartzLight,
        Powerlevel10kDark,
        CatppuccinMocha,
        TokyoNight,
        Dracula,
        SolarizedDark,
        CatppuccinLatte
    };

    public static TerminalTheme GetById(string? id)
    {
        if (string.IsNullOrWhiteSpace(id))
        {
            return SshMonGraphite;
        }

        foreach (var theme in All)
        {
            if (theme.Id.Equals(id, StringComparison.OrdinalIgnoreCase) ||
                theme.Name.Equals(id, StringComparison.OrdinalIgnoreCase))
            {
                return theme;
            }
        }

        return SshMonGraphite;
    }

    /// <summary>
    /// Resolves a terminal theme by id, dynamically switching <see cref="Adaptive"/> between
    /// <see cref="SshMonGraphite"/> (dark) and <see cref="SshMonQuartzLight"/> (light) to match the app appearance.
    /// </summary>
    public static TerminalTheme Resolve(string? id, bool isAppDark)
    {
        if (string.IsNullOrWhiteSpace(id) ||
            id.Equals(AdaptiveThemeId, StringComparison.OrdinalIgnoreCase) ||
            id.Equals(Adaptive.Name, StringComparison.OrdinalIgnoreCase))
        {
            return isAppDark ? SshMonGraphite : SshMonQuartzLight;
        }

        return GetById(id);
    }
}
