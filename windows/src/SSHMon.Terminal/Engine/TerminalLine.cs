using System.Text;

namespace SSHMon.Terminal.Engine;

/// <summary>
/// Represents a single row of terminal cells with dirty tracking and soft-wrap metadata.
/// </summary>
public sealed class TerminalLine
{
    private TerminalCell[] _cells;

    public int Columns => _cells.Length;
    public bool IsWrapped { get; set; }
    public bool IsDirty { get; set; } = true;
    public int Version { get; private set; }

    public TerminalLine(int columns, TerminalCellAttributes? fillAttributes = null)
    {
        int width = Math.Max(1, columns);
        _cells = new TerminalCell[width];
        var blank = fillAttributes.HasValue
            ? TerminalCell.CreateBlank(fillAttributes.Value)
            : TerminalCell.Empty;
        Array.Fill(_cells, blank);
    }

    public ref TerminalCell this[int column] => ref _cells[column];

    public ReadOnlySpan<TerminalCell> Cells => _cells;

    public void MarkDirty()
    {
        IsDirty = true;
        unchecked { Version++; }
    }

    public void Clear(TerminalCellAttributes pen)
    {
        Array.Fill(_cells, TerminalCell.CreateBlank(pen));
        IsWrapped = false;
        MarkDirty();
    }

    public void ClearRange(int startCol, int endColExclusive, TerminalCellAttributes pen)
    {
        int start = Math.Clamp(startCol, 0, _cells.Length);
        int end = Math.Clamp(endColExclusive, start, _cells.Length);
        if (start >= end)
        {
            return;
        }

        var blank = TerminalCell.CreateBlank(pen);

        // If clearing cuts into the trailing half of a wide character, clear its leading half too.
        if (start > 0 && _cells[start].IsWideContinuation)
        {
            _cells[start - 1] = blank;
        }

        // If clearing ends right after the leading half of a wide character, clear its trailing half too.
        if (end < _cells.Length && _cells[end].IsWideContinuation)
        {
            _cells[end] = blank;
        }

        for (int i = start; i < end; i++)
        {
            _cells[i] = blank;
        }

        MarkDirty();
    }

    public void SetCell(int column, TerminalCell cell)
    {
        if ((uint)column >= (uint)_cells.Length)
        {
            return;
        }

        // Maintain wide-char pair integrity when overwriting half of an existing wide char.
        if (_cells[column].IsWideContinuation && column > 0)
        {
            _cells[column - 1] = TerminalCell.CreateBlank(_cells[column - 1].Attributes);
        }
        else if (_cells[column].Width == 2 && column + 1 < _cells.Length && _cells[column + 1].IsWideContinuation)
        {
            _cells[column + 1] = TerminalCell.CreateBlank(_cells[column + 1].Attributes);
        }

        _cells[column] = cell;

        if (cell.Width == 2 && column + 1 < _cells.Length)
        {
            if (_cells[column + 1].Width == 2 && column + 2 < _cells.Length && _cells[column + 2].IsWideContinuation)
            {
                _cells[column + 2] = TerminalCell.CreateBlank(_cells[column + 2].Attributes);
            }
            _cells[column + 1] = TerminalCell.CreateContinuation(cell.Attributes);
        }

        MarkDirty();
    }

    public void InsertCells(int column, int count, TerminalCellAttributes pen)
    {
        if (count <= 0 || column < 0 || column >= _cells.Length)
        {
            return;
        }

        int shift = Math.Min(count, _cells.Length - column);
        if (_cells[column].IsWideContinuation)
        {
            if (column > 0)
            {
                _cells[column - 1] = TerminalCell.CreateBlank(_cells[column - 1].Attributes);
            }
            _cells[column] = TerminalCell.CreateBlank(_cells[column].Attributes);
        }

        for (int i = _cells.Length - 1; i >= column + shift; i--)
        {
            _cells[i] = _cells[i - shift];
        }

        var blank = TerminalCell.CreateBlank(pen);
        for (int i = column; i < column + shift; i++)
        {
            _cells[i] = blank;
        }

        // Repair orphaned wide char at right edge
        if (_cells[_cells.Length - 1].Width == 2)
        {
            _cells[_cells.Length - 1] = blank;
        }

        MarkDirty();
    }

    public void DeleteCells(int column, int count, TerminalCellAttributes pen)
    {
        if (count <= 0 || column < 0 || column >= _cells.Length)
        {
            return;
        }

        int shift = Math.Min(count, _cells.Length - column);
        if (column > 0 && _cells[column].IsWideContinuation)
        {
            _cells[column - 1] = TerminalCell.CreateBlank(_cells[column - 1].Attributes);
        }

        for (int i = column; i < _cells.Length - shift; i++)
        {
            _cells[i] = _cells[i + shift];
        }

        if (column < _cells.Length && _cells[column].IsWideContinuation)
        {
            _cells[column] = TerminalCell.CreateBlank(pen);
        }

        var blank = TerminalCell.CreateBlank(pen);
        for (int i = _cells.Length - shift; i < _cells.Length; i++)
        {
            _cells[i] = blank;
        }

        MarkDirty();
    }

    public void Resize(int newColumns)
    {
        int target = Math.Max(1, newColumns);
        if (target == _cells.Length)
        {
            return;
        }

        var next = new TerminalCell[target];
        int copyLen = Math.Min(_cells.Length, target);
        Array.Copy(_cells, next, copyLen);
        for (int i = copyLen; i < target; i++)
        {
            next[i] = TerminalCell.Empty;
        }

        // Prevent split wide char at right edge
        if (target > 0 && next[target - 1].Width == 2)
        {
            next[target - 1] = TerminalCell.Empty;
        }

        _cells = next;
        MarkDirty();
    }

    internal void ResetForReuse(int columns, TerminalCellAttributes? fillAttributes = null)
    {
        int width = Math.Max(1, columns);
        if (_cells.Length != width)
        {
            _cells = new TerminalCell[width];
        }

        var blank = fillAttributes.HasValue
            ? TerminalCell.CreateBlank(fillAttributes.Value)
            : TerminalCell.Empty;
        Array.Fill(_cells, blank);
        IsWrapped = false;
        MarkDirty();
    }

    public TerminalLine Clone()
    {
        var copy = new TerminalLine(_cells.Length)
        {
            IsWrapped = IsWrapped,
            IsDirty = true
        };
        Array.Copy(_cells, copy._cells, _cells.Length);
        return copy;
    }

    public string ToPlainText(bool trimRight = true)
    {
        int end = _cells.Length;
        if (trimRight)
        {
            while (end > 0 && _cells[end - 1].IsEmptySpace)
            {
                end--;
            }
        }

        if (end == 0)
        {
            return string.Empty;
        }

        var sb = new StringBuilder(end);
        for (int i = 0; i < end; i++)
        {
            _cells[i].AppendTo(sb);
        }
        return sb.ToString();
    }

    public string ToPlainTextRange(int startCol, int endColInclusive, bool trimRight = false)
    {
        int start = Math.Clamp(startCol, 0, _cells.Length);
        int end = Math.Clamp(endColInclusive + 1, start, _cells.Length);

        if (start > 0 && start < _cells.Length && _cells[start].IsWideContinuation)
        {
            start--;
        }

        if (trimRight)
        {
            while (end > start && _cells[end - 1].IsEmptySpace)
            {
                end--;
            }
        }

        if (start >= end)
        {
            return string.Empty;
        }

        var sb = new StringBuilder(end - start);
        for (int i = start; i < end; i++)
        {
            _cells[i].AppendTo(sb);
        }
        return sb.ToString();
    }
}
