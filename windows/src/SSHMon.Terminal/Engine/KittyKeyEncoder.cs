using System.Text;

namespace SSHMon.Terminal.Engine;

public enum TerminalSpecialKey
{
    Enter,
    Tab,
    Backspace,
    Escape,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    Insert,
    Delete,
    PageUp,
    PageDown,
    F1,
    F2,
    F3,
    F4,
    F5,
    F6,
    F7,
    F8,
    F9,
    F10,
    F11,
    F12
}

[Flags]
public enum TerminalKeyModifiers
{
    None = 0,
    Shift = 1,
    Alt = 2,
    Control = 4
}

/// <summary>
/// Encodes keyboard input into VT100/xterm and Kitty Keyboard Protocol (CSI u) byte sequences,
/// including Shift+Enter for modern AI CLIs (Claude Code / Codex / OpenCode / Gemini).
/// </summary>
public static class KittyKeyEncoder
{
    public static byte[] EncodeSpecialKey(
        TerminalSpecialKey key,
        TerminalKeyModifiers modifiers,
        bool applicationCursorKeys,
        KittyKeyboardFlags kittyFlags)
    {
        bool kittyDisambiguate = (kittyFlags & KittyKeyboardFlags.DisambiguateEscapeCodes) != 0;
        int modParam = ComputeXtermModifierParam(modifiers);

        switch (key)
        {
            case TerminalSpecialKey.Enter:
                if (modifiers == TerminalKeyModifiers.Shift)
                {
                    // Kitty CSI u encoding (`\x1b[13;2u`) works across Claude Code, Codex, OpenCode & modern TUIs;
                    // fallback to ESC+CR (`\x1b\r`) when Kitty mode is inactive for broad AI CLI compatibility.
                    return Encoding.ASCII.GetBytes(kittyDisambiguate ? "\x1b[13;2u" : "\x1b\r");
                }
                if (modifiers == TerminalKeyModifiers.Alt)
                {
                    return Encoding.ASCII.GetBytes("\x1b\r");
                }
                if (modifiers == TerminalKeyModifiers.Control && kittyDisambiguate)
                {
                    return Encoding.ASCII.GetBytes("\x1b[13;5u");
                }
                return "\r"u8.ToArray();

            case TerminalSpecialKey.Tab:
                if (modifiers == TerminalKeyModifiers.Shift)
                {
                    return Encoding.ASCII.GetBytes("\x1b[Z");
                }
                if (modifiers != TerminalKeyModifiers.None && kittyDisambiguate)
                {
                    return Encoding.ASCII.GetBytes($"\x1b[9;{modParam}u");
                }
                return "\t"u8.ToArray();

            case TerminalSpecialKey.Backspace:
                if (modifiers == TerminalKeyModifiers.Alt)
                {
                    return new byte[] { 0x1B, 0x7F };
                }
                if (modifiers == TerminalKeyModifiers.Control)
                {
                    return kittyDisambiguate
                        ? Encoding.ASCII.GetBytes("\x1b[127;5u")
                        : new byte[] { 0x08 };
                }
                return new byte[] { 0x7F };

            case TerminalSpecialKey.Escape:
                if (kittyDisambiguate)
                {
                    return modifiers == TerminalKeyModifiers.None
                        ? Encoding.ASCII.GetBytes("\x1b[27u")
                        : Encoding.ASCII.GetBytes($"\x1b[27;{modParam}u");
                }
                return (modifiers & TerminalKeyModifiers.Alt) != 0
                    ? new byte[] { 0x1B, 0x1B }
                    : new byte[] { 0x1B };

            case TerminalSpecialKey.Up:
                return EncodeArrow('A', modifiers, applicationCursorKeys);
            case TerminalSpecialKey.Down:
                return EncodeArrow('B', modifiers, applicationCursorKeys);
            case TerminalSpecialKey.Right:
                return EncodeArrow('C', modifiers, applicationCursorKeys);
            case TerminalSpecialKey.Left:
                return EncodeArrow('D', modifiers, applicationCursorKeys);

            case TerminalSpecialKey.Home:
                return EncodeHomeEnd('H', modifiers, applicationCursorKeys);
            case TerminalSpecialKey.End:
                return EncodeHomeEnd('F', modifiers, applicationCursorKeys);

            case TerminalSpecialKey.Insert:
                return EncodeTildeKey(2, modifiers);
            case TerminalSpecialKey.Delete:
                return EncodeTildeKey(3, modifiers);
            case TerminalSpecialKey.PageUp:
                return EncodeTildeKey(5, modifiers);
            case TerminalSpecialKey.PageDown:
                return EncodeTildeKey(6, modifiers);

            case TerminalSpecialKey.F1:
                return EncodeSs3Function('P', modifiers);
            case TerminalSpecialKey.F2:
                return EncodeSs3Function('Q', modifiers);
            case TerminalSpecialKey.F3:
                return EncodeSs3Function('R', modifiers);
            case TerminalSpecialKey.F4:
                return EncodeSs3Function('S', modifiers);
            case TerminalSpecialKey.F5:
                return EncodeTildeKey(15, modifiers);
            case TerminalSpecialKey.F6:
                return EncodeTildeKey(17, modifiers);
            case TerminalSpecialKey.F7:
                return EncodeTildeKey(18, modifiers);
            case TerminalSpecialKey.F8:
                return EncodeTildeKey(19, modifiers);
            case TerminalSpecialKey.F9:
                return EncodeTildeKey(20, modifiers);
            case TerminalSpecialKey.F10:
                return EncodeTildeKey(21, modifiers);
            case TerminalSpecialKey.F11:
                return EncodeTildeKey(23, modifiers);
            case TerminalSpecialKey.F12:
                return EncodeTildeKey(24, modifiers);

            default:
                return Array.Empty<byte>();
        }
    }

    public static byte[] EncodeControlChar(char upperAsciiLetter, TerminalKeyModifiers modifiers, KittyKeyboardFlags kittyFlags)
    {
        char upper = char.ToUpperInvariant(upperAsciiLetter);
        bool kittyDisambiguate = (kittyFlags & KittyKeyboardFlags.DisambiguateEscapeCodes) != 0;

        if (kittyDisambiguate && ((modifiers & TerminalKeyModifiers.Shift) != 0 || upper is 'I' or 'M' or '['))
        {
            int modParam = ComputeXtermModifierParam(modifiers);
            int codePoint = upper == '[' ? '[' : char.ToLowerInvariant(upper);
            return Encoding.ASCII.GetBytes($"\x1b[{codePoint};{modParam}u");
        }

        byte ctrlByte = upper switch
        {
            >= 'A' and <= 'Z' => (byte)(upper - 'A' + 1),
            '[' => 0x1B,
            '\\' => 0x1C,
            ']' => 0x1D,
            '^' or '6' => 0x1E,
            '_' or '-' or '/' => 0x1F,
            ' ' or '2' or '@' => 0x00,
            _ => 0xFF
        };

        if (ctrlByte == 0xFF)
        {
            return Array.Empty<byte>();
        }

        if ((modifiers & TerminalKeyModifiers.Alt) != 0)
        {
            return new byte[] { 0x1B, ctrlByte };
        }

        return new[] { ctrlByte };
    }

    public static byte[] EncodeBracketedPaste(string rawText, bool bracketedPasteEnabled)
    {
        if (string.IsNullOrEmpty(rawText))
        {
            return Array.Empty<byte>();
        }

        // Normalize CRLF/LF -> CR for interactive TTY line discipline
        string normalized = rawText.Replace("\r\n", "\r", StringComparison.Ordinal)
                                   .Replace('\n', '\r');

        // Strip embedded 7-bit and C1 8-bit bracketed paste markers to a fixed point
        // so nested payloads (e.g. "\x1b[20\x1b[201~1~") cannot reconstruct a breakout sequence.
        while (true)
        {
            string next = normalized
                .Replace("\x1b[201~", string.Empty, StringComparison.Ordinal)
                .Replace("\x1b[200~", string.Empty, StringComparison.Ordinal)
                .Replace("\u009B201~", string.Empty, StringComparison.Ordinal)
                .Replace("\u009B200~", string.Empty, StringComparison.Ordinal);

            if (next.Length == normalized.Length)
            {
                break;
            }
            normalized = next;
        }

        if (!bracketedPasteEnabled)
        {
            return Encoding.UTF8.GetBytes(normalized);
        }

        return Encoding.UTF8.GetBytes($"\x1b[200~{normalized}\x1b[201~");
    }

    public static byte[] EncodeSgrMouse(int buttonCode, int colOneBased, int rowOneBased, bool isRelease)
    {
        char suffix = isRelease ? 'm' : 'M';
        return Encoding.ASCII.GetBytes($"\x1b[<{buttonCode};{colOneBased};{rowOneBased}{suffix}");
    }

    /// <summary>
    /// Encodes legacy X10 / VT200 mouse events (`CSI M Cb Cx Cy`) for apps that do not enable SGR 1006 mode.
    /// </summary>
    public static byte[] EncodeX10Mouse(int buttonCode, int colOneBased, int rowOneBased, bool isRelease)
    {
        byte cb = (byte)(32 + Math.Clamp(isRelease ? 3 : buttonCode, 0, 223));
        byte cx = (byte)(32 + Math.Clamp(colOneBased, 1, 223));
        byte cy = (byte)(32 + Math.Clamp(rowOneBased, 1, 223));
        return new byte[] { 0x1B, (byte)'[', (byte)'M', cb, cx, cy };
    }

    private static int ComputeXtermModifierParam(TerminalKeyModifiers modifiers)
    {
        int m = 1;
        if ((modifiers & TerminalKeyModifiers.Shift) != 0) m += 1;
        if ((modifiers & TerminalKeyModifiers.Alt) != 0) m += 2;
        if ((modifiers & TerminalKeyModifiers.Control) != 0) m += 4;
        return m;
    }

    private static byte[] EncodeArrow(char finalChar, TerminalKeyModifiers modifiers, bool appCursor)
    {
        if (modifiers == TerminalKeyModifiers.None)
        {
            return Encoding.ASCII.GetBytes(appCursor ? $"\x1bO{finalChar}" : $"\x1b[{finalChar}");
        }
        int modParam = ComputeXtermModifierParam(modifiers);
        return Encoding.ASCII.GetBytes($"\x1b[1;{modParam}{finalChar}");
    }

    private static byte[] EncodeHomeEnd(char finalChar, TerminalKeyModifiers modifiers, bool appCursor)
    {
        if (modifiers == TerminalKeyModifiers.None)
        {
            return Encoding.ASCII.GetBytes(appCursor ? $"\x1bO{finalChar}" : $"\x1b[{finalChar}");
        }
        int modParam = ComputeXtermModifierParam(modifiers);
        return Encoding.ASCII.GetBytes($"\x1b[1;{modParam}{finalChar}");
    }

    private static byte[] EncodeTildeKey(int code, TerminalKeyModifiers modifiers)
    {
        if (modifiers == TerminalKeyModifiers.None)
        {
            return Encoding.ASCII.GetBytes($"\x1b[{code}~");
        }
        int modParam = ComputeXtermModifierParam(modifiers);
        return Encoding.ASCII.GetBytes($"\x1b[{code};{modParam}~");
    }

    private static byte[] EncodeSs3Function(char finalChar, TerminalKeyModifiers modifiers)
    {
        if (modifiers == TerminalKeyModifiers.None)
        {
            return Encoding.ASCII.GetBytes($"\x1bO{finalChar}");
        }
        int modParam = ComputeXtermModifierParam(modifiers);
        return Encoding.ASCII.GetBytes($"\x1b[1;{modParam}{finalChar}");
    }
}
