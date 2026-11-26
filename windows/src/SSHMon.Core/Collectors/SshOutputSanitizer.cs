using System.Text;
using System.Text.RegularExpressions;

namespace SSHMon.Core.Collectors;

/// <summary>
/// Strips ANSI escape sequences and control characters from untrusted remote SSH output.
/// Matches macOS <c>SSHOutputSanitizer</c>.
/// </summary>
public static partial class SshOutputSanitizer
{
    [GeneratedRegex("\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)|\x1B\\[[0-?]*[ -/]*[@-~]|\x1B[ -/]*[0-~]", RegexOptions.Compiled)]
    private static partial Regex AnsiEscapeRegex();

    public static string Clean(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        bool fastClean = true;
        foreach (char c in input)
        {
            if ((c < 0x20 && c != '\n' && c != '\t') || c == 0x7F || (c >= 0x80 && c <= 0x9F))
            {
                fastClean = false;
                break;
            }
        }

        if (fastClean)
        {
            return input;
        }

        string stripped = input.Contains('\x1B')
            ? AnsiEscapeRegex().Replace(input, string.Empty)
            : input;

        var sb = new StringBuilder(stripped.Length);
        Span<char> runeBuffer = stackalloc char[2];
        foreach (var rune in stripped.EnumerateRunes())
        {
            int v = rune.Value;
            if (v == '\n' || v == '\t' || !Rune.IsControl(rune))
            {
                int written = rune.EncodeToUtf16(runeBuffer);
                sb.Append(runeBuffer[..written]);
            }
        }

        return sb.ToString();
    }

    public static string CleanSingleLine(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        bool fastClean = true;
        foreach (char c in input)
        {
            if (c < 0x20 || c == 0x7F || (c >= 0x80 && c <= 0x9F))
            {
                fastClean = false;
                break;
            }
        }

        if (fastClean)
        {
            return input;
        }

        return Clean(input).Replace('\n', ' ').Replace('\t', ' ');
    }
}
