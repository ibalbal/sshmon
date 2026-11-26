using System.Windows;
using System.Windows.Media;

namespace SSHMon.Terminal.Controls;

public sealed record TerminalFontOption(string Id, string DisplayName);

/// <summary>
/// Resolves installed Windows monospace and 1-cell Nerd Font families and composes a
/// DirectWrite fallback chain for crisp Powerlevel10k PUA glyphs, CJK, and Emoji.
/// </summary>
public static class NativeTerminalFontResolver
{
    public const string AutoFontId = "auto";
    public const double DefaultFontSize = 13.0;
    public const double MinFontSize = 10.0;
    public const double MaxFontSize = 22.0;

    private static readonly string[] PreferredNerdFontMonoCandidates =
    {
        "CaskaydiaCove Nerd Font Mono",
        "MesloLGS NF",
        "MesloLGS Nerd Font Mono",
        "JetBrainsMono Nerd Font Mono",
        "Hack Nerd Font Mono",
        "FiraCode Nerd Font Mono",
        "Maple Mono NF",
        "Sarasa Term SC Nerd",
        "Symbols Nerd Font Mono"
    };

    private static readonly string[] PreferredSystemMonoCandidates =
    {
        "Cascadia Mono",
        "Cascadia Code",
        "Consolas",
        "Courier New"
    };

    private static readonly string[] CjkAndSymbolFallbacks =
    {
        "Microsoft YaHei UI",
        "Microsoft YaHei",
        "Yu Gothic UI",
        "Segoe UI Symbol",
        "Segoe UI Emoji"
    };

    private static HashSet<string>? _installedFamilies;

    private static HashSet<string> GetInstalledFamilies()
    {
        if (_installedFamilies is not null)
        {
            return _installedFamilies;
        }

        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            foreach (var family in Fonts.SystemFontFamilies)
            {
                if (!string.IsNullOrWhiteSpace(family.Source))
                {
                    set.Add(family.Source);
                }
                foreach (var name in family.FamilyNames.Values)
                {
                    if (!string.IsNullOrWhiteSpace(name))
                    {
                        set.Add(name);
                    }
                }
            }
        }
        catch
        {
            set.Add("Consolas");
        }

        _installedFamilies = set;
        return set;
    }

    public static IReadOnlyList<TerminalFontOption> GetAvailableFontOptions()
    {
        var installed = GetInstalledFamilies();
        var result = new List<TerminalFontOption>
        {
            new(AutoFontId, "自动适配（优先 Nerd Font / Cascadia Mono）")
        };

        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (string candidate in PreferredNerdFontMonoCandidates)
        {
            if (candidate != "Symbols Nerd Font Mono" && installed.Contains(candidate) && seen.Add(candidate))
            {
                result.Add(new TerminalFontOption(candidate, $"{candidate}（适配 p10k 图标）"));
            }
        }

        foreach (string sys in PreferredSystemMonoCandidates)
        {
            if (installed.Contains(sys) && seen.Add(sys))
            {
                result.Add(new TerminalFontOption(sys, sys));
            }
        }

        return result;
    }

    /// <summary>
    /// Resolves a WPF composite FontFamily that prioritizes the chosen monospace font,
    /// cascades through installed 1-cell Nerd Fonts (for Powerlevel10k/Oh-My-Zsh PUA glyphs),
    /// and falls back cleanly to CJK &amp; Emoji fonts.
    /// </summary>
    public static FontFamily ResolveFontFamily(string? requestedFamilyId = null)
    {
        var installed = GetInstalledFamilies();
        var chain = new List<string>(8);
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void AddIfInstalled(string name)
        {
            if (installed.Contains(name) && seen.Add(name))
            {
                chain.Add(name);
            }
        }

        bool hasExplicitInstalled = false;
        if (!string.IsNullOrWhiteSpace(requestedFamilyId) &&
            !requestedFamilyId.Equals(AutoFontId, StringComparison.OrdinalIgnoreCase))
        {
            string requested = requestedFamilyId.Trim();
            if (installed.Contains(requested) && seen.Add(requested))
            {
                chain.Add(requested);
                hasExplicitInstalled = true;
            }
        }

        if (!hasExplicitInstalled)
        {
            // Auto mode (or fallback when requested font isn't installed): prefer an installed 1-cell Nerd Font Mono, otherwise Cascadia Mono / Consolas
            string? firstNerd = PreferredNerdFontMonoCandidates.FirstOrDefault(
                c => c != "Symbols Nerd Font Mono" && installed.Contains(c));

            if (firstNerd is not null && seen.Add(firstNerd))
            {
                chain.Add(firstNerd);
            }
            else
            {
                foreach (string sys in PreferredSystemMonoCandidates)
                {
                    if (installed.Contains(sys) && seen.Add(sys))
                    {
                        chain.Add(sys);
                        break;
                    }
                }
            }
        }

        // Attach Nerd Font fallback cascade for Powerlevel10k / CLI PUA glyphs
        foreach (string nerd in PreferredNerdFontMonoCandidates)
        {
            AddIfInstalled(nerd);
        }

        foreach (string sys in PreferredSystemMonoCandidates)
        {
            AddIfInstalled(sys);
        }

        foreach (string cjk in CjkAndSymbolFallbacks)
        {
            AddIfInstalled(cjk);
        }

        if (chain.Count == 0)
        {
            chain.Add("Consolas");
        }

        return new FontFamily(string.Join(", ", chain));
    }

    /// <summary>
    /// Resolves a concrete DirectWrite <see cref="GlyphTypeface"/> from a composite fallback <see cref="FontFamily"/>
    /// by testing the primary family and each comma-separated entry in order.
    /// </summary>
    public static GlyphTypeface? TryResolveGlyphTypeface(FontFamily fontFamily, FontStyle style, FontWeight weight)
    {
        var direct = new Typeface(fontFamily, style, weight, FontStretches.Normal);
        if (direct.TryGetGlyphTypeface(out var glyphTypeface))
        {
            return glyphTypeface;
        }

        string? source = fontFamily.Source;
        if (string.IsNullOrWhiteSpace(source) || !source.Contains(','))
        {
            return null;
        }

        foreach (string entry in source.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            if (string.IsNullOrWhiteSpace(entry))
            {
                continue;
            }

            var candidate = new Typeface(new FontFamily(entry), style, weight, FontStretches.Normal);
            if (candidate.TryGetGlyphTypeface(out var fallbackGlyph))
            {
                return fallbackGlyph;
            }
        }

        return null;
    }

    public static double ClampFontSize(double size)
        => double.IsFinite(size) ? Math.Clamp(size, MinFontSize, MaxFontSize) : DefaultFontSize;
}
