using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using SSHMon.Terminal.Engine;
using SSHMon.Terminal.State;
using SSHMon.Terminal.Transport;

namespace SSHMon.Terminal.Controls;

public sealed class MultilinePasteEventArgs : EventArgs
{
    public string Text { get; }
    public int LineCount { get; }
    public string Preview { get; }
    private readonly Action<string> _confirmAction;

    public MultilinePasteEventArgs(string text, int lineCount, string preview, Action<string> confirmAction)
    {
        Text = text;
        LineCount = lineCount;
        Preview = preview;
        _confirmAction = confirmAction;
    }

    public void Confirm() => _confirmAction(Text);
}

public sealed class ScrolledBackEventArgs : EventArgs
{
    public int ScrollOffset { get; }
    public bool HasNewOutput { get; }
    public bool IsScrolledBack => ScrollOffset > 0;

    public ScrolledBackEventArgs(int scrollOffset, bool hasNewOutput)
    {
        ScrollOffset = scrollOffset;
        HasNewOutput = hasNewOutput;
    }
}

public sealed class TerminalResizedEventArgs : EventArgs
{
    public int Columns { get; }
    public int Rows { get; }

    public TerminalResizedEventArgs(int columns, int rows)
    {
        Columns = columns;
        Rows = rows;
    }
}

/// <summary>
/// 100% pure-native WPF + DirectWrite hardware-accelerated terminal emulator control
/// (ZERO WebView2 / ZERO Electron).
/// Features per-row DrawingVisual dirty caching, 60fps coalesced refresh, DEC 2026 anti-flicker,
/// copy-on-select, right-click paste, multiline paste safety guard, AI CLI selection anti-hijack,
/// Alt+drag alternate-screen selection, safe write-only OSC 52 (&lt;= 1 MiB), native Chinese IME,
/// file drag-and-drop shell escaping, and whole-buffer search highlighting.
/// </summary>
public sealed class NativeTerminalControl : FrameworkElement
{
    private const double PaddingHorizontal = 8.0;
    private const double PaddingVertical = 6.0;
    private const double LineHeightMultiplier = 1.16;
    private const int ScrollLinesPerWheelNotch = 3;
    private static readonly TimeSpan SyncOutputMaxHold = TimeSpan.FromMilliseconds(200);

    private readonly VisualCollection _visuals;
    private readonly DrawingVisual _backgroundVisual = new();
    private readonly DrawingVisual _overlayVisual = new();
    private readonly List<DrawingVisual> _rowVisuals = new();

    private readonly Dictionary<uint, SolidColorBrush> _brushCache = new();
    private readonly DispatcherTimer _renderTimer;
    private readonly DispatcherTimer _cursorBlinkTimer;
    private readonly DispatcherTimer _activityTimer;

    private FontFamily _fontFamily;
    private Typeface _regularTypeface = null!;
    private Typeface _boldTypeface = null!;
    private Typeface _italicTypeface = null!;
    private Typeface _boldItalicTypeface = null!;
    private GlyphTypeface? _regularGlyphTypeface;
    private GlyphTypeface? _boldGlyphTypeface;

    private double _fontSize = NativeTerminalFontResolver.DefaultFontSize;
    private double _cellWidth = 8.0;
    private double _cellHeight = 16.0;
    private double _baselineOffset = 12.0;

    private TerminalTheme _theme = TerminalThemes.SshMonGraphite;
    private ITerminalTransport? _transport;

    // Viewport & scrollback state
    private int _scrollOffset;
    private bool _hasNewOutputWhileScrolledBack;
    private long _lastObservedScrollbackPushed;

    // Selection & mouse state
    private TerminalSelection _selection = TerminalSelection.Empty;
    private bool _isSelecting;
    private bool _isAltForceSelecting;
    private DateTime _lastClickTime = DateTime.MinValue;
    private Point _lastClickPos;
    private int _clickStreak;

    // Render scheduling & DEC 2026 anti-flicker state
    private volatile bool _frameDirty = true;
    private bool _forceFullRedraw = true;
    private DateTimeOffset? _syncHoldStartedAt;
    private bool _cursorBlinkOn = true;
    private string _imeCompositionText = string.Empty;

    // Public Engine & State subsystems
    public TerminalBuffer Buffer { get; }
    public VtParser Parser { get; }
    public TerminalActivityStateMachine ActivityState { get; }
    public TerminalDirectoryTracker DirectoryTracker { get; }
    public TerminalSearchEngine SearchEngine { get; } = new();

    // User ergonomics preferences (aligned with macOS + MobaXterm best practices)
    public bool CopyOnSelect { get; set; } = true;
    public bool RightClickPaste { get; set; } = true;
    public bool ConfirmMultilinePaste { get; set; } = true;
    public bool AllowOsc52Clipboard { get; set; } = true;
    public bool AltAsMetaKey { get; set; } = true;

    public int ScrollOffset => _scrollOffset;
    public bool HasNewOutputWhileScrolledBack => _hasNewOutputWhileScrolledBack;
    public bool HasSelection => _selection.IsActive;

    public double TerminalFontSize
    {
        get => _fontSize;
        set
        {
            double clamped = NativeTerminalFontResolver.ClampFontSize(value);
            if (Math.Abs(clamped - _fontSize) > 0.01)
            {
                _fontSize = clamped;
                RebuildTypefacesAndMetrics();
                RecalculateGridSizeAndResize();
                RequestFullRedraw();
                FontSizeChanged?.Invoke(this, _fontSize);
            }
        }
    }

    public TerminalTheme Theme
    {
        get => _theme;
        set
        {
            _theme = value ?? TerminalThemes.SshMonGraphite;
            _brushCache.Clear();
            RequestFullRedraw();
        }
    }

    // Events
    public event EventHandler<byte[]>? UserInputGenerated;
    public event EventHandler<string>? TextCopied;
    public event EventHandler<MultilinePasteEventArgs>? MultilinePasteRequested;
    public event EventHandler<ScrolledBackEventArgs>? ScrolledBackChanged;
    public event EventHandler<TerminalResizedEventArgs>? TerminalResized;
    public event EventHandler<double>? FontSizeChanged;
    public event EventHandler<Osc52ClipboardEventArgs>? Osc52ClipboardWritten;
    public event EventHandler<string>? WindowTitleChanged;
    public event EventHandler<TerminalProgressReport>? ProgressReported;

    public NativeTerminalControl()
    {
        Focusable = true;
        FocusVisualStyle = null;
        AllowDrop = true;
        ClipToBounds = true;
        Cursor = Cursors.IBeam;

        InputMethod.SetIsInputMethodEnabled(this, true);
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(this, TextRenderingMode.ClearType);
        TextOptions.SetTextHintingMode(this, TextHintingMode.Fixed);

        Buffer = new TerminalBuffer(80, 24, TerminalBuffer.DefaultMaxScrollback);
        Parser = new VtParser(Buffer);
        ActivityState = new TerminalActivityStateMachine();
        DirectoryTracker = new TerminalDirectoryTracker();

        WireParserEvents();

        _fontFamily = NativeTerminalFontResolver.ResolveFontFamily(NativeTerminalFontResolver.AutoFontId);
        RebuildTypefacesAndMetrics();

        _visuals = new VisualCollection(this);
        _visuals.Add(_backgroundVisual);
        EnsureRowVisualCount(Buffer.Rows);
        _visuals.Add(_overlayVisual);

        // 60fps coalesced frame render timer
        _renderTimer = new DispatcherTimer(DispatcherPriority.Render)
        {
            Interval = TimeSpan.FromMilliseconds(16)
        };
        _renderTimer.Tick += (_, _) => RenderFrameIfNeeded();
        _renderTimer.Start();

        // Cursor blink timer (~530ms)
        _cursorBlinkTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(530)
        };
        _cursorBlinkTimer.Tick += (_, _) =>
        {
            if (IsKeyboardFocused)
            {
                _cursorBlinkOn = !_cursorBlinkOn;
                RenderOverlayVisual();
            }
        };
        _cursorBlinkTimer.Start();

        // State machine watchdog timer (100ms for 2.2s busy lease & 15s progress timeout)
        _activityTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(100)
        };
        _activityTimer.Tick += (_, _) =>
        {
            bool hasTui = Parser.KittyFlags != KittyKeyboardFlags.None || !Buffer.CursorVisible || Parser.MouseMode != MouseTrackingMode.Off;
            ActivityState.CheckTimers(looksLikeIdlePrompt: LooksLikeIdlePromptBeforeCursor(), hasActiveTuiModes: hasTui);
        };
        _activityTimer.Start();

        // Native IME composition listeners
        TextCompositionManager.AddPreviewTextInputStartHandler(this, OnImeCompositionStart);
        TextCompositionManager.AddPreviewTextInputUpdateHandler(this, OnImeCompositionUpdate);
        TextCompositionManager.AddPreviewTextInputHandler(this, OnImeTextInput);

        Loaded += (_, _) =>
        {
            RebuildTypefacesAndMetrics();
            RecalculateGridSizeAndResize();
            RequestFullRedraw();
        };

        Unloaded += (_, _) =>
        {
            _renderTimer.Stop();
            _cursorBlinkTimer.Stop();
            _activityTimer.Stop();
        };
    }

    protected override int VisualChildrenCount => _visuals.Count;

    protected override Visual GetVisualChild(int index) => _visuals[index];

    public void SetFontFamily(string familyId)
    {
        _fontFamily = NativeTerminalFontResolver.ResolveFontFamily(familyId);
        RebuildTypefacesAndMetrics();
        RecalculateGridSizeAndResize();
        RequestFullRedraw();
    }

    public void AttachTransport(ITerminalTransport transport)
    {
        DetachTransport();
        _transport = transport ?? throw new ArgumentNullException(nameof(transport));
        _transport.DataReceived += OnTransportDataReceived;
        _transport.StatusChanged += OnTransportStatusChanged;

        if (_transport.IsConnected)
        {
            ActivityState.SetStatus(TerminalSessionStatus.Connected);
            _ = _transport.ResizeAsync(Buffer.Columns, Buffer.Rows);
        }
    }

    public void DetachTransport()
    {
        if (_transport is not null)
        {
            _transport.DataReceived -= OnTransportDataReceived;
            _transport.StatusChanged -= OnTransportStatusChanged;
            _transport = null;
        }
    }

    public void Feed(string text)
    {
        if (!string.IsNullOrEmpty(text))
        {
            Feed(Encoding.UTF8.GetBytes(text));
        }
    }

    public void Feed(ReadOnlySpan<byte> data)
    {
        if (data.IsEmpty)
        {
            return;
        }

        long beforeScrollback;
        lock (Buffer.SyncRoot)
        {
            beforeScrollback = Buffer.TotalScrollbackPushed;
        }

        Parser.Feed(data);

        long pushedDelta;
        lock (Buffer.SyncRoot)
        {
            pushedDelta = Buffer.TotalScrollbackPushed - beforeScrollback;
            _lastObservedScrollbackPushed = Buffer.TotalScrollbackPushed;
        }

        ActivityState.HandleOutputBytes(data.Length, Parser.KittyFlags != KittyKeyboardFlags.None);

        if (_scrollOffset > 0 && !Buffer.IsAlternateScreen)
        {
            // Keep viewport anchored on history lines when user is reading scrollback!
            int maxScroll = Buffer.ScrollbackCount;
            _scrollOffset = Math.Clamp(_scrollOffset + (int)pushedDelta, 0, maxScroll);
            if (!_hasNewOutputWhileScrolledBack)
            {
                _hasNewOutputWhileScrolledBack = true;
                Dispatcher.BeginInvoke(() =>
                    ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(_scrollOffset, _hasNewOutputWhileScrolledBack)));
            }
        }

        _frameDirty = true;
    }

    public void ScrollToBottom()
    {
        if (_scrollOffset != 0 || _hasNewOutputWhileScrolledBack)
        {
            _scrollOffset = 0;
            _hasNewOutputWhileScrolledBack = false;
            RequestFullRedraw();
            ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(0, false));
        }
    }

    public void ClearScrollback()
    {
        lock (Buffer.SyncRoot)
        {
            Buffer.ClearScrollback();
        }
        _selection = TerminalSelection.Empty;
        _scrollOffset = 0;
        _hasNewOutputWhileScrolledBack = false;
        ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(0, false));
        RequestFullRedraw();
    }

    public int HighlightSearch(string query, bool caseSensitive = false)
    {
        var matches = SearchEngine.Search(Buffer, query, caseSensitive);
        if (SearchEngine.CurrentMatch is { } match)
        {
            ScrollToAbsoluteRow(match.AbsoluteRow);
        }
        RequestFullRedraw();
        return matches.Count;
    }

    public TerminalSearchMatch? NextMatch()
    {
        var match = SearchEngine.NextMatch();
        if (match.HasValue)
        {
            ScrollToAbsoluteRow(match.Value.AbsoluteRow);
            RequestFullRedraw();
        }
        return match;
    }

    public TerminalSearchMatch? PreviousMatch()
    {
        var match = SearchEngine.PreviousMatch();
        if (match.HasValue)
        {
            ScrollToAbsoluteRow(match.Value.AbsoluteRow);
            RequestFullRedraw();
        }
        return match;
    }

    public void ClearSearch()
    {
        SearchEngine.Clear();
        RequestFullRedraw();
    }

    public void CopySelectionToClipboard()
    {
        string text;
        lock (Buffer.SyncRoot)
        {
            text = Buffer.ExtractText(_selection);
        }

        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        TrySetClipboardText(text);
        TextCopied?.Invoke(this, text);
    }

    public void PasteFromClipboard()
    {
        string? text = TryGetClipboardText();
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        RequestPasteText(text);
    }

    public void RequestPasteText(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        bool isMultiline = text.Contains('\n') || text.Contains('\r');
        if (ConfirmMultilinePaste && isMultiline && MultilinePasteRequested is not null)
        {
            string[] lines = text.Replace("\r\n", "\n", StringComparison.Ordinal).Split('\n');
            string preview = string.Join(" ↵ ", lines.Take(3).Select(l => l.Trim()));
            if (preview.Length > 120)
            {
                preview = preview[..120] + "…";
            }

            var args = new MultilinePasteEventArgs(text, lines.Length, preview, SendConfirmedPaste);
            MultilinePasteRequested.Invoke(this, args);
            return;
        }

        SendConfirmedPaste(text);
    }

    public void SendConfirmedPaste(string text)
    {
        byte[] payload = KittyKeyEncoder.EncodeBracketedPaste(text, Parser.BracketedPasteMode);
        if (payload.Length > 0)
        {
            ScrollToBottom();
            SendInputBytes(payload);
        }
    }

    public void ZoomIn() => TerminalFontSize = _fontSize + 1.0;
    public void ZoomOut() => TerminalFontSize = _fontSize - 1.0;
    public void ResetZoom() => TerminalFontSize = NativeTerminalFontResolver.DefaultFontSize;

    // -------------------------------------------------------------------------
    // Layout & DirectWrite Metrics
    // -------------------------------------------------------------------------

    protected override Size MeasureOverride(Size availableSize)
    {
        double w = double.IsInfinity(availableSize.Width) ? Buffer.Columns * _cellWidth + PaddingHorizontal * 2 : availableSize.Width;
        double h = double.IsInfinity(availableSize.Height) ? Buffer.Rows * _cellHeight + PaddingVertical * 2 : availableSize.Height;
        return new Size(Math.Max(100, w), Math.Max(60, h));
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        base.ArrangeOverride(finalSize);
        RecalculateGridSizeAndResize(finalSize);
        return finalSize;
    }

    private void RebuildTypefacesAndMetrics()
    {
        _regularTypeface = new Typeface(_fontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
        _boldTypeface = new Typeface(_fontFamily, FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
        _italicTypeface = new Typeface(_fontFamily, FontStyles.Italic, FontWeights.Normal, FontStretches.Normal);
        _boldItalicTypeface = new Typeface(_fontFamily, FontStyles.Italic, FontWeights.Bold, FontStretches.Normal);

        _regularTypeface.TryGetGlyphTypeface(out _regularGlyphTypeface);
        _boldTypeface.TryGetGlyphTypeface(out _boldGlyphTypeface);

        double dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        var sample = new FormattedText(
            "MMMMMMMMMM",
            CultureInfo.InvariantCulture,
            FlowDirection.LeftToRight,
            _regularTypeface,
            _fontSize,
            Brushes.White,
            null,
            TextFormattingMode.Display,
            dpi);

        _cellWidth = Math.Max(4.0, Math.Ceiling((sample.WidthIncludingTrailingWhitespace / 10.0) * dpi) / dpi);
        _cellHeight = Math.Max(8.0, Math.Ceiling(sample.Height * LineHeightMultiplier * dpi) / dpi);
        _baselineOffset = Math.Ceiling(sample.Baseline * dpi) / dpi;
    }

    private void RecalculateGridSizeAndResize(Size? explicitSize = null)
    {
        Size size = explicitSize ?? RenderSize;
        if (size.Width <= PaddingHorizontal * 2 || size.Height <= PaddingVertical * 2)
        {
            return;
        }

        int cols = Math.Max(10, (int)Math.Floor((size.Width - PaddingHorizontal * 2) / _cellWidth));
        int rows = Math.Max(3, (int)Math.Floor((size.Height - PaddingVertical * 2) / _cellHeight));

        bool changed;
        lock (Buffer.SyncRoot)
        {
            changed = cols != Buffer.Columns || rows != Buffer.Rows;
            if (changed)
            {
                Buffer.Resize(cols, rows);
            }
        }

        if (changed)
        {
            EnsureRowVisualCount(rows);
            RequestFullRedraw();
            TerminalResized?.Invoke(this, new TerminalResizedEventArgs(cols, rows));
            if (_transport is { IsConnected: true })
            {
                _ = _transport.ResizeAsync(cols, rows);
            }
        }
    }

    private void EnsureRowVisualCount(int rows)
    {
        while (_rowVisuals.Count < rows)
        {
            var dv = new DrawingVisual();
            _rowVisuals.Add(dv);
            // Insert before overlay visual (last element)
            int insertIdx = Math.Max(1, _visuals.Count - 1);
            if (_visuals.Count == 1)
            {
                _visuals.Add(dv);
            }
            else
            {
                _visuals.Insert(insertIdx, dv);
            }
        }

        while (_rowVisuals.Count > rows)
        {
            var last = _rowVisuals[^1];
            _rowVisuals.RemoveAt(_rowVisuals.Count - 1);
            _visuals.Remove(last);
        }
    }

    // -------------------------------------------------------------------------
    // 60fps Dirty-Row DirectWrite Rendering + DEC 2026 Anti-Flicker
    // -------------------------------------------------------------------------

    private void RequestFullRedraw()
    {
        _forceFullRedraw = true;
        _frameDirty = true;
    }

    private void RenderFrameIfNeeded()
    {
        if (!_frameDirty)
        {
            return;
        }

        // DEC 2026 Synchronized Output: defer repaint until `?2026l` (with 200ms safety release)
        if (Parser.SynchronizedOutputActive)
        {
            var now = DateTimeOffset.UtcNow;
            _syncHoldStartedAt ??= now;
            if (now - _syncHoldStartedAt.Value < SyncOutputMaxHold)
            {
                return;
            }
        }
        else
        {
            _syncHoldStartedAt = null;
        }

        _frameDirty = false;
        bool full = _forceFullRedraw;
        _forceFullRedraw = false;

        if (ActualWidth <= 0 || ActualHeight <= 0)
        {
            return;
        }

        if (full)
        {
            RenderBackgroundVisual();
        }

        int rows;
        int cols;
        int scrollbackCount;
        bool[] dirtyMask;
        TerminalLine[] snapshotLines;

        lock (Buffer.SyncRoot)
        {
            rows = Buffer.Rows;
            cols = Buffer.Columns;
            scrollbackCount = Buffer.ScrollbackCount;
            _scrollOffset = Math.Clamp(_scrollOffset, 0, scrollbackCount);

            dirtyMask = new bool[rows];
            Buffer.ConsumeDirtyRows(dirtyMask, out bool allDirty);
            if (full || allDirty || _scrollOffset > 0)
            {
                Array.Fill(dirtyMask, true);
            }

            snapshotLines = new TerminalLine[rows];
            for (int r = 0; r < rows; r++)
            {
                if (dirtyMask[r])
                {
                    snapshotLines[r] = Buffer.GetViewportLine(r, _scrollOffset).Clone();
                }
            }
        }

        EnsureRowVisualCount(rows);
        double dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        int firstVisibleAbsRow = scrollbackCount - _scrollOffset;

        for (int r = 0; r < rows; r++)
        {
            if (dirtyMask[r] && snapshotLines[r] is not null)
            {
                RenderRowVisual(_rowVisuals[r], r, firstVisibleAbsRow + r, snapshotLines[r], cols, dpi);
            }
        }

        RenderOverlayVisual();
    }

    private void RenderBackgroundVisual()
    {
        using var dc = _backgroundVisual.RenderOpen();
        var bgBrush = GetBrush(_theme.BackgroundRgb);
        dc.DrawRectangle(bgBrush, null, new Rect(0, 0, ActualWidth, ActualHeight));
    }

    private void RenderRowVisual(
        DrawingVisual visual,
        int screenRow,
        int absRow,
        TerminalLine line,
        int cols,
        double dpi)
    {
        using var dc = visual.RenderOpen();

        double y = PaddingVertical + screenRow * _cellHeight;
        var cells = line.Cells;
        int limit = Math.Min(cols, cells.Length);
        var activeMatch = SearchEngine.CurrentMatch;
        var allMatches = SearchEngine.Matches;

        // Pass 1: Draw cell backgrounds (batched by contiguous identical brush)
        int col = 0;
        while (col < limit)
        {
            Brush? bgBrush = ResolveCellBackgroundBrush(absRow, col, cells[col].Attributes, activeMatch, allMatches);
            int runStart = col;
            col++;
            while (col < limit)
            {
                Brush? nextBg = ResolveCellBackgroundBrush(absRow, col, cells[col].Attributes, activeMatch, allMatches);
                if (!ReferenceEquals(bgBrush, nextBg))
                {
                    break;
                }
                col++;
            }

            if (bgBrush is not null)
            {
                double x = PaddingHorizontal + runStart * _cellWidth;
                double w = (col - runStart) * _cellWidth;
                dc.DrawRectangle(bgBrush, null, new Rect(x, y, w + 0.25, _cellHeight + 0.25));
            }
        }

        // Pass 2: Draw text runs & decorations (batched by contiguous identical style)
        col = 0;
        while (col < limit)
        {
            ref readonly var cell = ref cells[col];
            if (cell.IsWideContinuation || cell.Attributes.IsInvisible || cell.IsEmptySpace)
            {
                // Still render underline/strikethrough on styled spaces if needed
                if ((cell.Attributes.IsUnderline || cell.Attributes.IsStrikethrough) && !cell.IsWideContinuation)
                {
                    var decBrush = ResolveForegroundBrush(cell.Attributes);
                    DrawCellDecorations(dc, PaddingHorizontal + col * _cellWidth, y, _cellWidth, cell.Attributes, decBrush);
                }
                col++;
                continue;
            }

            // Fast path for contiguous ASCII single-width runs with identical attributes
            if (cell.Width == 1 && cell.Grapheme is null && cell.CodePoint >= 0x21 && cell.CodePoint <= 0x7E)
            {
                var runAttr = cell.Attributes;
                int runStart = col;
                var sb = new StringBuilder(32);
                while (col < limit)
                {
                    ref readonly var c = ref cells[col];
                    if (c.Width != 1 || c.Grapheme is not null || c.CodePoint < 0x20 || c.CodePoint > 0x7E)
                    {
                        break;
                    }
                    if (!SameTextStyle(runAttr, c.Attributes))
                    {
                        break;
                    }
                    sb.Append((char)c.CodePoint);
                    col++;
                }

                string runText = sb.ToString();
                double runX = PaddingHorizontal + runStart * _cellWidth;
                double runWidth = (col - runStart) * _cellWidth;
                var fgBrush = ResolveForegroundBrush(runAttr);
                DrawAsciiRun(dc, runText, runX, y, runAttr, fgBrush, dpi);
                DrawCellDecorations(dc, runX, y, runWidth, runAttr, fgBrush);
                continue;
            }

            // General path for Unicode / CJK / Nerd Font PUA / Emoji / Grapheme clusters (exact cell alignment!)
            var textSb = new StringBuilder(4);
            cell.AppendTo(textSb);
            string glyphText = textSb.ToString();
            int spanCols = cell.Width == 2 ? 2 : 1;
            double gx = PaddingHorizontal + col * _cellWidth;
            var cellFg = ResolveForegroundBrush(cell.Attributes);
            DrawFormattedTextAt(dc, glyphText, gx, y, cell.Attributes, cellFg, dpi);
            DrawCellDecorations(dc, gx, y, spanCols * _cellWidth, cell.Attributes, cellFg);
            col += spanCols;
        }
    }

    private void DrawAsciiRun(
        DrawingContext dc,
        string text,
        double x,
        double y,
        TerminalCellAttributes attrs,
        Brush fgBrush,
        double dpi)
    {
        // Pure DirectWrite GlyphRun with exact fixed advance widths = _cellWidth for zero glyph drift!
        GlyphTypeface? glyphTypeface = (!attrs.IsItalic)
            ? (attrs.IsBold ? _boldGlyphTypeface : _regularGlyphTypeface)
            : null;

        if (glyphTypeface is not null)
        {
            int len = text.Length;
            var glyphIndices = new ushort[len];
            var advances = new double[len];
            bool allMapped = true;

            for (int i = 0; i < len; i++)
            {
                if (!glyphTypeface.CharacterToGlyphMap.TryGetValue(text[i], out ushort glyphIndex))
                {
                    allMapped = false;
                    break;
                }
                glyphIndices[i] = glyphIndex;
                advances[i] = _cellWidth;
            }

            if (allMapped)
            {
                var glyphRun = new GlyphRun(
                    glyphTypeface,
                    bidiLevel: 0,
                    isSideways: false,
                    renderingEmSize: _fontSize,
                    pixelsPerDip: (float)dpi,
                    glyphIndices: glyphIndices,
                    baselineOrigin: new Point(x, y + _baselineOffset),
                    advanceWidths: advances,
                    glyphOffsets: null,
                    characters: null,
                    deviceFontName: null,
                    clusterMap: null,
                    caretStops: null,
                    language: null);
                dc.DrawGlyphRun(fgBrush, glyphRun);
                return;
            }
        }

        DrawFormattedTextAt(dc, text, x, y, attrs, fgBrush, dpi);
    }

    private void DrawFormattedTextAt(
        DrawingContext dc,
        string text,
        double x,
        double y,
        TerminalCellAttributes attrs,
        Brush fgBrush,
        double dpi)
    {
        var typeface = SelectTypeface(attrs);
        var ft = new FormattedText(
            text,
            CultureInfo.InvariantCulture,
            FlowDirection.LeftToRight,
            typeface,
            _fontSize,
            fgBrush,
            null,
            TextFormattingMode.Display,
            dpi);
        dc.DrawText(ft, new Point(x, y));
    }

    private void DrawCellDecorations(
        DrawingContext dc,
        double x,
        double y,
        double width,
        TerminalCellAttributes attrs,
        Brush brush)
    {
        if (attrs.IsUnderline)
        {
            double uy = y + _baselineOffset + 1.5;
            dc.DrawRectangle(brush, null, new Rect(x, uy, width, 1.0));
        }

        if (attrs.IsStrikethrough)
        {
            double sy = y + _cellHeight * 0.52;
            dc.DrawRectangle(brush, null, new Rect(x, sy, width, 1.0));
        }
    }

    private void RenderOverlayVisual()
    {
        using var dc = _overlayVisual.RenderOpen();

        if (_scrollOffset > 0)
        {
            return;
        }

        int cursorX;
        int cursorY;
        bool visible;
        TerminalCursorStyle style;

        lock (Buffer.SyncRoot)
        {
            cursorX = Buffer.CursorX;
            cursorY = Buffer.CursorY;
            visible = Buffer.CursorVisible;
            style = Buffer.CursorStyle;
        }

        double cx = PaddingHorizontal + cursorX * _cellWidth;
        double cy = PaddingVertical + cursorY * _cellHeight;

        if (IsKeyboardFocused)
        {
            Win32ImeHelper.UpdateCursorPosition(this, new Point(cx, cy), _cellHeight);
        }

        // Inline IME composition preview (Chinese Pinyin / Japanese Kana before commit)
        if (!string.IsNullOrEmpty(_imeCompositionText))
        {
            double dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
            var ft = new FormattedText(
                _imeCompositionText,
                CultureInfo.CurrentCulture,
                FlowDirection.LeftToRight,
                _regularTypeface,
                _fontSize,
                GetBrush(_theme.ForegroundRgb),
                null,
                TextFormattingMode.Display,
                dpi);
            var bgRect = new Rect(cx, cy, Math.Max(_cellWidth, ft.WidthIncludingTrailingWhitespace + 2), _cellHeight);
            dc.DrawRectangle(GetBrush(_theme.SelectionRgb, 210), null, bgRect);
            dc.DrawText(ft, new Point(cx + 1, cy));
            dc.DrawRectangle(GetBrush(_theme.CursorRgb), null, new Rect(cx, cy + _cellHeight - 1.5, bgRect.Width, 1.5));
            return;
        }

        if (!visible)
        {
            return;
        }

        var cursorBrush = GetBrush(_theme.CursorRgb);

        if (!IsKeyboardFocused)
        {
            // Unfocused: steady hollow outline box
            var pen = new Pen(cursorBrush, 1.0);
            pen.Freeze();
            dc.DrawRectangle(null, pen, new Rect(cx + 0.5, cy + 0.5, _cellWidth - 1.0, _cellHeight - 1.0));
            return;
        }

        bool isBlinking = style is TerminalCursorStyle.Default or TerminalCursorStyle.BlinkingBar
            or TerminalCursorStyle.BlinkingBlock or TerminalCursorStyle.BlinkingUnderline;
        if (isBlinking && !_cursorBlinkOn)
        {
            return;
        }

        switch (style)
        {
            case TerminalCursorStyle.BlinkingBlock:
            case TerminalCursorStyle.SteadyBlock:
                dc.DrawRectangle(GetBrush(_theme.CursorRgb, 180), null, new Rect(cx, cy, _cellWidth, _cellHeight));
                break;

            case TerminalCursorStyle.BlinkingUnderline:
            case TerminalCursorStyle.SteadyUnderline:
                dc.DrawRectangle(cursorBrush, null, new Rect(cx, cy + _cellHeight - 2.0, _cellWidth, 2.0));
                break;

            default: // BlinkingBar / SteadyBar (2px vertical bar)
                dc.DrawRectangle(cursorBrush, null, new Rect(cx, cy + 1.0, 2.0, _cellHeight - 2.0));
                break;
        }
    }

    private Brush? ResolveCellBackgroundBrush(
        int absRow,
        int col,
        TerminalCellAttributes attrs,
        TerminalSearchMatch? activeMatch,
        IReadOnlyList<TerminalSearchMatch> allMatches)
    {
        if (_selection.Contains(absRow, col))
        {
            return GetBrush(_theme.SelectionRgb, (byte)Math.Round(_theme.SelectionOpacity * 255));
        }

        if (activeMatch.HasValue && activeMatch.Value.Contains(absRow, col))
        {
            return GetBrush(0xF59E0B, 200); // Active search match (bright amber)
        }

        for (int i = 0; i < allMatches.Count; i++)
        {
            if (allMatches[i].Contains(absRow, col))
            {
                return GetBrush(0xF59E0B, 90); // Secondary search match
            }
        }

        if (attrs.IsInverse)
        {
            uint fgRgb = attrs.Foreground.ResolveRgb(_theme.AnsiPalette, _theme.ForegroundRgb, boldAsBright: attrs.IsBold);
            return GetBrush(fgRgb);
        }

        if (attrs.Background.Kind != TerminalColorKind.Default)
        {
            uint bgRgb = attrs.Background.ResolveRgb(_theme.AnsiPalette, _theme.BackgroundRgb);
            return GetBrush(bgRgb);
        }

        return null;
    }

    private Brush ResolveForegroundBrush(TerminalCellAttributes attrs)
    {
        uint rgb = attrs.IsInverse
            ? attrs.Background.ResolveRgb(_theme.AnsiPalette, _theme.BackgroundRgb)
            : attrs.Foreground.ResolveRgb(_theme.AnsiPalette, _theme.ForegroundRgb, boldAsBright: attrs.IsBold);

        byte alpha = attrs.IsDim ? (byte)165 : (byte)255;
        return GetBrush(rgb, alpha);
    }

    private SolidColorBrush GetBrush(uint rgb, byte alpha = 255)
    {
        uint key = ((uint)alpha << 24) | (rgb & 0x00FFFFFF);
        if (!_brushCache.TryGetValue(key, out var brush))
        {
            brush = new SolidColorBrush(TerminalTheme.ToMediaColor(rgb, alpha));
            brush.Freeze();
            if (_brushCache.Count > 512)
            {
                _brushCache.Clear();
            }
            _brushCache[key] = brush;
        }
        return brush;
    }

    private Typeface SelectTypeface(TerminalCellAttributes attrs)
    {
        if (attrs.IsBold && attrs.IsItalic) return _boldItalicTypeface;
        if (attrs.IsBold) return _boldTypeface;
        if (attrs.IsItalic) return _italicTypeface;
        return _regularTypeface;
    }

    private static bool SameTextStyle(TerminalCellAttributes a, TerminalCellAttributes b)
    {
        const TerminalCellFlags mask = TerminalCellFlags.Bold | TerminalCellFlags.Dim |
                                       TerminalCellFlags.Italic | TerminalCellFlags.Underline |
                                       TerminalCellFlags.Inverse | TerminalCellFlags.Strikethrough;
        return a.Foreground == b.Foreground &&
               a.Background == b.Background &&
               (a.Flags & mask) == (b.Flags & mask);
    }

    // -------------------------------------------------------------------------
    // Keyboard, IME, Mouse, Wheel, Copy/Paste & Drag-Drop Interaction
    // -------------------------------------------------------------------------

    protected override void OnGotKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnGotKeyboardFocus(e);
        _cursorBlinkOn = true;
        RenderOverlayVisual();
        if (Parser.FocusReportingMode)
        {
            SendInputBytes("\x1b[I"u8.ToArray());
        }
    }

    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        _imeCompositionText = string.Empty;
        RenderOverlayVisual();
        if (Parser.FocusReportingMode)
        {
            SendInputBytes("\x1b[O"u8.ToArray());
        }
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        base.OnPreviewKeyDown(e);

        var mods = GetCurrentModifiers();
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;

        // Font zoom shortcuts: Ctrl+Plus / Ctrl+Minus / Ctrl+0
        if (mods == TerminalKeyModifiers.Control)
        {
            if (key is Key.OemPlus or Key.Add) { ZoomIn(); e.Handled = true; return; }
            if (key is Key.OemMinus or Key.Subtract) { ZoomOut(); e.Handled = true; return; }
            if (key is Key.D0 or Key.NumPad0) { ResetZoom(); e.Handled = true; return; }
        }

        // Copy / Paste shortcuts: Ctrl+Shift+C / Ctrl+Shift+V
        if (mods == (TerminalKeyModifiers.Control | TerminalKeyModifiers.Shift))
        {
            if (key == Key.C) { CopySelectionToClipboard(); e.Handled = true; return; }
            if (key == Key.V) { PasteFromClipboard(); e.Handled = true; return; }
        }

        // Shift+PageUp / Shift+PageDown local scrollback navigation
        if (mods == TerminalKeyModifiers.Shift && !Buffer.IsAlternateScreen)
        {
            if (key == Key.PageUp) { ScrollByLines(Buffer.Rows - 1); e.Handled = true; return; }
            if (key == Key.PageDown) { ScrollByLines(-(Buffer.Rows - 1)); e.Handled = true; return; }
        }

        // Special VT / Kitty keys (including Shift+Enter!)
        if (TryMapSpecialKey(key, out var special))
        {
            if (special == TerminalSpecialKey.Enter && mods == TerminalKeyModifiers.None)
            {
                RecordSubmittedRowBeforeEnter();
            }

            byte[] seq = KittyKeyEncoder.EncodeSpecialKey(special, mods, Parser.ApplicationCursorKeys, Parser.KittyFlags);
            if (seq.Length > 0)
            {
                ActivityState.HandleUserKeystroke();
                ScrollToBottom();
                SendInputBytes(seq);
                e.Handled = true;
            }
            return;
        }

        // Control+Key combinations (Ctrl+C, Ctrl+D, Ctrl+Z, Ctrl+L, etc.)
        if ((mods & TerminalKeyModifiers.Control) != 0 && TryMapControlKey(key, out char ctrlChar))
        {
            if (ctrlChar == 'C' && mods == TerminalKeyModifiers.Control)
            {
                ActivityState.HandleInterrupt();
            }
            byte[] seq = KittyKeyEncoder.EncodeControlChar(ctrlChar, mods, Parser.KittyFlags);
            if (seq.Length > 0)
            {
                ActivityState.HandleUserKeystroke();
                ScrollToBottom();
                SendInputBytes(seq);
                e.Handled = true;
            }
            return;
        }

        // Alt+Letter Meta prefix
        if (AltAsMetaKey && mods == TerminalKeyModifiers.Alt && key >= Key.A && key <= Key.Z)
        {
            char ch = (char)('a' + (key - Key.A));
            ActivityState.HandleUserKeystroke();
            ScrollToBottom();
            SendInputBytes(new byte[] { 0x1B, (byte)ch });
            e.Handled = true;
        }
    }

    private void OnImeCompositionStart(object sender, TextCompositionEventArgs e)
    {
        _imeCompositionText = e.TextComposition.CompositionText ?? string.Empty;
        RenderOverlayVisual();
    }

    private void OnImeCompositionUpdate(object sender, TextCompositionEventArgs e)
    {
        _imeCompositionText = e.TextComposition.CompositionText ?? string.Empty;
        RenderOverlayVisual();
    }

    private void OnImeTextInput(object sender, TextCompositionEventArgs e)
    {
        _imeCompositionText = string.Empty;
        RenderOverlayVisual();

        string text = e.Text;
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        // Ignore control chars already handled in OnPreviewKeyDown
        if (text.Length == 1 && text[0] < 0x20)
        {
            return;
        }

        ActivityState.HandleUserKeystroke();
        ScrollToBottom();
        SendInputBytes(Encoding.UTF8.GetBytes(text));
        e.Handled = true;
    }

    protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonDown(e);
        Focus();

        Point pos = e.GetPosition(this);
        var (screenRow, col) = HitTestCell(pos);
        bool altHeld = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;

        // AI CLI selection anti-hijack:
        // - On normal screen, ALWAYS allow local text selection (ignore leftover mouse tracking).
        // - On alternate screen, forward mouse events UNLESS user holds Alt+Drag to force selection!
        if (ShouldForwardMouseToPty(altHeld))
        {
            SendSgrMouseEvent(0, col, screenRow, isRelease: false);
            CaptureMouse();
            e.Handled = true;
            return;
        }

        _isAltForceSelecting = Buffer.IsAlternateScreen && altHeld;

        DateTime now = DateTime.UtcNow;
        if ((now - _lastClickTime).TotalMilliseconds <= 450 &&
            Math.Abs(pos.X - _lastClickPos.X) <= 6 &&
            Math.Abs(pos.Y - _lastClickPos.Y) <= 6)
        {
            _clickStreak = (_clickStreak % 3) + 1;
        }
        else
        {
            _clickStreak = 1;
        }
        _lastClickTime = now;
        _lastClickPos = pos;

        int absRow = ScreenToAbsoluteRow(screenRow);
        if (_clickStreak == 2)
        {
            lock (Buffer.SyncRoot) { _selection = Buffer.SelectWordAt(absRow, col); }
            _isSelecting = false;
            if (CopyOnSelect) CopySelectionToClipboard();
            RequestFullRedraw();
        }
        else if (_clickStreak == 3)
        {
            lock (Buffer.SyncRoot) { _selection = Buffer.SelectLineAt(absRow); }
            _isSelecting = false;
            if (CopyOnSelect) CopySelectionToClipboard();
            RequestFullRedraw();
        }
        else
        {
            var pt = new TerminalPoint(absRow, col);
            _selection = new TerminalSelection(pt, pt, TerminalSelectionMode.Character, IsActive: false);
            _isSelecting = true;
            CaptureMouse();
            RequestFullRedraw();
        }

        e.Handled = true;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        base.OnMouseMove(e);
        Point pos = e.GetPosition(this);
        var (screenRow, col) = HitTestCell(pos);

        if (_isSelecting && e.LeftButton == MouseButtonState.Pressed)
        {
            int absRow = ScreenToAbsoluteRow(screenRow);
            var active = new TerminalPoint(absRow, col);
            bool moved = active != _selection.Anchor;
            _selection = new TerminalSelection(_selection.Anchor, active, TerminalSelectionMode.Character, IsActive: moved);
            RequestFullRedraw();
            e.Handled = true;
            return;
        }

        if (ShouldForwardMouseToPty(_isAltForceSelecting) &&
            (Parser.MouseMode == MouseTrackingMode.AnyEvent1003 ||
             (Parser.MouseMode == MouseTrackingMode.ButtonEvent1002 && e.LeftButton == MouseButtonState.Pressed)))
        {
            int code = e.LeftButton == MouseButtonState.Pressed ? 32 : 35;
            SendSgrMouseEvent(code, col, screenRow, isRelease: false);
        }
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonUp(e);
        Point pos = e.GetPosition(this);
        var (screenRow, col) = HitTestCell(pos);

        if (_isSelecting)
        {
            _isSelecting = false;
            _isAltForceSelecting = false;
            ReleaseMouseCapture();
            if (_selection.IsActive && CopyOnSelect)
            {
                CopySelectionToClipboard();
            }
            RequestFullRedraw();
            e.Handled = true;
            return;
        }

        if (ShouldForwardMouseToPty(altHeld: false))
        {
            ReleaseMouseCapture();
            SendSgrMouseEvent(0, col, screenRow, isRelease: true);
            e.Handled = true;
        }
    }

    protected override void OnMouseRightButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseRightButtonDown(e);
        Focus();

        if (RightClickPaste)
        {
            PasteFromClipboard();
            e.Handled = true;
            return;
        }

        ShowNativeContextMenu();
        e.Handled = true;
    }

    protected override void OnMouseWheel(MouseWheelEventArgs e)
    {
        base.OnMouseWheel(e);

        // Ctrl+Wheel adjusts font size (10-22pt)
        if ((Keyboard.Modifiers & ModifierKeys.Control) != 0)
        {
            TerminalFontSize += e.Delta > 0 ? 1.0 : -1.0;
            e.Handled = true;
            return;
        }

        if (Buffer.IsAlternateScreen)
        {
            if (Parser.MouseMode != MouseTrackingMode.Off)
            {
                var (row, col) = HitTestCell(e.GetPosition(this));
                int btn = e.Delta > 0 ? 64 : 65;
                SendSgrMouseEvent(btn, col, row, isRelease: false);
            }
            else
            {
                // In alt-screen TUIs without mouse tracking (e.g. less/man), translate wheel to Up/Down arrows
                var key = e.Delta > 0 ? TerminalSpecialKey.Up : TerminalSpecialKey.Down;
                byte[] seq = KittyKeyEncoder.EncodeSpecialKey(key, TerminalKeyModifiers.None, Parser.ApplicationCursorKeys, Parser.KittyFlags);
                for (int i = 0; i < ScrollLinesPerWheelNotch; i++)
                {
                    SendInputBytes(seq);
                }
            }
            e.Handled = true;
            return;
        }

        int deltaLines = e.Delta > 0 ? ScrollLinesPerWheelNotch : -ScrollLinesPerWheelNotch;
        ScrollByLines(deltaLines);
        e.Handled = true;
    }

    protected override void OnDragOver(DragEventArgs e)
    {
        base.OnDragOver(e);
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    protected override void OnDrop(DragEventArgs e)
    {
        base.OnDrop(e);
        if (!e.Data.GetDataPresent(DataFormats.FileDrop))
        {
            return;
        }

        if (e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
        {
            string escaped = string.Join(' ', files.Select(TerminalDirectoryTracker.ShellEscapePath));
            ScrollToBottom();
            SendInputBytes(Encoding.UTF8.GetBytes(escaped + " "));
            Focus();
            e.Handled = true;
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private void WireParserEvents()
    {
        Parser.BellReceived += (_, _) => ActivityState.HandleBell();

        Parser.TitleChanged += (_, e) =>
        {
            string dirBase = TerminalTitleResolver.GetLastPathComponent(DirectoryTracker.CurrentDirectory);
            ActivityState.HandleOscTitle(e.OscCode, e.Title, Parser.KittyFlags != KittyKeyboardFlags.None, dirBase);
            Dispatcher.BeginInvoke(() => WindowTitleChanged?.Invoke(this, e.Title));
        };

        Parser.DirectoryReported += (_, uri) => DirectoryTracker.HandleOsc7(uri);

        Parser.SemanticPromptReceived += (_, e) => ActivityState.HandleOsc133(e.Payload);

        Parser.ProgressReported += (_, report) =>
        {
            ActivityState.HandleOsc9Progress(report);
            Dispatcher.BeginInvoke(() => ProgressReported?.Invoke(this, report));
        };

        Parser.AlternateScreenChanged += (_, isAlt) =>
        {
            ActivityState.HandleAlternateScreenChanged(isAlt, Parser.KittyFlags != KittyKeyboardFlags.None);
            _selection = TerminalSelection.Empty;
            if (isAlt)
            {
                _scrollOffset = 0;
                _hasNewOutputWhileScrolledBack = false;
            }
            RequestFullRedraw();
        };

        Parser.SynchronizedOutputChanged += (_, active) =>
        {
            ActivityState.HandleSynchronizedOutputChanged(active);
            if (!active)
            {
                _syncHoldStartedAt = null;
                _frameDirty = true;
            }
        };

        Parser.Osc52ClipboardWriteRequested += (_, e) =>
        {
            if (!AllowOsc52Clipboard || e.DecodedByteCount > VtParser.MaxOsc52DecodedBytes)
            {
                return;
            }
            Dispatcher.BeginInvoke(() =>
            {
                TrySetClipboardText(e.Text);
                Osc52ClipboardWritten?.Invoke(this, e);
                TextCopied?.Invoke(this, e.Text);
            });
        };

        Parser.ResponseGenerated += (_, replyBytes) => SendInputBytes(replyBytes);
    }

    private void OnTransportDataReceived(object? sender, ReadOnlyMemory<byte> data)
    {
        Feed(data.Span);
    }

    private void OnTransportStatusChanged(object? sender, TerminalTransportStatusChangedEventArgs e)
    {
        var mapped = e.Status switch
        {
            TerminalTransportStatus.Connecting => TerminalSessionStatus.Connecting,
            TerminalTransportStatus.Reconnecting => TerminalSessionStatus.Connecting,
            TerminalTransportStatus.Connected => TerminalSessionStatus.Connected,
            TerminalTransportStatus.Failed => TerminalSessionStatus.Failed,
            TerminalTransportStatus.Ended => TerminalSessionStatus.Ended,
            _ => TerminalSessionStatus.Idle
        };
        ActivityState.SetStatus(mapped);
    }

    private void SendInputBytes(byte[] data)
    {
        if (data.Length == 0)
        {
            return;
        }

        UserInputGenerated?.Invoke(this, data);
        if (_transport is { IsConnected: true } t)
        {
            _ = t.SendAsync(data);
        }
    }

    private bool ShouldForwardMouseToPty(bool altHeld)
        => Buffer.IsAlternateScreen && Parser.MouseMode != MouseTrackingMode.Off && !altHeld;

    private void SendSgrMouseEvent(int buttonCode, int colZeroBased, int rowZeroBased, bool isRelease)
    {
        if (!Parser.SgrMouseMode)
        {
            return;
        }
        byte[] seq = KittyKeyEncoder.EncodeSgrMouse(buttonCode, colZeroBased + 1, rowZeroBased + 1, isRelease);
        SendInputBytes(seq);
    }

    private (int ScreenRow, int Col) HitTestCell(Point p)
    {
        int col = Math.Clamp((int)Math.Floor((p.X - PaddingHorizontal) / _cellWidth), 0, Math.Max(0, Buffer.Columns - 1));
        int row = Math.Clamp((int)Math.Floor((p.Y - PaddingVertical) / _cellHeight), 0, Math.Max(0, Buffer.Rows - 1));
        return (row, col);
    }

    private int ScreenToAbsoluteRow(int screenRow)
    {
        lock (Buffer.SyncRoot)
        {
            return Math.Clamp(Buffer.ScrollbackCount - _scrollOffset + screenRow, 0, Math.Max(0, Buffer.TotalLines - 1));
        }
    }

    private void ScrollByLines(int deltaUp)
    {
        int maxScroll;
        lock (Buffer.SyncRoot)
        {
            maxScroll = Buffer.ScrollbackCount;
        }

        int next = Math.Clamp(_scrollOffset + deltaUp, 0, maxScroll);
        if (next != _scrollOffset)
        {
            _scrollOffset = next;
            if (_scrollOffset == 0)
            {
                _hasNewOutputWhileScrolledBack = false;
            }
            RequestFullRedraw();
            ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(_scrollOffset, _hasNewOutputWhileScrolledBack));
        }
    }

    private void ScrollToAbsoluteRow(int absRow)
    {
        lock (Buffer.SyncRoot)
        {
            int sb = Buffer.ScrollbackCount;
            int desiredTop = Math.Clamp(absRow - Buffer.Rows / 2, 0, sb);
            _scrollOffset = Math.Clamp(sb - desiredTop, 0, sb);
            if (_scrollOffset == 0)
            {
                _hasNewOutputWhileScrolledBack = false;
            }
        }
        ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(_scrollOffset, _hasNewOutputWhileScrolledBack));
    }

    private void RecordSubmittedRowBeforeEnter()
    {
        string rowText;
        lock (Buffer.SyncRoot)
        {
            rowText = Buffer.GetScreenLine(Buffer.CursorY).ToPlainText(trimRight: true);
        }

        if (!string.IsNullOrWhiteSpace(rowText))
        {
            ActivityState.HandleCommandSubmitted(rowText);
            if (!Buffer.IsAlternateScreen)
            {
                DirectoryTracker.HandleCommandSubmitted(rowText);
                DirectoryTracker.HandlePromptLine(rowText);
            }
        }
    }

    private bool LooksLikeIdlePromptBeforeCursor()
    {
        lock (Buffer.SyncRoot)
        {
            if (Buffer.IsAlternateScreen || Buffer.CursorX <= 0)
            {
                return false;
            }
            string row = Buffer.GetScreenLine(Buffer.CursorY).ToPlainText(trimRight: false);
            string prefix = row.Length > Buffer.CursorX ? row[..Buffer.CursorX].TrimEnd() : row.TrimEnd();
            if (prefix.Length == 0)
            {
                return false;
            }
            char last = prefix[^1];
            return last is '$' or '#' or '%' or '❯' or '➜' or '>' or 'λ' or '›';
        }
    }

    private void ShowNativeContextMenu()
    {
        var menu = new ContextMenu();

        var copyItem = new MenuItem { Header = "复制选中文本 (Ctrl+Shift+C)", IsEnabled = HasSelection };
        copyItem.Click += (_, _) => CopySelectionToClipboard();
        menu.Items.Add(copyItem);

        var pasteItem = new MenuItem { Header = "粘贴 (Ctrl+Shift+V)" };
        pasteItem.Click += (_, _) => PasteFromClipboard();
        menu.Items.Add(pasteItem);

        menu.Items.Add(new Separator());

        var clearItem = new MenuItem { Header = "清空回滚缓冲" };
        clearItem.Click += (_, _) => ClearScrollback();
        menu.Items.Add(clearItem);

        var resetZoomItem = new MenuItem { Header = $"恢复默认字号 ({NativeTerminalFontResolver.DefaultFontSize:0}pt)" };
        resetZoomItem.Click += (_, _) => ResetZoom();
        menu.Items.Add(resetZoomItem);

        menu.PlacementTarget = this;
        menu.IsOpen = true;
    }

    private static TerminalKeyModifiers GetCurrentModifiers()
    {
        var mods = TerminalKeyModifiers.None;
        var k = Keyboard.Modifiers;
        if ((k & ModifierKeys.Shift) != 0) mods |= TerminalKeyModifiers.Shift;
        if ((k & ModifierKeys.Alt) != 0) mods |= TerminalKeyModifiers.Alt;
        if ((k & ModifierKeys.Control) != 0) mods |= TerminalKeyModifiers.Control;
        return mods;
    }

    private static bool TryMapSpecialKey(Key key, out TerminalSpecialKey special)
    {
        special = key switch
        {
            Key.Enter => TerminalSpecialKey.Enter,
            Key.Tab => TerminalSpecialKey.Tab,
            Key.Back => TerminalSpecialKey.Backspace,
            Key.Escape => TerminalSpecialKey.Escape,
            Key.Up => TerminalSpecialKey.Up,
            Key.Down => TerminalSpecialKey.Down,
            Key.Left => TerminalSpecialKey.Left,
            Key.Right => TerminalSpecialKey.Right,
            Key.Home => TerminalSpecialKey.Home,
            Key.End => TerminalSpecialKey.End,
            Key.Insert => TerminalSpecialKey.Insert,
            Key.Delete => TerminalSpecialKey.Delete,
            Key.PageUp => TerminalSpecialKey.PageUp,
            Key.PageDown => TerminalSpecialKey.PageDown,
            Key.F1 => TerminalSpecialKey.F1,
            Key.F2 => TerminalSpecialKey.F2,
            Key.F3 => TerminalSpecialKey.F3,
            Key.F4 => TerminalSpecialKey.F4,
            Key.F5 => TerminalSpecialKey.F5,
            Key.F6 => TerminalSpecialKey.F6,
            Key.F7 => TerminalSpecialKey.F7,
            Key.F8 => TerminalSpecialKey.F8,
            Key.F9 => TerminalSpecialKey.F9,
            Key.F10 => TerminalSpecialKey.F10,
            Key.F11 => TerminalSpecialKey.F11,
            Key.F12 => TerminalSpecialKey.F12,
            _ => (TerminalSpecialKey)(-1)
        };
        return (int)special >= 0;
    }

    private static bool TryMapControlKey(Key key, out char ctrlChar)
    {
        if (key >= Key.A && key <= Key.Z)
        {
            ctrlChar = (char)('A' + (key - Key.A));
            return true;
        }
        ctrlChar = key switch
        {
            Key.OemOpenBrackets => '[',
            Key.OemPipe => '\\',
            Key.OemCloseBrackets => ']',
            Key.D6 => '^',
            Key.OemMinus => '_',
            Key.Space => ' ',
            _ => '\0'
        };
        return ctrlChar != '\0';
    }

    private static void TrySetClipboardText(string text)
    {
        try { Clipboard.SetText(text); } catch { }
    }

    private static string? TryGetClipboardText()
    {
        try { return Clipboard.ContainsText() ? Clipboard.GetText() : null; } catch { return null; }
    }
}
