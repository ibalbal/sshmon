namespace SSHMon.Terminal.Engine;

public readonly record struct TerminalSearchMatch(int AbsoluteRow, int StartColumn, int Length)
{
    public int EndColumnInclusive => StartColumn + Math.Max(1, Length) - 1;

    public bool Contains(int absoluteRow, int column)
        => absoluteRow == AbsoluteRow && column >= StartColumn && column < StartColumn + Length;
}

/// <summary>
/// Whole-buffer search engine across scrollback and active screen with next/previous match navigation.
/// </summary>
public sealed class TerminalSearchEngine
{
    private readonly List<TerminalSearchMatch> _matches = new();
    private int _currentIndex = -1;

    public string Query { get; private set; } = string.Empty;
    public bool CaseSensitive { get; private set; }
    public IReadOnlyList<TerminalSearchMatch> Matches => _matches;
    public int CurrentIndex => _currentIndex;
    public int MatchCount => _matches.Count;

    public TerminalSearchMatch? CurrentMatch =>
        _currentIndex >= 0 && _currentIndex < _matches.Count ? _matches[_currentIndex] : null;

    public IReadOnlyList<TerminalSearchMatch> Search(TerminalBuffer buffer, string query, bool caseSensitive = false)
    {
        _matches.Clear();
        _currentIndex = -1;
        Query = query ?? string.Empty;
        CaseSensitive = caseSensitive;

        if (string.IsNullOrEmpty(Query))
        {
            return _matches;
        }

        var comparison = caseSensitive ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;

        lock (buffer.SyncRoot)
        {
            int total = buffer.TotalLines;
            for (int absRow = 0; absRow < total; absRow++)
            {
                var line = buffer.GetAbsoluteLine(absRow);
                FindLineMatches(line, absRow, Query, comparison, _matches);
            }
        }

        if (_matches.Count > 0)
        {
            // Default to the most recent match (closest to bottom / current prompt)
            _currentIndex = _matches.Count - 1;
        }

        return _matches;
    }

    public TerminalSearchMatch? NextMatch()
    {
        if (_matches.Count == 0)
        {
            return null;
        }
        _currentIndex = (_currentIndex + 1) % _matches.Count;
        return _matches[_currentIndex];
    }

    public TerminalSearchMatch? PreviousMatch()
    {
        if (_matches.Count == 0)
        {
            return null;
        }
        _currentIndex = (_currentIndex - 1 + _matches.Count) % _matches.Count;
        return _matches[_currentIndex];
    }

    public void Clear()
    {
        _matches.Clear();
        _currentIndex = -1;
        Query = string.Empty;
    }

    private static void FindLineMatches(
        TerminalLine line,
        int absRow,
        string query,
        StringComparison comparison,
        List<TerminalSearchMatch> output)
    {
        // Map each char offset in plain text back to its terminal column index (handling wide chars properly)
        var textBuilder = new System.Text.StringBuilder(line.Columns);
        var charToCol = new List<int>(line.Columns);
        var cells = line.Cells;

        int end = cells.Length;
        while (end > 0 && cells[end - 1].IsEmptySpace)
        {
            end--;
        }

        for (int col = 0; col < end; col++)
        {
            if (cells[col].IsWideContinuation)
            {
                continue;
            }
            int before = textBuilder.Length;
            cells[col].AppendTo(textBuilder);
            int added = textBuilder.Length - before;
            for (int k = 0; k < added; k++)
            {
                charToCol.Add(col);
            }
        }

        if (textBuilder.Length == 0)
        {
            return;
        }

        string text = textBuilder.ToString();
        int searchFrom = 0;
        while (searchFrom < text.Length)
        {
            int idx = text.IndexOf(query, searchFrom, comparison);
            if (idx < 0)
            {
                break;
            }

            int startCol = charToCol[idx];
            int lastCharIdx = Math.Min(idx + query.Length - 1, charToCol.Count - 1);
            int lastCol = charToCol[lastCharIdx];
            int extraWidth = lastCol < cells.Length && cells[lastCol].Width == 2 ? 2 : 1;
            int colSpan = (lastCol - startCol) + extraWidth;

            output.Add(new TerminalSearchMatch(absRow, startCol, colSpan));
            searchFrom = idx + Math.Max(1, query.Length);
        }
    }
}
