using System.Globalization;

namespace SSHMon.Terminal.Engine;

/// <summary>
/// Computes East Asian &amp; Emoji terminal column widths (0, 1, or 2 cells) for Unicode scalar values.
/// </summary>
public static class UnicodeWidth
{
    public static int GetDisplayWidth(int codePoint)
    {
        if (codePoint == 0)
        {
            return 0;
        }

        // Fast path for printable ASCII
        if (codePoint >= 0x20 && codePoint < 0x7F)
        {
            return 1;
        }

        // Control characters
        if (codePoint < 0x20 || (codePoint >= 0x7F && codePoint < 0xA0))
        {
            return 0;
        }

        // Zero-width joiner / variation selectors / soft hyphen / format controls
        if (codePoint == 0x00AD ||
            codePoint == 0x200B ||
            codePoint == 0x200C ||
            codePoint == 0x200D ||
            codePoint == 0x2060 ||
            codePoint == 0xFEFF ||
            (codePoint >= 0xFE00 && codePoint <= 0xFE0F) ||
            (codePoint >= 0xE0100 && codePoint <= 0xE01EF))
        {
            return 0;
        }

        // Combining diacritical marks & non-spacing marks
        if ((codePoint >= 0x0300 && codePoint <= 0x036F) ||
            (codePoint >= 0x1AB0 && codePoint <= 0x1AFF) ||
            (codePoint >= 0x1DC0 && codePoint <= 0x1DFF) ||
            (codePoint >= 0x20D0 && codePoint <= 0x20FF) ||
            (codePoint >= 0xFE20 && codePoint <= 0xFE2F))
        {
            return 0;
        }

        // Check Unicode category for other non-spacing / enclosing marks
        if (codePoint <= 0x10FFFF)
        {
            var cat = CharUnicodeInfo.GetUnicodeCategory(codePoint);
            if (cat == UnicodeCategory.NonSpacingMark ||
                cat == UnicodeCategory.EnclosingMark ||
                cat == UnicodeCategory.Format)
            {
                return 0;
            }
        }

        // East Asian Wide / Fullwidth & Emoji ranges
        if (IsWideCodePoint(codePoint))
        {
            return 2;
        }

        return 1;
    }

    public static bool IsCombiningMark(int codePoint)
        => codePoint >= 0x0300 && GetDisplayWidth(codePoint) == 0 && codePoint != 0x200B;

    private static bool IsWideCodePoint(int cp)
    {
        return cp >= 0x1100 && (
            // Hangul Jamo init consonants
            cp <= 0x115F ||
            cp == 0x2329 || cp == 0x232A ||
            // Watch / Hourglass / Misc Technical wide emoji
            (cp >= 0x231A && cp <= 0x231B) ||
            (cp >= 0x23E9 && cp <= 0x23EC) ||
            cp == 0x23F0 || cp == 0x23F3 ||
            (cp >= 0x25FD && cp <= 0x25FE) ||
            (cp >= 0x2614 && cp <= 0x2615) ||
            (cp >= 0x2648 && cp <= 0x2653) ||
            cp == 0x267F || cp == 0x2693 || cp == 0x26A1 ||
            (cp >= 0x26AA && cp <= 0x26AB) ||
            (cp >= 0x26BD && cp <= 0x26BE) ||
            (cp >= 0x26C4 && cp <= 0x26C5) ||
            cp == 0x26CE || cp == 0x26D4 || cp == 0x26EA ||
            (cp >= 0x26F2 && cp <= 0x26F3) ||
            cp == 0x26F5 || cp == 0x26FA || cp == 0x26FD ||
            cp == 0x2705 ||
            (cp >= 0x270A && cp <= 0x270B) ||
            cp == 0x2728 || cp == 0x274C || cp == 0x274E ||
            (cp >= 0x2753 && cp <= 0x2755) ||
            cp == 0x2757 ||
            (cp >= 0x2795 && cp <= 0x2797) ||
            cp == 0x27B0 || cp == 0x27BF ||
            (cp >= 0x2B1B && cp <= 0x2B1C) ||
            cp == 0x2B50 || cp == 0x2B55 ||
            // CJK Radicals, Kangxi, Symbols, Hiragana, Katakana, Bopomofo, Hangul Compat, Kanbun, CJK Ext A, CJK Unified
            (cp >= 0x2E80 && cp <= 0x303E) ||
            (cp >= 0x3041 && cp <= 0x33FF) ||
            (cp >= 0x3400 && cp <= 0x4DBF) ||
            (cp >= 0x4E00 && cp <= 0xA4CF) ||
            (cp >= 0xA960 && cp <= 0xA97C) ||
            (cp >= 0xAC00 && cp <= 0xD7A3) ||
            (cp >= 0xF900 && cp <= 0xFAFF) ||
            (cp >= 0xFE10 && cp <= 0xFE19) ||
            (cp >= 0xFE30 && cp <= 0xFE6F) ||
            (cp >= 0xFF01 && cp <= 0xFF60) ||
            (cp >= 0xFFE0 && cp <= 0xFFE6) ||
            // Supplementary Ideographic & Emoji planes
            (cp >= 0x16FE0 && cp <= 0x16FFF) ||
            (cp >= 0x17000 && cp <= 0x187F7) ||
            (cp >= 0x18800 && cp <= 0x18CD5) ||
            (cp >= 0x1B000 && cp <= 0x1B122) ||
            (cp >= 0x1B132 && cp <= 0x1B167) ||
            (cp >= 0x1F004 && cp <= 0x1F0CF) ||
            (cp >= 0x1F18E && cp <= 0x1F18E) ||
            (cp >= 0x1F191 && cp <= 0x1F19A) ||
            (cp >= 0x1F1E6 && cp <= 0x1F1FF) ||
            (cp >= 0x1F200 && cp <= 0x1F2FF) ||
            (cp >= 0x1F300 && cp <= 0x1F64F) ||
            (cp >= 0x1F680 && cp <= 0x1F6FF) ||
            (cp >= 0x1F900 && cp <= 0x1F9FF) ||
            (cp >= 0x1FA70 && cp <= 0x1FAFF) ||
            (cp >= 0x20000 && cp <= 0x2FFFD) ||
            (cp >= 0x30000 && cp <= 0x3FFFD));
    }
}
