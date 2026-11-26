using System.Text;

namespace SSHMon.Terminal.Engine;

/// <summary>
/// Dual-screen terminal grid buffer with 10,000-line circular scrollback,
/// scroll regions (DECSTBM), DECSC/DECRC cursor save/restore, dirty row tracking,
/// tab stops, resize reflow, and selection extraction.
/// </summary>
public sealed class TerminalBuffer
{
    private sealed class CircularLineRing
    {
        private readonly TerminalLine[] _ring;
        private int _head;
        private int _count;

        public int Capacity => _ring.Length;
        public int Count => _count;

        public CircularLineRing(int capacity)
        {
            _ring = new TerminalLine[Math.Max(1, capacity)];
        }

        public TerminalLine? Push(TerminalLine line)
        {
            if (_count < _ring.Length)
            {
                int tail = (_head + _count) % _ring.Length;
                _ring[tail] = line;
                _count++;
                return null;
            }
            else
            {
                var evicted = _ring[_head];
                _ring[_head] = line;
                _head = (_head + 1) % _ring.Length;
                return evicted;
            }
        }

        public TerminalLine PopNewest()
        {
            if (_count == 0)
            {
                throw new InvalidOperationException("Scrollback ring is empty.");
            }
            int idx = (_head + _count - 1) % _ring.Length;
            var line = _ring[idx];
            _ring[idx] = null!;
            _count--;
            return line;
        }

        public TerminalLine GetAt(int index)
        {
            if ((uint)index >= (uint)_count)
            {
                throw new ArgumentOutOfRangeException(nameof(index));
            }
            return _ring[(_head + index) % _ring.Length];
        }

        public void Clear()
        {
            Array.Clear(_ring, 0, _ring.Length);
            _head = 0;
            _count = 0;
        }
    }

    private struct SavedCursorState
    {
        public bool HasSaved;
        public int X;
        public int Y;
        public bool PendingWrap;
        public TerminalCellAttributes Attributes;
        public bool OriginMode;
        public bool AutoWrapMode;
    }

    public const int DefaultMaxScrollback = 10_000;

    public object SyncRoot { get; } = new();

    private readonly CircularLineRing _scrollback;
    private readonly Stack<TerminalLine> _linePool = new(64);
    private const int MaxPooledLines = 128;
    private TerminalLine[] _normalLines;
    private TerminalLine[] _altLines;
    private bool[] _dirtyRows;
    private bool[] _tabStops;

    private int _normalCursorX;
    private int _normalCursorY;
    private bool _normalPendingWrap;
    private int _altCursorY;
    private SavedCursorState _normalSavedCursor;
    private SavedCursorState _altSavedCursor;

    public int Columns { get; private set; }
    public int Rows { get; private set; }
    public int MaxScrollback { get; }

    public bool IsAlternateScreen { get; private set; }
    public int CursorX { get; private set; }
    public int CursorY { get; private set; }
    public bool PendingWrap { get; private set; }
    public bool CursorVisible { get; set; } = true;
    public TerminalCursorStyle CursorStyle { get; set; } = TerminalCursorStyle.BlinkingBar;

    public int ScrollTop { get; private set; }
    public int ScrollBottom { get; private set; }
    public bool OriginMode { get; set; }
    public bool AutoWrapMode { get; set; } = true;
    public TerminalCellAttributes CurrentAttributes { get; set; } = TerminalCellAttributes.Default;

    public bool IsAllDirty { get; private set; } = true;
    public long TotalScrollbackPushed { get; private set; }

    public int ScrollbackCount => IsAlternateScreen ? 0 : _scrollback.Count;
    public int TotalLines => ScrollbackCount + Rows;

    public TerminalBuffer(int columns = 80, int rows = 24, int maxScrollback = DefaultMaxScrollback)
    {
        Columns = Math.Max(2, columns);
        Rows = Math.Max(1, rows);
        MaxScrollback = Math.Max(100, maxScrollback);

        _scrollback = new CircularLineRing(MaxScrollback);
        _normalLines = CreateEmptyGrid(Columns, Rows);
        _altLines = CreateEmptyGrid(Columns, Rows);
        _dirtyRows = new bool[Rows];
        Array.Fill(_dirtyRows, true);

        ScrollTop = 0;
        ScrollBottom = Rows - 1;

        _tabStops = new bool[Columns];
        ResetTabStops();
    }

    private TerminalLine[] ActiveGrid => IsAlternateScreen ? _altLines : _normalLines;

    private static TerminalLine[] CreateEmptyGrid(int cols, int rows)
    {
        var grid = new TerminalLine[rows];
        for (int i = 0; i < rows; i++)
        {
            grid[i] = new TerminalLine(cols);
        }
        return grid;
    }

    private TerminalLine RentLine(int cols, TerminalCellAttributes? fillAttributes = null)
    {
        if (_linePool.Count > 0)
        {
            var reused = _linePool.Pop();
            reused.ResetForReuse(cols, fillAttributes);
            return reused;
        }
        return new TerminalLine(cols, fillAttributes);
    }

    private void RecycleLine(TerminalLine? line)
    {
        if (line is not null && _linePool.Count < MaxPooledLines)
        {
            _linePool.Push(line);
        }
    }

    public TerminalLine GetScreenLine(int screenRow)
    {
        int r = Math.Clamp(screenRow, 0, Rows - 1);
        return ActiveGrid[r];
    }

    /// <summary>
    /// Gets a line by absolute index across scrollback (0..ScrollbackCount-1) and active screen (ScrollbackCount..TotalLines-1).
    /// </summary>
    public TerminalLine GetAbsoluteLine(int absoluteRow)
    {
        int sbCount = ScrollbackCount;
        if (absoluteRow < 0)
        {
            return sbCount > 0 ? _scrollback.GetAt(0) : ActiveGrid[0];
        }
        if (absoluteRow < sbCount)
        {
            return _scrollback.GetAt(absoluteRow);
        }
        int screenRow = absoluteRow - sbCount;
        if (screenRow >= Rows)
        {
            return ActiveGrid[Rows - 1];
        }
        return ActiveGrid[screenRow];
    }

    /// <summary>
    /// Gets a visible line when the viewport is scrolled up by <paramref name="scrollOffset"/> lines from the bottom.
    /// </summary>
    public TerminalLine GetViewportLine(int viewportRow, int scrollOffset)
    {
        int clampedOffset = Math.Clamp(scrollOffset, 0, ScrollbackCount);
        int absRow = ScrollbackCount - clampedOffset + viewportRow;
        return GetAbsoluteLine(absRow);
    }

    public void MarkRowDirty(int screenRow)
    {
        if ((uint)screenRow < (uint)_dirtyRows.Length)
        {
            _dirtyRows[screenRow] = true;
            ActiveGrid[screenRow].MarkDirty();
        }
    }

    public void MarkAllDirty()
    {
        IsAllDirty = true;
        Array.Fill(_dirtyRows, true);
        var grid = ActiveGrid;
        for (int i = 0; i < grid.Length; i++)
        {
            grid[i].MarkDirty();
        }
    }

    /// <summary>
    /// Copies current dirty-row state into <paramref name="destination"/> and clears the internal dirty flags.
    /// Returns true if any row (or all rows) needed repainting.
    /// </summary>
    public bool ConsumeDirtyRows(Span<bool> destination, out bool allDirty)
    {
        allDirty = IsAllDirty;
        bool any = IsAllDirty;
        int len = Math.Min(destination.Length, _dirtyRows.Length);
        for (int i = 0; i < len; i++)
        {
            bool dirty = IsAllDirty || _dirtyRows[i] || ActiveGrid[i].IsDirty;
            destination[i] = dirty;
            if (dirty)
            {
                any = true;
            }
            _dirtyRows[i] = false;
            ActiveGrid[i].IsDirty = false;
        }
        IsAllDirty = false;
        return any;
    }

    public void ResetTabStops()
    {
        if (_tabStops.Length != Columns)
        {
            _tabStops = new bool[Columns];
        }
        Array.Clear(_tabStops, 0, _tabStops.Length);
        for (int c = 8; c < Columns; c += 8)
        {
            _tabStops[c] = true;
        }
    }

    public void SetTabStopAtCursor()
    {
        if ((uint)CursorX < (uint)_tabStops.Length)
        {
            _tabStops[CursorX] = true;
        }
    }

    public void ClearTabStopAtCursor()
    {
        if ((uint)CursorX < (uint)_tabStops.Length)
        {
            _tabStops[CursorX] = false;
        }
    }

    public void ClearAllTabStops()
    {
        Array.Clear(_tabStops, 0, _tabStops.Length);
    }

    public void AdvanceTab(int count = 1)
    {
        PendingWrap = false;
        for (int n = 0; n < Math.Max(1, count); n++)
        {
            int next = CursorX + 1;
            while (next < Columns - 1 && !_tabStops[next])
            {
                next++;
            }
            CursorX = Math.Min(next, Columns - 1);
        }
    }

    public void BackwardTab(int count = 1)
    {
        PendingWrap = false;
        for (int n = 0; n < Math.Max(1, count); n++)
        {
            int prev = CursorX - 1;
            while (prev > 0 && !_tabStops[prev])
            {
                prev--;
            }
            CursorX = Math.Max(0, prev);
        }
    }

    public void SaveCursor()
    {
        var state = new SavedCursorState
        {
            HasSaved = true,
            X = CursorX,
            Y = CursorY,
            PendingWrap = PendingWrap,
            Attributes = CurrentAttributes,
            OriginMode = OriginMode,
            AutoWrapMode = AutoWrapMode
        };

        if (IsAlternateScreen)
        {
            _altSavedCursor = state;
        }
        else
        {
            _normalSavedCursor = state;
        }
    }

    public void RestoreCursor()
    {
        var state = IsAlternateScreen ? _altSavedCursor : _normalSavedCursor;
        if (!state.HasSaved)
        {
            SetCursorPosition(0, 0);
            CurrentAttributes = TerminalCellAttributes.Default;
            return;
        }

        CursorX = Math.Clamp(state.X, 0, Columns - 1);
        CursorY = Math.Clamp(state.Y, 0, Rows - 1);
        PendingWrap = state.PendingWrap;
        CurrentAttributes = state.Attributes;
        OriginMode = state.OriginMode;
        AutoWrapMode = state.AutoWrapMode;
    }

    public bool EnterAlternateScreen(bool saveCursor = true, bool clearAlt = true)
    {
        if (IsAlternateScreen)
        {
            if (clearAlt)
            {
                ClearAllScreen(CurrentAttributes);
            }
            return false;
        }

        if (saveCursor)
        {
            SaveCursor();
        }

        _normalCursorX = CursorX;
        _normalCursorY = CursorY;
        _normalPendingWrap = PendingWrap;

        IsAlternateScreen = true;
        ScrollTop = 0;
        ScrollBottom = Rows - 1;

        if (clearAlt)
        {
            for (int r = 0; r < Rows; r++)
            {
                _altLines[r].Clear(TerminalCellAttributes.Default);
            }
            CursorX = 0;
            CursorY = 0;
            _altCursorY = 0;
            PendingWrap = false;
        }
        else
        {
            _altCursorY = CursorY;
        }

        MarkAllDirty();
        return true;
    }

    public bool ExitAlternateScreen(bool restoreCursor = true)
    {
        if (!IsAlternateScreen)
        {
            return false;
        }

        _altCursorY = CursorY;
        IsAlternateScreen = false;
        ScrollTop = 0;
        ScrollBottom = Rows - 1;

        if (restoreCursor && _normalSavedCursor.HasSaved)
        {
            RestoreCursor();
        }
        else
        {
            CursorX = Math.Clamp(_normalCursorX, 0, Columns - 1);
            CursorY = Math.Clamp(_normalCursorY, 0, Rows - 1);
            PendingWrap = _normalPendingWrap;
        }

        MarkAllDirty();
        return true;
    }

    public void SetScrollRegion(int topOneBased, int bottomOneBased)
    {
        int top = topOneBased <= 0 ? 0 : Math.Clamp(topOneBased - 1, 0, Rows - 1);
        int bottom = bottomOneBased <= 0 ? Rows - 1 : Math.Clamp(bottomOneBased - 1, 0, Rows - 1);
        if (top < bottom)
        {
            ScrollTop = top;
            ScrollBottom = bottom;
        }
        else
        {
            ScrollTop = 0;
            ScrollBottom = Rows - 1;
        }

        SetCursorPosition(0, OriginMode ? ScrollTop : 0);
    }

    public void SetCursorPosition(int colZeroBased, int rowZeroBased)
    {
        int minRow = OriginMode ? ScrollTop : 0;
        int maxRow = OriginMode ? ScrollBottom : Rows - 1;
        CursorX = Math.Clamp(colZeroBased, 0, Columns - 1);
        CursorY = Math.Clamp(rowZeroBased, minRow, maxRow);
        PendingWrap = false;
    }

    public void MoveCursorRelative(int dx, int dy, bool clampToScrollRegion = false)
    {
        int minRow = clampToScrollRegion ? ScrollTop : 0;
        int maxRow = clampToScrollRegion ? ScrollBottom : Rows - 1;
        CursorX = Math.Clamp(CursorX + dx, 0, Columns - 1);
        CursorY = Math.Clamp(CursorY + dy, minRow, maxRow);
        PendingWrap = false;
    }

    public void CarriageReturn()
    {
        CursorX = 0;
        PendingWrap = false;
    }

    public void Backspace()
    {
        if (PendingWrap)
        {
            PendingWrap = false;
            return;
        }
        if (CursorX > 0)
        {
            CursorX--;
        }
    }

    public void LineFeed()
    {
        PendingWrap = false;
        if (CursorY == ScrollBottom)
        {
            ScrollUp(1);
        }
        else if (CursorY < Rows - 1)
        {
            CursorY++;
        }
    }

    public void ReverseIndex()
    {
        PendingWrap = false;
        if (CursorY == ScrollTop)
        {
            ScrollDown(1);
        }
        else if (CursorY > 0)
        {
            CursorY--;
        }
    }

    public void ScrollUp(int count = 1)
    {
        int lines = Math.Clamp(count, 1, ScrollBottom - ScrollTop + 1);
        var grid = ActiveGrid;
        bool pushToScrollback = !IsAlternateScreen && ScrollTop == 0 && ScrollBottom == Rows - 1;

        for (int n = 0; n < lines; n++)
        {
            TerminalLine? dropped;
            if (pushToScrollback)
            {
                dropped = _scrollback.Push(grid[0]);
                TotalScrollbackPushed++;
            }
            else
            {
                dropped = grid[ScrollTop];
            }

            for (int r = ScrollTop; r < ScrollBottom; r++)
            {
                grid[r] = grid[r + 1];
                MarkRowDirty(r);
            }

            grid[ScrollBottom] = RentLine(Columns, CurrentAttributes);
            MarkRowDirty(ScrollBottom);
            RecycleLine(dropped);
        }
    }

    public void ScrollDown(int count = 1)
    {
        int lines = Math.Clamp(count, 1, ScrollBottom - ScrollTop + 1);
        var grid = ActiveGrid;

        for (int n = 0; n < lines; n++)
        {
            var dropped = grid[ScrollBottom];
            for (int r = ScrollBottom; r > ScrollTop; r--)
            {
                grid[r] = grid[r - 1];
                MarkRowDirty(r);
            }

            grid[ScrollTop] = RentLine(Columns, CurrentAttributes);
            MarkRowDirty(ScrollTop);
            RecycleLine(dropped);
        }
    }

    public void InsertLines(int count)
    {
        if (CursorY < ScrollTop || CursorY > ScrollBottom)
        {
            return;
        }

        int lines = Math.Clamp(count, 1, ScrollBottom - CursorY + 1);
        var grid = ActiveGrid;
        for (int n = 0; n < lines; n++)
        {
            var dropped = grid[ScrollBottom];
            for (int r = ScrollBottom; r > CursorY; r--)
            {
                grid[r] = grid[r - 1];
                MarkRowDirty(r);
            }
            grid[CursorY] = RentLine(Columns, CurrentAttributes);
            MarkRowDirty(CursorY);
            RecycleLine(dropped);
        }
        CursorX = 0;
        PendingWrap = false;
    }

    public void DeleteLines(int count)
    {
        if (CursorY < ScrollTop || CursorY > ScrollBottom)
        {
            return;
        }

        int lines = Math.Clamp(count, 1, ScrollBottom - CursorY + 1);
        var grid = ActiveGrid;
        for (int n = 0; n < lines; n++)
        {
            var dropped = grid[CursorY];
            for (int r = CursorY; r < ScrollBottom; r++)
            {
                grid[r] = grid[r + 1];
                MarkRowDirty(r);
            }
            grid[ScrollBottom] = RentLine(Columns, CurrentAttributes);
            MarkRowDirty(ScrollBottom);
            RecycleLine(dropped);
        }
        CursorX = 0;
        PendingWrap = false;
    }

    public void WriteCodePoint(int codePoint)
    {
        int width = UnicodeWidth.GetDisplayWidth(codePoint);

        // Combining mark / zero-width codepoint attaches to the previous cell's grapheme cluster.
        if (width == 0)
        {
            AttachCombiningMark(codePoint);
            return;
        }

        if (width == 2 && Columns < 2)
        {
            width = 1;
        }

        if (PendingWrap)
        {
            if (AutoWrapMode)
            {
                ActiveGrid[CursorY].IsWrapped = true;
                CursorX = 0;
                LineFeed();
            }
            else
            {
                CursorX = Columns - 1;
            }
            PendingWrap = false;
        }

        // If a 2-cell wide char doesn't fit in the last column, blank the last cell and wrap first.
        if (width == 2 && CursorX == Columns - 1)
        {
            if (AutoWrapMode)
            {
                ActiveGrid[CursorY].SetCell(CursorX, TerminalCell.CreateBlank(CurrentAttributes));
                ActiveGrid[CursorY].IsWrapped = true;
                MarkRowDirty(CursorY);
                CursorX = 0;
                LineFeed();
            }
            else
            {
                CursorX = Math.Max(0, Columns - 2);
            }
        }

        var attrs = CurrentAttributes.WithoutWidthFlags();
        if (width == 2)
        {
            attrs = attrs.WithFlag(TerminalCellFlags.WideChar, true);
        }

        var cell = new TerminalCell
        {
            CodePoint = codePoint,
            Grapheme = null,
            Attributes = attrs,
            Width = (byte)width
        };

        ActiveGrid[CursorY].SetCell(CursorX, cell);
        MarkRowDirty(CursorY);

        if (CursorX + width >= Columns)
        {
            if (AutoWrapMode)
            {
                CursorX = Columns - 1;
                PendingWrap = true;
            }
            else
            {
                CursorX = Columns - 1;
                PendingWrap = false;
            }
        }
        else
        {
            CursorX += width;
            PendingWrap = false;
        }
    }

    private void AttachCombiningMark(int codePoint)
    {
        if (codePoint < 0x20 || !Rune.TryCreate(codePoint, out var markRune))
        {
            return;
        }

        int targetCol = PendingWrap ? CursorX : CursorX - 1;
        if (targetCol < 0 || targetCol >= Columns)
        {
            return;
        }

        var line = ActiveGrid[CursorY];
        if (line[targetCol].IsWideContinuation && targetCol > 0)
        {
            targetCol--;
        }

        ref var cell = ref line[targetCol];
        if (cell.CodePoint == 0 && cell.Grapheme == null)
        {
            return;
        }

        string baseStr = cell.Grapheme ?? (Rune.TryCreate(cell.CodePoint, out var baseRune) ? baseRune.ToString() : " ");
        if (baseStr.Length < 16)
        {
            cell.Grapheme = baseStr + markRune.ToString();
            MarkRowDirty(CursorY);
        }
    }

    public void EraseInDisplay(int mode)
    {
        var grid = ActiveGrid;
        switch (mode)
        {
            case 0: // Cursor to end of screen
                grid[CursorY].ClearRange(CursorX, Columns, CurrentAttributes);
                MarkRowDirty(CursorY);
                for (int r = CursorY + 1; r < Rows; r++)
                {
                    grid[r].Clear(CurrentAttributes);
                    MarkRowDirty(r);
                }
                break;

            case 1: // Start of screen to cursor (inclusive)
                for (int r = 0; r < CursorY; r++)
                {
                    grid[r].Clear(CurrentAttributes);
                    MarkRowDirty(r);
                }
                grid[CursorY].ClearRange(0, CursorX + 1, CurrentAttributes);
                MarkRowDirty(CursorY);
                break;

            case 2: // Entire screen
                ClearAllScreen(CurrentAttributes);
                break;

            case 3: // Scrollback only (xterm CSI 3 J preserves active screen)
                ClearScrollback();
                break;
        }
    }

    public void ClearAllScreen(TerminalCellAttributes pen)
    {
        var grid = ActiveGrid;
        for (int r = 0; r < Rows; r++)
        {
            grid[r].Clear(pen);
            MarkRowDirty(r);
        }
        IsAllDirty = true;
    }

    public void EraseInLine(int mode)
    {
        var line = ActiveGrid[CursorY];
        switch (mode)
        {
            case 0:
                line.ClearRange(CursorX, Columns, CurrentAttributes);
                break;
            case 1:
                line.ClearRange(0, CursorX + 1, CurrentAttributes);
                break;
            case 2:
                line.Clear(CurrentAttributes);
                break;
        }
        MarkRowDirty(CursorY);
    }

    public void EraseCharacters(int count)
    {
        int n = Math.Max(1, count);
        ActiveGrid[CursorY].ClearRange(CursorX, Math.Min(Columns, CursorX + n), CurrentAttributes);
        MarkRowDirty(CursorY);
    }

    public void InsertCharacters(int count)
    {
        ActiveGrid[CursorY].InsertCells(CursorX, Math.Max(1, count), CurrentAttributes);
        MarkRowDirty(CursorY);
    }

    public void DeleteCharacters(int count)
    {
        ActiveGrid[CursorY].DeleteCells(CursorX, Math.Max(1, count), CurrentAttributes);
        MarkRowDirty(CursorY);
    }

    public void ClearScrollback()
    {
        _scrollback.Clear();
        MarkAllDirty();
    }

    public void Reset()
    {
        IsAlternateScreen = false;
        _scrollback.Clear();
        _linePool.Clear();
        _normalLines = CreateEmptyGrid(Columns, Rows);
        _altLines = CreateEmptyGrid(Columns, Rows);
        CursorX = 0;
        CursorY = 0;
        _normalCursorX = 0;
        _normalCursorY = 0;
        _normalPendingWrap = false;
        _altCursorY = 0;
        PendingWrap = false;
        CursorVisible = true;
        CursorStyle = TerminalCursorStyle.BlinkingBar;
        ScrollTop = 0;
        ScrollBottom = Rows - 1;
        OriginMode = false;
        AutoWrapMode = true;
        CurrentAttributes = TerminalCellAttributes.Default;
        _normalSavedCursor = default;
        _altSavedCursor = default;
        ResetTabStops();
        MarkAllDirty();
    }

    public void Resize(int newColumns, int newRows)
    {
        int targetCols = Math.Max(2, newColumns);
        int targetRows = Math.Max(1, newRows);
        if (targetCols == Columns && targetRows == Rows)
        {
            return;
        }

        // Resize scrollback lines width
        for (int i = 0; i < _scrollback.Count; i++)
        {
            _scrollback.GetAt(i).Resize(targetCols);
        }

        // Resize normal grid rows (push top overflow to scrollback or pull back from scrollback)
        _normalLines = ResizeGrid(
            _normalLines,
            targetCols,
            targetRows,
            useScrollback: true,
            ref _normalCursorY,
            IsAlternateScreen ? null : (int?)CursorY,
            out int adjustedNormalCursorY,
            out int normalRowDelta);

        // Resize alternate grid rows with its own cursor Y so _normalCursorY is never overwritten
        _altLines = ResizeGrid(
            _altLines,
            targetCols,
            targetRows,
            useScrollback: false,
            ref _altCursorY,
            IsAlternateScreen ? (int?)CursorY : null,
            out int adjustedAltCursorY,
            out int altRowDelta);

        Columns = targetCols;
        Rows = targetRows;
        _dirtyRows = new bool[Rows];

        CursorY = Math.Clamp(IsAlternateScreen ? adjustedAltCursorY : adjustedNormalCursorY, 0, Rows - 1);
        CursorX = Math.Clamp(CursorX, 0, Columns - 1);
        _normalCursorX = Math.Clamp(_normalCursorX, 0, Columns - 1);
        _normalCursorY = Math.Clamp(adjustedNormalCursorY, 0, Rows - 1);
        _altCursorY = Math.Clamp(adjustedAltCursorY, 0, Rows - 1);

        if (_normalSavedCursor.HasSaved)
        {
            _normalSavedCursor.Y = Math.Clamp(_normalSavedCursor.Y + normalRowDelta, 0, Rows - 1);
            _normalSavedCursor.X = Math.Clamp(_normalSavedCursor.X, 0, Columns - 1);
        }

        if (_altSavedCursor.HasSaved)
        {
            _altSavedCursor.Y = Math.Clamp(_altSavedCursor.Y + altRowDelta, 0, Rows - 1);
            _altSavedCursor.X = Math.Clamp(_altSavedCursor.X, 0, Columns - 1);
        }

        PendingWrap = false;

        ScrollTop = 0;
        ScrollBottom = Rows - 1;
        ResetTabStops();
        MarkAllDirty();
    }

    private TerminalLine[] ResizeGrid(
        TerminalLine[] oldGrid,
        int targetCols,
        int targetRows,
        bool useScrollback,
        ref int savedCursorY,
        int? activeCursorY,
        out int outCursorY,
        out int rowDelta)
    {
        int currentY = activeCursorY ?? savedCursorY;
        foreach (var line in oldGrid)
        {
            line.Resize(targetCols);
        }

        var nextGrid = new TerminalLine[targetRows];

        if (targetRows == oldGrid.Length)
        {
            Array.Copy(oldGrid, nextGrid, targetRows);
            outCursorY = currentY;
            rowDelta = 0;
            return nextGrid;
        }

        if (targetRows < oldGrid.Length)
        {
            // Trim empty bottom lines first, then push top lines into scrollback if needed
            int linesToDrop = oldGrid.Length - targetRows;
            int lastNonEmpty = oldGrid.Length - 1;
            while (lastNonEmpty > currentY && string.IsNullOrEmpty(oldGrid[lastNonEmpty].ToPlainText(trimRight: true)))
            {
                lastNonEmpty--;
            }

            int dropFromBottom = Math.Min(linesToDrop, oldGrid.Length - 1 - lastNonEmpty);
            int dropFromTop = linesToDrop - dropFromBottom;

            if (useScrollback)
            {
                for (int i = 0; i < dropFromTop; i++)
                {
                    var evicted = _scrollback.Push(oldGrid[i]);
                    TotalScrollbackPushed++;
                    RecycleLine(evicted);
                }
            }
            else
            {
                for (int i = 0; i < dropFromTop; i++)
                {
                    RecycleLine(oldGrid[i]);
                }
            }

            for (int i = dropFromTop + targetRows; i < oldGrid.Length; i++)
            {
                RecycleLine(oldGrid[i]);
            }

            for (int r = 0; r < targetRows; r++)
            {
                nextGrid[r] = oldGrid[dropFromTop + r];
            }

            rowDelta = -dropFromTop;
            outCursorY = Math.Clamp(currentY - dropFromTop, 0, targetRows - 1);
            if (!activeCursorY.HasValue)
            {
                savedCursorY = outCursorY;
            }
            return nextGrid;
        }
        else
        {
            // Growing vertically: pull lines back from scrollback if available
            int extra = targetRows - oldGrid.Length;
            int pulled = useScrollback ? Math.Min(extra, _scrollback.Count) : 0;

            for (int i = pulled - 1; i >= 0; i--)
            {
                nextGrid[i] = _scrollback.PopNewest();
            }

            for (int r = 0; r < oldGrid.Length; r++)
            {
                nextGrid[pulled + r] = oldGrid[r];
            }

            for (int r = pulled + oldGrid.Length; r < targetRows; r++)
            {
                nextGrid[r] = RentLine(targetCols);
            }

            rowDelta = pulled;
            outCursorY = Math.Clamp(currentY + pulled, 0, targetRows - 1);
            if (!activeCursorY.HasValue)
            {
                savedCursorY = outCursorY;
            }
            return nextGrid;
        }
    }

    public TerminalSelection SelectWordAt(int absoluteRow, int column)
    {
        if (TotalLines == 0)
        {
            return TerminalSelection.Empty;
        }

        int row = Math.Clamp(absoluteRow, 0, TotalLines - 1);
        int col = Math.Clamp(column, 0, Columns - 1);
        var line = GetAbsoluteLine(row);

        if (line[col].IsWideContinuation && col > 0)
        {
            col--;
        }

        int clickedClass = ClassifyWordChar(line[col].CodePoint);
        int left = col;
        while (left > 0)
        {
            int prev = left - 1;
            if (line[prev].IsWideContinuation && prev > 0)
            {
                prev--;
            }
            if (ClassifyWordChar(line[prev].CodePoint) != clickedClass)
            {
                break;
            }
            left = prev;
        }

        int right = col;
        if (line[right].Width == 2 && right + 1 < Columns)
        {
            right++;
        }

        while (right + 1 < Columns)
        {
            int next = right + 1;
            if (ClassifyWordChar(line[next].CodePoint) != clickedClass)
            {
                break;
            }
            right = next;
            if (line[right].Width == 2 && right + 1 < Columns)
            {
                right++;
            }
        }

        return new TerminalSelection(
            new TerminalPoint(row, left),
            new TerminalPoint(row, right),
            TerminalSelectionMode.Word,
            IsActive: true);
    }

    public TerminalSelection SelectLineAt(int absoluteRow)
    {
        if (TotalLines == 0)
        {
            return TerminalSelection.Empty;
        }

        int row = Math.Clamp(absoluteRow, 0, TotalLines - 1);
        int startRow = row;
        while (startRow > 0 && GetAbsoluteLine(startRow - 1).IsWrapped)
        {
            startRow--;
        }

        int endRow = row;
        while (endRow + 1 < TotalLines && GetAbsoluteLine(endRow).IsWrapped)
        {
            endRow++;
        }

        return new TerminalSelection(
            new TerminalPoint(startRow, 0),
            new TerminalPoint(endRow, Columns - 1),
            TerminalSelectionMode.Line,
            IsActive: true);
    }

    public string ExtractText(TerminalSelection selection)
    {
        if (!selection.IsActive || TotalLines == 0)
        {
            return string.Empty;
        }

        var (start, end) = selection.Normalized();
        int firstRow = Math.Clamp(start.Row, 0, TotalLines - 1);
        int lastRow = Math.Clamp(end.Row, firstRow, TotalLines - 1);

        var sb = new StringBuilder();
        for (int row = firstRow; row <= lastRow; row++)
        {
            var line = GetAbsoluteLine(row);
            int startCol = row == firstRow ? Math.Clamp(start.Column, 0, Columns - 1) : 0;
            int endCol = row == lastRow ? Math.Clamp(end.Column, 0, Columns - 1) : Columns - 1;
            bool trimRight = row < lastRow || endCol == Columns - 1;

            if (line.IsWrapped && row < lastRow)
            {
                trimRight = false;
            }

            sb.Append(line.ToPlainTextRange(startCol, endCol, trimRight));

            if (row < lastRow && !line.IsWrapped)
            {
                sb.Append('\n');
            }
        }

        return sb.ToString();
    }

    private static int ClassifyWordChar(int codePoint)
    {
        if (codePoint == 0 || codePoint == ' ' || codePoint == '\t')
        {
            return 0; // whitespace
        }

        if (codePoint <= 0xFFFF)
        {
            char c = (char)codePoint;
            if (char.IsLetterOrDigit(c) || c is '_' or '-' or '.' or '/' or '~' or ':' or '@')
            {
                return 1; // identifier / path / URL token
            }
            return 2; // punctuation
        }

        return 1; // supplementary plane / CJK / emoji
    }
}
