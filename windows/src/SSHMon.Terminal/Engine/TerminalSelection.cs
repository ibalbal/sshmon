namespace SSHMon.Terminal.Engine;

public readonly record struct TerminalPoint(int Row, int Column) : IComparable<TerminalPoint>
{
    public int CompareTo(TerminalPoint other)
    {
        int rowCmp = Row.CompareTo(other.Row);
        return rowCmp != 0 ? rowCmp : Column.CompareTo(other.Column);
    }

    public static bool operator <(TerminalPoint left, TerminalPoint right) => left.CompareTo(right) < 0;
    public static bool operator >(TerminalPoint left, TerminalPoint right) => left.CompareTo(right) > 0;
    public static bool operator <=(TerminalPoint left, TerminalPoint right) => left.CompareTo(right) <= 0;
    public static bool operator >=(TerminalPoint left, TerminalPoint right) => left.CompareTo(right) >= 0;
}

public enum TerminalSelectionMode
{
    Character = 0,
    Word = 1,
    Line = 2
}

/// <summary>
/// Represents a text selection in absolute buffer coordinates (scrollback + active viewport).
/// </summary>
public readonly record struct TerminalSelection(
    TerminalPoint Anchor,
    TerminalPoint Active,
    TerminalSelectionMode Mode = TerminalSelectionMode.Character,
    bool IsActive = true)
{
    public static TerminalSelection Empty => new(default, default, TerminalSelectionMode.Character, false);

    public (TerminalPoint Start, TerminalPoint End) Normalized()
        => Anchor <= Active ? (Anchor, Active) : (Active, Anchor);

    public bool Contains(int absoluteRow, int column)
    {
        if (!IsActive)
        {
            return false;
        }

        var (start, end) = Normalized();
        if (absoluteRow < start.Row || absoluteRow > end.Row)
        {
            return false;
        }

        if (start.Row == end.Row)
        {
            return column >= start.Column && column <= end.Column;
        }

        if (absoluteRow == start.Row)
        {
            return column >= start.Column;
        }

        if (absoluteRow == end.Row)
        {
            return column <= end.Column;
        }

        return true;
    }
}
