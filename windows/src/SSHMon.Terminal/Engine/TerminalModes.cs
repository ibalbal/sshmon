namespace SSHMon.Terminal.Engine;

public enum MouseTrackingMode
{
    Off = 0,
    X10 = 9,
    Normal1000 = 1000,
    ButtonEvent1002 = 1002,
    AnyEvent1003 = 1003
}

public enum TerminalCursorStyle
{
    Default = 0,
    BlinkingBlock = 1,
    SteadyBlock = 2,
    BlinkingUnderline = 3,
    SteadyUnderline = 4,
    BlinkingBar = 5,
    SteadyBar = 6
}

public enum ProgressReportState
{
    Remove = 0,
    Set = 1,
    Error = 2,
    Indeterminate = 3,
    Pause = 4
}

public readonly record struct TerminalProgressReport(ProgressReportState State, int Progress);

[Flags]
public enum KittyKeyboardFlags
{
    None = 0,
    DisambiguateEscapeCodes = 1 << 0,
    ReportEventTypes = 1 << 1,
    ReportAlternateKeys = 1 << 2,
    ReportAllKeysAsEscapeCodes = 1 << 3,
    ReportAssociatedText = 1 << 4
}

public sealed class OscTitleEventArgs : EventArgs
{
    public int OscCode { get; }
    public string Title { get; }

    public OscTitleEventArgs(int oscCode, string title)
    {
        OscCode = oscCode;
        Title = title;
    }
}

public sealed class Osc52ClipboardEventArgs : EventArgs
{
    public string Target { get; }
    public string Text { get; }
    public int DecodedByteCount { get; }

    public Osc52ClipboardEventArgs(string target, string text, int decodedByteCount)
    {
        Target = target;
        Text = text;
        DecodedByteCount = decodedByteCount;
    }
}

public sealed class Osc133PromptEventArgs : EventArgs
{
    public char Kind { get; }
    public string Payload { get; }

    public Osc133PromptEventArgs(char kind, string payload)
    {
        Kind = kind;
        Payload = payload;
    }
}
