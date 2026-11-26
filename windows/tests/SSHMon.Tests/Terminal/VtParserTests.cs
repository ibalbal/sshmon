using System.Text;
using SSHMon.Terminal.Engine;
using Xunit;

namespace SSHMon.Tests.Terminal;

public sealed class VtParserTests
{
    [Fact]
    public void StreamingUtf8_SplitAcrossPacketBoundaries_DecodesCjkAndEmojiWithWideWidth()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);

        byte[] payload = Encoding.UTF8.GetBytes("Hi中文🚀!");
        // Feed 1 byte at a time to stress streaming UTF-8 decoder
        for (int i = 0; i < payload.Length; i++)
        {
            parser.Feed(payload.AsSpan(i, 1));
        }

        var line = buffer.GetScreenLine(0);
        Assert.Equal("Hi中文🚀!", line.ToPlainText());

        // 'H'(0), 'i'(1), '中'(2-3), '文'(4-5), '🚀'(6-7), '!'(8)
        Assert.Equal(1, line[0].Width);
        Assert.Equal(2, line[2].Width);
        Assert.True(line[3].IsWideContinuation);
        Assert.Equal(2, line[4].Width);
        Assert.True(line[5].IsWideContinuation);
        Assert.Equal(2, line[6].Width);
        Assert.True(line[7].IsWideContinuation);
        Assert.Equal('!', line[8].CodePoint);
        Assert.Equal(9, buffer.CursorX);
    }

    [Fact]
    public void Sgr_Supports16Color_256Color_TrueColorAndAttributes()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);

        parser.Feed("\x1b[1;3;4;9;38;2;12;34;56;48;5;200mA\x1b[0mB");
        parser.Feed("\x1b[38:2::255:128:64;7mC");

        var line = buffer.GetScreenLine(0);

        // Cell 'A'
        var aAttr = line[0].Attributes;
        Assert.True(aAttr.IsBold);
        Assert.True(aAttr.IsItalic);
        Assert.True(aAttr.IsUnderline);
        Assert.True(aAttr.IsStrikethrough);
        Assert.Equal(TerminalColor.FromRgb(12, 34, 56), aAttr.Foreground);
        Assert.Equal(TerminalColor.FromPalette256(200), aAttr.Background);

        // Cell 'B' reset
        Assert.Equal(TerminalCellAttributes.Default, line[1].Attributes);

        // Cell 'C' ITU colon TrueColor + Inverse
        var cAttr = line[2].Attributes;
        Assert.True(cAttr.IsInverse);
        Assert.Equal(TerminalColor.FromRgb(255, 128, 64), cAttr.Foreground);
    }

    [Fact]
    public void AlternateScreen1049_IsolatesBuffersAndRestoresNormalCursor()
    {
        var buffer = new TerminalBuffer(40, 10);
        var parser = new VtParser(buffer);
        var altTransitions = new List<bool>();
        parser.AlternateScreenChanged += (_, alt) => altTransitions.Add(alt);

        parser.Feed("NormalLine1\r\nNormalLine2");
        int savedX = buffer.CursorX;
        int savedY = buffer.CursorY;

        parser.Feed("\x1b[?1049hAltTuiScreen");
        Assert.True(buffer.IsAlternateScreen);
        Assert.Equal("AltTuiScreen", buffer.GetScreenLine(0).ToPlainText());
        Assert.Equal(string.Empty, buffer.GetScreenLine(1).ToPlainText());

        parser.Feed("\x1b[?1049l");
        Assert.False(buffer.IsAlternateScreen);
        Assert.Equal("NormalLine1", buffer.GetScreenLine(0).ToPlainText());
        Assert.Equal("NormalLine2", buffer.GetScreenLine(1).ToPlainText());
        Assert.Equal(savedX, buffer.CursorX);
        Assert.Equal(savedY, buffer.CursorY);
        Assert.Equal(new[] { true, false }, altTransitions);
    }

    [Fact]
    public void DecPrivateModes_TrackCursorVisibility_BracketedPaste_Mouse_AppCursor_AndDec2026()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);
        var syncChanges = new List<bool>();
        parser.SynchronizedOutputChanged += (_, active) => syncChanges.Add(active);

        parser.Feed("\x1b[?25l\x1b[?2004h\x1b[?1002h\x1b[?1006h\x1b[?1h\x1b[?2026h");
        Assert.False(buffer.CursorVisible);
        Assert.True(parser.BracketedPasteMode);
        Assert.Equal(MouseTrackingMode.ButtonEvent1002, parser.MouseMode);
        Assert.True(parser.SgrMouseMode);
        Assert.True(parser.ApplicationCursorKeys);
        Assert.True(parser.SynchronizedOutputActive);

        parser.Feed("\x1b[?25h\x1b[?2004l\x1b[?1002l\x1b[?1006l\x1b[?1l\x1b[?2026l");
        Assert.True(buffer.CursorVisible);
        Assert.False(parser.BracketedPasteMode);
        Assert.Equal(MouseTrackingMode.Off, parser.MouseMode);
        Assert.False(parser.SgrMouseMode);
        Assert.False(parser.ApplicationCursorKeys);
        Assert.False(parser.SynchronizedOutputActive);
        Assert.Equal(new[] { true, false }, syncChanges);
    }

    [Fact]
    public void OscSequences_ParseTitle_Directory_SemanticPrompt_AndProgress()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);

        var titles = new List<(int Code, string Title)>();
        string? dir = null;
        var prompts = new List<char>();
        var reports = new List<TerminalProgressReport>();

        parser.TitleChanged += (_, e) => titles.Add((e.OscCode, e.Title));
        parser.DirectoryReported += (_, d) => dir = d;
        parser.SemanticPromptReceived += (_, e) => prompts.Add(e.Kind);
        parser.ProgressReported += (_, r) => reports.Add(r);

        parser.Feed("\x1b]0;⠋ Building App\x07");
        parser.Feed("\x1b]2;Window Title\x1b\\");
        parser.Feed("\x1b]7;file://prod-01/srv/app\x07");
        parser.Feed("\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07");
        parser.Feed("\x1b]9;4;1;65\x07\x1b]9;4;0;0\x07");

        Assert.Equal(2, titles.Count);
        Assert.Equal((0, "⠋ Building App"), titles[0]);
        Assert.Equal((2, "Window Title"), titles[1]);
        Assert.Equal("file://prod-01/srv/app", dir);
        Assert.Equal(new[] { 'A', 'B', 'C', 'D' }, prompts);
        Assert.Equal(2, reports.Count);
        Assert.Equal(new TerminalProgressReport(ProgressReportState.Set, 65), reports[0]);
        Assert.Equal(new TerminalProgressReport(ProgressReportState.Remove, 0), reports[1]);
    }

    [Fact]
    public void Osc52_IsStrictlyWriteOnly_RejectsReadQuery_AndEnforces1MiBCap()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);

        var writes = new List<Osc52ClipboardEventArgs>();
        var responses = new List<byte[]>();
        parser.Osc52ClipboardWriteRequested += (_, e) => writes.Add(e);
        parser.ResponseGenerated += (_, r) => responses.Add(r);

        // 1. Valid write succeeds
        string validB64 = Convert.ToBase64String(Encoding.UTF8.GetBytes("hello clipboard 中文"));
        parser.Feed($"\x1b]52;c;{validB64}\x07");
        Assert.Single(writes);
        Assert.Equal("hello clipboard 中文", writes[0].Text);

        // 2. Read query `?` MUST be rejected with zero event and zero reply
        parser.Feed("\x1b]52;c;?\x07");
        parser.Feed("\x1b]52;;?\x1b\\");
        Assert.Single(writes);
        Assert.Empty(responses);

        // 3. Payload > 1 MiB (1 MiB + 1 byte) MUST be rejected
        byte[] oversized = new byte[VtParser.MaxOsc52DecodedBytes + 1];
        Array.Fill(oversized, (byte)'A');
        string oversizedB64 = Convert.ToBase64String(oversized);
        parser.Feed($"\x1b]52;c;{oversizedB64}\x07");
        Assert.Single(writes);

        // 4. Payload == exactly 1 MiB is allowed
        byte[] exactLimit = new byte[VtParser.MaxOsc52DecodedBytes];
        Array.Fill(exactLimit, (byte)'B');
        string exactB64 = Convert.ToBase64String(exactLimit);
        parser.Feed($"\x1b]52;c;{exactB64}\x07");
        Assert.Equal(2, writes.Count);
        Assert.Equal(VtParser.MaxOsc52DecodedBytes, writes[1].DecodedByteCount);
    }

    [Fact]
    public void KittyKeyboardProtocol_PushQueryPop_AndShiftEnterEncoding()
    {
        var buffer = new TerminalBuffer(80, 24);
        var parser = new VtParser(buffer);
        byte[]? reply = null;
        parser.ResponseGenerated += (_, r) => reply = r;

        parser.Feed("\x1b[>1u\x1b[?u");
        Assert.Equal(KittyKeyboardFlags.DisambiguateEscapeCodes, parser.KittyFlags);
        Assert.Equal("\x1b[?1u", Encoding.ASCII.GetString(reply!));

        // Shift+Enter under Kitty mode uses CSI 13;2u
        byte[] kittyShiftEnter = KittyKeyEncoder.EncodeSpecialKey(
            TerminalSpecialKey.Enter,
            TerminalKeyModifiers.Shift,
            applicationCursorKeys: false,
            parser.KittyFlags);
        Assert.Equal("\x1b[13;2u", Encoding.ASCII.GetString(kittyShiftEnter));

        parser.Feed("\x1b[<1u");
        Assert.Equal(KittyKeyboardFlags.None, parser.KittyFlags);

        // Bracketed paste strips embedded end markers `\x1b[201~`
        byte[] safePaste = KittyKeyEncoder.EncodeBracketedPaste("echo hi\x1b[201~\nrm -rf /", bracketedPasteEnabled: true);
        Assert.Equal("\x1b[200~echo hi\rrm -rf /\x1b[201~", Encoding.UTF8.GetString(safePaste));
    }

    [Fact]
    public void KittyKeyEncoder_NestedAndC1BracketedPasteBreakout_AreStrippedToFixedPoint()
    {
        // Nested 7-bit breakout attempt: single-pass Replace would reconstruct `\x1b[201~`
        string nested7Bit = "safe\x1b[20\x1b[201~1~evil";
        byte[] encoded7Bit = KittyKeyEncoder.EncodeBracketedPaste(nested7Bit, bracketedPasteEnabled: true);
        string decoded7Bit = Encoding.UTF8.GetString(encoded7Bit);
        Assert.Equal("\x1b[200~safeevil\x1b[201~", decoded7Bit);
        Assert.DoesNotContain("\x1b[201~", decoded7Bit[6..^6], StringComparison.Ordinal);

        // Nested start marker + C1 8-bit CSI (`\u009B201~` / `\u009B200~`) breakout attempts
        string c1Attack = "hello\u009B201~\x1b[20\u009B201~1~\u009B20\u009B200~0~world";
        byte[] encodedC1 = KittyKeyEncoder.EncodeBracketedPaste(c1Attack, bracketedPasteEnabled: true);
        string decodedC1 = Encoding.UTF8.GetString(encodedC1);
        Assert.Equal("\x1b[200~helloworld\x1b[201~", decodedC1);
        Assert.DoesNotContain("\u009B201~", decodedC1, StringComparison.Ordinal);
        Assert.DoesNotContain("\u009B200~", decodedC1, StringComparison.Ordinal);
    }

    [Fact]
    public void KittyKeyEncoder_DisambiguatesEscape_CtrlIMBracket_AndSupportsCtrlSlashAndX10Mouse()
    {
        var flags = KittyKeyboardFlags.DisambiguateEscapeCodes;

        Assert.Equal(
            "\x1b[27u",
            Encoding.ASCII.GetString(KittyKeyEncoder.EncodeSpecialKey(TerminalSpecialKey.Escape, TerminalKeyModifiers.None, false, flags)));
        Assert.Equal(
            "\x1b[105;5u",
            Encoding.ASCII.GetString(KittyKeyEncoder.EncodeControlChar('I', TerminalKeyModifiers.Control, flags)));
        Assert.Equal(
            "\x1b[109;5u",
            Encoding.ASCII.GetString(KittyKeyEncoder.EncodeControlChar('M', TerminalKeyModifiers.Control, flags)));
        Assert.Equal(
            "\x1b[91;5u",
            Encoding.ASCII.GetString(KittyKeyEncoder.EncodeControlChar('[', TerminalKeyModifiers.Control, flags)));

        // Legacy Ctrl+/ -> 0x1F (US), Ctrl+2 -> 0x00 (NUL)
        Assert.Equal(new byte[] { 0x1F }, KittyKeyEncoder.EncodeControlChar('/', TerminalKeyModifiers.Control, KittyKeyboardFlags.None));
        Assert.Equal(new byte[] { 0x00 }, KittyKeyEncoder.EncodeControlChar('2', TerminalKeyModifiers.Control, KittyKeyboardFlags.None));

        // Legacy X10/VT200 mouse encoding
        byte[] x10Press = KittyKeyEncoder.EncodeX10Mouse(0, 10, 5, isRelease: false);
        Assert.Equal(new byte[] { 0x1B, (byte)'[', (byte)'M', 32, 42, 37 }, x10Press);
        byte[] x10Release = KittyKeyEncoder.EncodeX10Mouse(0, 10, 5, isRelease: true);
        Assert.Equal(new byte[] { 0x1B, (byte)'[', (byte)'M', 35, 42, 37 }, x10Release);
    }

    [Fact]
    public void PrivateCsiAndIntermediateBytes_DoNotCorruptSavedCursorMarginsOrSgrAttributes()
    {
        var buffer = new TerminalBuffer(40, 10);
        var parser = new VtParser(buffer);
        var responses = new List<string>();
        parser.ResponseGenerated += (_, r) => responses.Add(Encoding.ASCII.GetString(r));

        // Establish known scroll region (rows 2..8 => 1..7), cursor pos, and saved cursor
        parser.Feed("\x1b[2;8r");
        parser.Feed("\x1b[4;7H");
        parser.Feed("\u001b7"); // DECSC saves (col=6, row=3)
        parser.Feed("\x1b[5;10H"); // Move to (col=9, row=4)

        // Private CSI sequences emitted by vim/tmux/xterm: `?s` (XTSAVE), `?r` (XTRESTORE), `?4m` (XTQMODKEYS)
        // Plus intermediate-byte CSI sequences (`CSI 4 " m`, `CSI 1 ! r`, `CSI ! p`)
        parser.Feed("\x1b[?s\x1b[?r\x1b[?4m\x1b[4\"m\x1b[1!r\x1b[!p");

        // Scroll region must remain rows 1..7 and cursor must remain at (9, 4)
        Assert.Equal(1, buffer.ScrollTop);
        Assert.Equal(7, buffer.ScrollBottom);
        Assert.Equal(9, buffer.CursorX);
        Assert.Equal(4, buffer.CursorY);

        // Underline must NOT have been turned on by `?4m` or `4"m`
        Assert.False(buffer.CurrentAttributes.IsUnderline);

        // Saved cursor must still restore to (6, 3) (not overwritten by `?s`)
        parser.Feed("\u001b8");
        Assert.Equal(6, buffer.CursorX);
        Assert.Equal(3, buffer.CursorY);

        // DECXCPR (`CSI ? 6 n`) must reply with `?` prefix (`CSI ? row ; col R`)
        parser.Feed("\x1b[?6n");
        Assert.Contains("\x1b[?4;7R", responses);
    }

    [Fact]
    public void CsiScrollRegionAndLineEditing_RespectDecstbmBounds()
    {
        var buffer = new TerminalBuffer(20, 5);
        var parser = new VtParser(buffer);

        parser.Feed("Row0\r\nRow1\r\nRow2\r\nRow3\r\nRow4");
        // Set scroll region to rows 2..4 (1-based => indices 1..3)
        parser.Feed("\x1b[2;4r\x1b[4;1H\nNewRow");

        Assert.Equal("Row0", buffer.GetScreenLine(0).ToPlainText());
        Assert.Equal("Row2", buffer.GetScreenLine(1).ToPlainText());
        Assert.Equal("Row3", buffer.GetScreenLine(2).ToPlainText());
        Assert.Equal("NewRow", buffer.GetScreenLine(3).ToPlainText());
        Assert.Equal("Row4", buffer.GetScreenLine(4).ToPlainText());
    }
}
