using SSHMon.Terminal.Engine;
using Xunit;

namespace SSHMon.Tests.Terminal;

public sealed class TerminalBufferTests
{
    [Fact]
    public void ScrollbackRing_CapsAtConfiguredLimitAndPreservesOrder()
    {
        var buffer = new TerminalBuffer(columns: 40, rows: 5, maxScrollback: 100);
        var parser = new VtParser(buffer);

        for (int i = 0; i < 130; i++)
        {
            parser.Feed($"Line-{i:D3}\r\n");
        }

        Assert.Equal(100, buffer.ScrollbackCount);
        Assert.Equal(105, buffer.TotalLines);

        // Newest screen rows contain Line-126..Line-129 + empty cursor row
        Assert.Equal("Line-129", buffer.GetScreenLine(3).ToPlainText());
        // Oldest retained scrollback line should be Line-026
        Assert.Equal("Line-026", buffer.GetAbsoluteLine(0).ToPlainText());
    }

    [Fact]
    public void DirtyRowTracking_MarksOnlyModifiedRows()
    {
        var buffer = new TerminalBuffer(40, 6);
        var parser = new VtParser(buffer);
        bool[] dirty = new bool[6];

        // Consume initial full dirty
        Assert.True(buffer.ConsumeDirtyRows(dirty, out bool allDirty));
        Assert.True(allDirty);

        // No changes => clean
        Assert.False(buffer.ConsumeDirtyRows(dirty, out allDirty));
        Assert.False(allDirty);

        // Modify only row 2
        parser.Feed("\x1b[3;1HHello");
        Assert.True(buffer.ConsumeDirtyRows(dirty, out allDirty));
        Assert.False(allDirty);
        Assert.False(dirty[0]);
        Assert.False(dirty[1]);
        Assert.True(dirty[2]);
        Assert.False(dirty[3]);
    }

    [Fact]
    public void Selection_SupportsChar_Word_Line_AndSoftWrapJoining()
    {
        var buffer = new TerminalBuffer(12, 5);
        var parser = new VtParser(buffer);

        // Soft-wrap a 16-char token across row 0 and row 1, then newline to row 2
        parser.Feed("abcdefghijkl1234\r\nfoo bar_baz");

        // Line selection on row 0 joins soft-wrapped row 1 without inserting '\n'
        var lineSel = buffer.SelectLineAt(0);
        Assert.Equal("abcdefghijkl1234", buffer.ExtractText(lineSel));

        // Word selection on "bar_baz" in row 2
        var wordSel = buffer.SelectWordAt(2, 6);
        Assert.Equal("bar_baz", buffer.ExtractText(wordSel));

        // Character selection across columns in row 2
        var charSel = new TerminalSelection(new TerminalPoint(2, 0), new TerminalPoint(2, 6));
        Assert.Equal("foo bar", buffer.ExtractText(charSel));
    }

    [Fact]
    public void SearchEngine_FindsMatchesAcrossScrollbackAndActiveScreen_WithWideChars()
    {
        var buffer = new TerminalBuffer(40, 4, maxScrollback: 100);
        var parser = new VtParser(buffer);
        var search = new TerminalSearchEngine();

        parser.Feed("alpha first match\r\n");
        parser.Feed("beta 中文 match here\r\n");
        parser.Feed("gamma line\r\n");
        parser.Feed("delta line\r\n");
        parser.Feed("epsilon MATCH last");

        var matches = search.Search(buffer, "match", caseSensitive: false);
        Assert.Equal(3, matches.Count);

        // Row 0: "alpha first match" -> col 12
        Assert.Equal(0, matches[0].AbsoluteRow);
        Assert.Equal(12, matches[0].StartColumn);
        Assert.Equal(5, matches[0].Length);

        // Row 1: "beta "(5) + "中"(2) + "文"(2) + " "(1) = col 10
        Assert.Equal(1, matches[1].AbsoluteRow);
        Assert.Equal(10, matches[1].StartColumn);

        // Current defaults to most recent match (index 2)
        Assert.Equal(2, search.CurrentIndex);
        Assert.Equal(matches[0], search.NextMatch());
        Assert.Equal(matches[2], search.PreviousMatch());
    }

    [Fact]
    public void WideCharAtLastColumn_WrapsCleanlyWithoutSplitting()
    {
        var buffer = new TerminalBuffer(5, 3);
        var parser = new VtParser(buffer);

        // Columns 0..3 = "abcd", col 4 cannot fit 2-cell '中' -> wraps '中' to row 1 col 0
        parser.Feed("abcd中x");

        Assert.Equal("abcd", buffer.GetScreenLine(0).ToPlainText());
        Assert.True(buffer.GetScreenLine(0).IsWrapped);
        Assert.Equal("中x", buffer.GetScreenLine(1).ToPlainText());
        Assert.Equal(2, buffer.GetScreenLine(1)[0].Width);
        Assert.True(buffer.GetScreenLine(1)[1].IsWideContinuation);
        Assert.Equal('x', buffer.GetScreenLine(1)[2].CodePoint);
    }

    [Fact]
    public void Resize_PreservesContentViaScrollbackOnVerticalShrinkAndGrow()
    {
        var buffer = new TerminalBuffer(40, 5, maxScrollback: 100);
        var parser = new VtParser(buffer);

        parser.Feed("L0\r\nL1\r\nL2\r\nL3\r\nL4");
        buffer.Resize(40, 3);

        Assert.Equal(2, buffer.ScrollbackCount);
        Assert.Equal("L0", buffer.GetAbsoluteLine(0).ToPlainText());
        Assert.Equal("L4", buffer.GetScreenLine(2).ToPlainText());

        // Growing back pulls L0 & L1 out of scrollback
        buffer.Resize(40, 5);
        Assert.Equal(0, buffer.ScrollbackCount);
        Assert.Equal("L0", buffer.GetScreenLine(0).ToPlainText());
        Assert.Equal("L4", buffer.GetScreenLine(4).ToPlainText());
    }

    [Fact]
    public void EraseInDisplay3_ClearsScrollbackOnly_AndPreservesActiveScreen()
    {
        var buffer = new TerminalBuffer(40, 3, maxScrollback: 100);
        var parser = new VtParser(buffer);

        parser.Feed("Old0\r\nOld1\r\nActive0\r\nActive1\r\nActive2");
        Assert.Equal(2, buffer.ScrollbackCount);

        // CSI 3 J clears scrollback ONLY, leaving visible active screen intact
        parser.Feed("\x1b[3J");

        Assert.Equal(0, buffer.ScrollbackCount);
        Assert.Equal("Active0", buffer.GetScreenLine(0).ToPlainText());
        Assert.Equal("Active1", buffer.GetScreenLine(1).ToPlainText());
        Assert.Equal("Active2", buffer.GetScreenLine(2).ToPlainText());
    }

    [Fact]
    public void ResizeInAlternateScreen_PreservesAdjustedNormalCursorAndSavedCursor()
    {
        var buffer = new TerminalBuffer(40, 5, maxScrollback: 100);
        var parser = new VtParser(buffer);

        parser.Feed("L0\r\nL1\r\nL2\r\nL3\r\nL4");
        Assert.Equal(4, buffer.CursorY);

        // Enter alt screen (saves normal cursor at row 4) and shrink viewport to 3 rows
        parser.Feed("\x1b[?1049hAltTop");
        Assert.True(buffer.IsAlternateScreen);

        buffer.Resize(40, 3);
        Assert.Equal(0, buffer.CursorY);

        // Exit alt screen: L0 & L1 moved to scrollback, so L4 is now at row 2 and cursor restores to row 2
        parser.Feed("\x1b[?1049l");
        Assert.False(buffer.IsAlternateScreen);
        Assert.Equal(2, buffer.ScrollbackCount);
        Assert.Equal("L4", buffer.GetScreenLine(2).ToPlainText());
        Assert.Equal(2, buffer.CursorY);
    }

    [Fact]
    public void TerminalLine_InsertCellsOnWideCharContinuation_DoesNotOrphanContinuation()
    {
        var line = new TerminalLine(6);
        var attrs = TerminalCellAttributes.Default;

        // Place wide '中' at col 0..1 and 'a' at col 2
        line.SetCell(0, new TerminalCell
        {
            CodePoint = '中',
            Attributes = attrs.WithFlag(TerminalCellFlags.WideChar, true),
            Width = 2
        });
        line.SetCell(2, new TerminalCell
        {
            CodePoint = 'a',
            Attributes = attrs,
            Width = 1
        });

        // Insert 1 cell at col 1 (the trailing continuation half of '中')
        line.InsertCells(1, 1, attrs);

        // Leading half (col 0) and shifted copy (col 2) must be blank — no orphaned WideCharContinuation!
        Assert.False(line[0].IsWideContinuation);
        Assert.Equal(' ', line[0].CodePoint);
        Assert.False(line[1].IsWideContinuation);
        Assert.Equal(' ', line[1].CodePoint);
        Assert.False(line[2].IsWideContinuation);
        Assert.Equal(' ', line[2].CodePoint);
        Assert.Equal('a', line[3].CodePoint);
    }
}
