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
    private const int MaxBrushCacheEntries = 4096;
    private static readonly TimeSpan SyncOutputMaxHold = TimeSpan.FromMilliseconds(200);
    private static readonly TimeSpan TransportResizeDebounce = TimeSpan.FromMilliseconds(40);

    private readonly VisualCollection _visuals;
    private readonly DrawingVisual _backgroundVisual = new();
    private readonly DrawingVisual _overlayVisual = new();
    private readonly List<DrawingVisual> _rowVisuals = new();

    private readonly Dictionary<uint, SolidColorBrush> _brushCache = new();
    private readonly Dictionary<int, double[]> _uniformAdvancesCache = new();
    private readonly StringBuilder _asciiRunScratch = new(128);
    private readonly StringBuilder _glyphScratch = new(8);
    private readonly DispatcherTimer _renderTimer;
    private readonly DispatcherTimer _cursorBlinkTimer;
    private readonly DispatcherTimer _activityTimer;
    private readonly DispatcherTimer _resizeDebounceTimer;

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

    // Viewport & scrollback state (guarded under Buffer.SyncRoot)
    private int _scrollOffset;
    private bool _hasNewOutputWhileScrolledBack;
    private long _lastObservedScrollbackPushed;
    private int _scrollNotifyPending;

    // Selection & mouse state (_selection guarded under Buffer.SyncRoot)
    private TerminalSelection _selection = TerminalSelection.Empty;
    private bool _isSelecting;
    private bool _isAltForceSelecting;
    private int _capturedPtyMouseButton = -1;
    private DateTime _lastClickTime = DateTime.MinValue;
    private Point _lastClickPos;
    private int _clickStreak;

    // Render scheduling, reusable scratch buffers & DEC 2026 anti-flicker state
    private volatile bool _frameDirty = true;
    private volatile bool _forceFullRedraw = true;
    private long _syncHoldStartedAtTicks;
    private bool _cursorBlinkOn = true;
    private string _imeCompositionText = string.Empty;

    private bool[] _dirtyMaskScratch = Array.Empty<bool>();
    private TerminalLine?[] _snapshotLinesScratch = Array.Empty<TerminalLine?>();
    private int[] _renderedRowAbsIndices = Array.Empty<int>();
    private int[] _renderedRowVersions = Array.Empty<int>();
    private TerminalLine?[] _renderedRowLines = Array.Empty<TerminalLine?>();
    private ushort[] _glyphIndicesScratch = new ushort[128];

    // Debounced transport resize state
    private int _pendingResizeCols;
    private int _pendingResizeRows;
    private bool _hasPendingTransportResize;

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

    public int ScrollOffset
    {
        get { lock (Buffer.SyncRoot) { return _scrollOffset; } }
    }

    public int ScrollbackCount
    {
        get { lock (Buffer.SyncRoot) { return Buffer.ScrollbackCount; } }
    }

    public int ViewportRows
    {
        get { lock (Buffer.SyncRoot) { return Buffer.Rows; } }
    }

    public bool HasNewOutputWhileScrolledBack
    {
        get { lock (Buffer.SyncRoot) { return _hasNewOutputWhileScrolledBack; } }
    }

    public bool HasSelection
    {
        get { lock (Buffer.SyncRoot) { return _selection.IsActive; } }
    }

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

        // 60fps coalesced frame render timer (started on Loaded, paused when hidden, stopped on Unloaded)
        _renderTimer = new DispatcherTimer(DispatcherPriority.Render)
        {
            Interval = TimeSpan.FromMilliseconds(16)
        };
        _renderTimer.Tick += (_, _) => RenderFrameIfNeeded();

        // Cursor blink timer (~530ms; skips steady cursor styles)
        _cursorBlinkTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(530)
        };
        _cursorBlinkTimer.Tick += (_, _) => OnCursorBlinkTick();

        // State machine watchdog timer (100ms for 2.2s busy lease & 15s progress timeout)
        _activityTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromMilliseconds(100)
        };
        _activityTimer.Tick += (_, _) =>
        {
            bool cursorHidden;
            lock (Buffer.SyncRoot)
            {
                cursorHidden = !Buffer.CursorVisible;
            }
            bool hasTui = Parser.KittyFlags != KittyKeyboardFlags.None || cursorHidden || Parser.MouseMode != MouseTrackingMode.Off;
            ActivityState.CheckTimers(looksLikeIdlePrompt: LooksLikeIdlePromptBeforeCursor(), hasActiveTuiModes: hasTui);
        };

        // Debounced transport window-change timer (~40ms) to avoid spamming SSH PTY resizes during window drag
        _resizeDebounceTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TransportResizeDebounce
        };
        _resizeDebounceTimer.Tick += (_, _) => FlushPendingTransportResize();

        // Native IME composition listeners
        TextCompositionManager.AddPreviewTextInputStartHandler(this, OnImeCompositionStart);
        TextCompositionManager.AddPreviewTextInputUpdateHandler(this, OnImeCompositionUpdate);
        TextCompositionManager.AddPreviewTextInputHandler(this, OnImeTextInput);

        Loaded += (_, _) =>
        {
            RebuildTypefacesAndMetrics();
            RecalculateGridSizeAndResize();
            StartTimersIfNeeded();
            RequestFullRedraw();
        };

        Unloaded += (_, _) =>
        {
            StopTimers();
            Array.Clear(_renderedRowLines, 0, _renderedRowLines.Length);
            Array.Clear(_snapshotLinesScratch, 0, _snapshotLinesScratch.Length);
        };

        IsVisibleChanged += (_, e) =>
        {
            if (e.NewValue is true)
            {
                if (IsLoaded)
                {
                    StartTimersIfNeeded();
                }
                RequestFullRedraw();
            }
            else
            {
                _renderTimer.Stop();
                _cursorBlinkTimer.Stop();
            }
        };
    }

    private void StartTimersIfNeeded()
    {
        if (!_activityTimer.IsEnabled)
        {
            _activityTimer.Start();
        }
        if (IsVisible)
        {
            if (!_renderTimer.IsEnabled)
            {
                _renderTimer.Start();
            }
            if (!_cursorBlinkTimer.IsEnabled)
            {
                _cursorBlinkTimer.Start();
            }
        }
    }

    private void StopTimers()
    {
        _renderTimer.Stop();
        _cursorBlinkTimer.Stop();
        _activityTimer.Stop();
        _resizeDebounceTimer.Stop();
    }

    private void OnCursorBlinkTick()
    {
        if (!IsKeyboardFocused || !IsVisible || !string.IsNullOrEmpty(_imeCompositionText))
        {
            return;
        }

        TerminalCursorStyle style;
        bool visible;
        int scrollOffset;
        lock (Buffer.SyncRoot)
        {
            style = Buffer.CursorStyle;
            visible = Buffer.CursorVisible;
            scrollOffset = _scrollOffset;
        }

        if (!visible || scrollOffset > 0 || !IsBlinkingCursorStyle(style))
        {
            return;
        }

        _cursorBlinkOn = !_cursorBlinkOn;
        RenderOverlayVisual();
    }

    private static bool IsBlinkingCursorStyle(TerminalCursorStyle style)
        => style is TerminalCursorStyle.Default or TerminalCursorStyle.BlinkingBar
            or TerminalCursorStyle.BlinkingBlock or TerminalCursorStyle.BlinkingUnderline;

    private void FlushPendingTransportResize()
    {
        _resizeDebounceTimer.Stop();
        if (!_hasPendingTransportResize)
        {
            return;
        }
        _hasPendingTransportResize = false;
        if (_transport is { IsConnected: true } transport)
        {
            _ = transport.ResizeAsync(_pendingResizeCols, _pendingResizeRows);
        }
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
            int cols, rows;
            lock (Buffer.SyncRoot)
            {
                cols = Buffer.Columns;
                rows = Buffer.Rows;
            }
            _hasPendingTransportResize = false;
            _ = _transport.ResizeAsync(cols, rows);
        }
    }

    public void DetachTransport()
    {
        _hasPendingTransportResize = false;
        _resizeDebounceTimer.Stop();
        if (_transport is not null)
        {
            _transport.DataReceived -= OnTransportDataReceived;
            _transport.StatusChanged -= OnTransportStatusChanged;
            _transport = null;
        }
    }

    /// <summary>
    /// Sends raw protocol reply bytes directly to this terminal's transport WITHOUT raising
    /// <see cref="UserInputGenerated"/>, preventing automatic terminal responses (DSR/DA1/CPR/Focus)
    /// from echoing into other tabs when Broadcast Mode is active.
    /// </summary>
    public void SendTransportBytesOnly(byte[] data)
    {
        if (data is null || data.Length == 0)
        {
            return;
        }

        if (_transport is { IsConnected: true } t)
        {
            _ = t.SendAsync(data);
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

        bool notifyScrollChanged = false;
        int notifyOffset = 0;
        bool notifyHasNew = false;

        lock (Buffer.SyncRoot)
        {
            long pushedDelta = Buffer.TotalScrollbackPushed - beforeScrollback;
            _lastObservedScrollbackPushed = Buffer.TotalScrollbackPushed;

            if (_scrollOffset > 0 && !Buffer.IsAlternateScreen)
            {
                // Keep viewport anchored on history lines when user is reading scrollback!
                int maxScroll = Buffer.ScrollbackCount;
                int prevOffset = _scrollOffset;
                bool prevHasNew = _hasNewOutputWhileScrolledBack;
                _scrollOffset = Math.Clamp(_scrollOffset + (int)pushedDelta, 0, maxScroll);
                _hasNewOutputWhileScrolledBack = true;

                if (_scrollOffset != prevOffset || !prevHasNew)
                {
                    notifyScrollChanged = true;
                    notifyOffset = _scrollOffset;
                    notifyHasNew = _hasNewOutputWhileScrolledBack;
                }
            }
        }

        ActivityState.HandleOutputBytes(data.Length, Parser.KittyFlags != KittyKeyboardFlags.None);

        if (notifyScrollChanged)
        {
            RaiseScrolledBackChangedOnUi(notifyOffset, notifyHasNew);
        }

        _frameDirty = true;
    }

    public void ScrollToBottom()
    {
        ScrollToOffset(0);
    }

    public void ScrollToOffset(int offset)
    {
        int nextOffset;
        bool hasNewOutput;
        bool changed;
        lock (Buffer.SyncRoot)
        {
            int maxScroll = Buffer.ScrollbackCount;
            nextOffset = Math.Clamp(offset, 0, maxScroll);
            changed = nextOffset != _scrollOffset || (nextOffset == 0 && _hasNewOutputWhileScrolledBack);
            _scrollOffset = nextOffset;
            if (_scrollOffset == 0)
            {
                _hasNewOutputWhileScrolledBack = false;
            }
            hasNewOutput = _hasNewOutputWhileScrolledBack;
        }

        if (changed)
        {
            _frameDirty = true;
            RaiseScrolledBackChangedOnUi(nextOffset, hasNewOutput);
        }
    }

    public void ClearScrollback()
    {
        lock (Buffer.SyncRoot)
        {
            Buffer.ClearScrollback();
            _selection = TerminalSelection.Empty;
            _scrollOffset = 0;
            _hasNewOutputWhileScrolledBack = false;
        }
        Array.Clear(_renderedRowLines, 0, _renderedRowLines.Length);
        RaiseScrolledBackChangedOnUi(0, false);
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
        int cols, rows;
        lock (Buffer.SyncRoot)
        {
            cols = Buffer.Columns;
            rows = Buffer.Rows;
        }
        double w = double.IsInfinity(availableSize.Width) ? cols * _cellWidth + PaddingHorizontal * 2 : availableSize.Width;
        double h = double.IsInfinity(availableSize.Height) ? rows * _cellHeight + PaddingVertical * 2 : availableSize.Height;
        return new Size(Math.Max(100, w), Math.Max(60, h));
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        base.ArrangeOverride(finalSize);
        RecalculateGridSizeAndResize(finalSize);
        return finalSize;
    }

    protected override void OnDpiChanged(DpiScale oldDpi, DpiScale newDpi)
    {
        base.OnDpiChanged(oldDpi, newDpi);
        Win32ImeHelper.ResetCache();
        RebuildTypefacesAndMetrics();
        RecalculateGridSizeAndResize();
        RequestFullRedraw();
    }

    private void RebuildTypefacesAndMetrics()
    {
        _regularTypeface = new Typeface(_fontFamily, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal);
        _boldTypeface = new Typeface(_fontFamily, FontStyles.Normal, FontWeights.Bold, FontStretches.Normal);
        _italicTypeface = new Typeface(_fontFamily, FontStyles.Italic, FontWeights.Normal, FontStretches.Normal);
        _boldItalicTypeface = new Typeface(_fontFamily, FontStyles.Italic, FontWeights.Bold, FontStretches.Normal);

        _regularGlyphTypeface = NativeTerminalFontResolver.TryResolveGlyphTypeface(_fontFamily, FontStyles.Normal, FontWeights.Normal);
        _boldGlyphTypeface = NativeTerminalFontResolver.TryResolveGlyphTypeface(_fontFamily, FontStyles.Normal, FontWeights.Bold);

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
        _uniformAdvancesCache.Clear();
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
                _pendingResizeCols = cols;
                _pendingResizeRows = rows;
                _hasPendingTransportResize = true;
                _resizeDebounceTimer.Stop();
                _resizeDebounceTimer.Start();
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
        if (!_frameDirty || !IsVisible)
        {
            return;
        }

        // DEC 2026 Synchronized Output: defer repaint until `?2026l` (with 200ms safety release)
        if (Parser.SynchronizedOutputActive)
        {
            long nowTicks = DateTimeOffset.UtcNow.UtcTicks;
            long startedTicks = Interlocked.CompareExchange(ref _syncHoldStartedAtTicks, nowTicks, 0);
            if (startedTicks == 0)
            {
                startedTicks = nowTicks;
            }
            if (nowTicks - startedTicks < SyncOutputMaxHold.Ticks)
            {
                return;
            }
        }
        else
        {
            Interlocked.Exchange(ref _syncHoldStartedAtTicks, 0);
        }

        _frameDirty = false;
        bool full = _forceFullRedraw;
        _forceFullRedraw = false;

        if (ActualWidth <= 0 || ActualHeight <= 0)
        {
            return;
        }

        // Cap brush cache only between frames so mid-row ReferenceEquals background batching never breaks
        if (_brushCache.Count > MaxBrushCacheEntries)
        {
            _brushCache.Clear();
        }

        if (full)
        {
            RenderBackgroundVisual();
        }

        int rows;
        int cols;
        int scrollbackCount;
        int currentScrollOffset;
        TerminalSelection selectionSnapshot;

        lock (Buffer.SyncRoot)
        {
            rows = Buffer.Rows;
            cols = Buffer.Columns;
            scrollbackCount = Buffer.ScrollbackCount;
            _scrollOffset = Math.Clamp(_scrollOffset, 0, scrollbackCount);
            currentScrollOffset = _scrollOffset;
            selectionSnapshot = _selection;

            EnsureRenderScratchCapacity(rows);

            Buffer.ConsumeDirtyRows(_dirtyMaskScratch.AsSpan(0, rows), out bool allDirty);

            int firstVisibleAbs = scrollbackCount - currentScrollOffset;
            if (full)
            {
                Array.Fill(_renderedRowAbsIndices, -1, 0, rows);
            }

            for (int r = 0; r < rows; r++)
            {
                var line = Buffer.GetViewportLine(r, currentScrollOffset);
                int absRow = firstVisibleAbs + r;
                bool cacheMismatch = _renderedRowAbsIndices[r] != absRow
                    || _renderedRowVersions[r] != line.Version
                    || !ReferenceEquals(_renderedRowLines[r], line);

                bool shouldRender;
                if (full)
                {
                    shouldRender = true;
                }
                else if (currentScrollOffset > 0)
                {
                    // When scrolled back, only redraw rows whose visible line actually changed (avoid full-screen redraws)
                    shouldRender = cacheMismatch;
                }
                else
                {
                    shouldRender = allDirty || _dirtyMaskScratch[r] || cacheMismatch;
                }

                _dirtyMaskScratch[r] = shouldRender;
                if (shouldRender)
                {
                    _snapshotLinesScratch[r] = line.Clone();
                    _renderedRowAbsIndices[r] = absRow;
                    _renderedRowVersions[r] = line.Version;
                    _renderedRowLines[r] = line;
                }
                else
                {
                    _snapshotLinesScratch[r] = null;
                }
            }
        }

        EnsureRowVisualCount(rows);
        double dpi = VisualTreeHelper.GetDpi(this).PixelsPerDip;
        int firstVisibleAbsRow = scrollbackCount - currentScrollOffset;

        for (int r = 0; r < rows; r++)
        {
            if (_dirtyMaskScratch[r] && _snapshotLinesScratch[r] is { } snapshotLine)
            {
                RenderRowVisual(_rowVisuals[r], r, firstVisibleAbsRow + r, snapshotLine, cols, dpi, in selectionSnapshot);
                _snapshotLinesScratch[r] = null;
            }
        }

        RenderOverlayVisual();
    }

    private void EnsureRenderScratchCapacity(int rows)
    {
        if (_dirtyMaskScratch.Length < rows)
        {
            _dirtyMaskScratch = new bool[rows];
        }
        if (_snapshotLinesScratch.Length < rows)
        {
            _snapshotLinesScratch = new TerminalLine?[rows];
        }
        if (_renderedRowAbsIndices.Length != rows)
        {
            _renderedRowAbsIndices = new int[rows];
            Array.Fill(_renderedRowAbsIndices, -1);
            _renderedRowVersions = new int[rows];
            _renderedRowLines = new TerminalLine?[rows];
        }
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
        double dpi,
        in TerminalSelection selection)
    {
        using var dc = visual.RenderOpen();

        double y = PaddingVertical + screenRow * _cellHeight;
        var cells = line.Cells;
        int limit = Math.Min(cols, cells.Length);
        var activeMatch = SearchEngine.CurrentMatch;
        var allMatches = SearchEngine.Matches;
        FindRowMatchRange(allMatches, absRow, out int rowMatchStart, out int rowMatchEnd);

        // Pass 1: Draw cell backgrounds (batched by contiguous identical brush)
        int col = 0;
        while (col < limit)
        {
            Brush? bgBrush = ResolveCellBackgroundBrush(
                absRow, col, cells[col].Attributes, in selection, activeMatch, allMatches, rowMatchStart, rowMatchEnd);
            int runStart = col;
            col++;
            while (col < limit)
            {
                Brush? nextBg = ResolveCellBackgroundBrush(
                    absRow, col, cells[col].Attributes, in selection, activeMatch, allMatches, rowMatchStart, rowMatchEnd);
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
                if ((cell.Attributes.IsUnderline || cell.Attributes.IsStrikethrough) && !cell.IsWideContinuation && !cell.Attributes.IsInvisible)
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
                _asciiRunScratch.Clear();
                while (col < limit)
                {
                    ref readonly var c = ref cells[col];
                    if (c.Width != 1 || c.Grapheme is not null || c.Attributes.IsInvisible || c.CodePoint < 0x20 || c.CodePoint > 0x7E)
                    {
                        break;
                    }
                    if (!SameTextStyle(runAttr, c.Attributes))
                    {
                        break;
                    }
                    _asciiRunScratch.Append((char)c.CodePoint);
                    col++;
                }

                string runText = _asciiRunScratch.ToString();
                double runX = PaddingHorizontal + runStart * _cellWidth;
                double runWidth = (col - runStart) * _cellWidth;
                var fgBrush = ResolveForegroundBrush(runAttr);
                DrawAsciiRun(dc, runText, runX, y, runAttr, fgBrush, dpi);
                DrawCellDecorations(dc, runX, y, runWidth, runAttr, fgBrush);
                continue;
            }

            // General path for Unicode / CJK / Nerd Font PUA / Emoji / Grapheme clusters (exact cell alignment!)
            _glyphScratch.Clear();
            cell.AppendTo(_glyphScratch);
            string glyphText = _glyphScratch.ToString();
            int spanCols = cell.Width == 2 ? 2 : 1;
            double gx = PaddingHorizontal + col * _cellWidth;
            var cellFg = ResolveForegroundBrush(cell.Attributes);
            DrawFormattedTextAt(dc, glyphText, gx, y, spanCols, cell.Attributes, cellFg, dpi);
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
            if (_glyphIndicesScratch.Length < len)
            {
                _glyphIndicesScratch = new ushort[Math.Max(len, _glyphIndicesScratch.Length * 2)];
            }

            bool allMapped = true;
            for (int i = 0; i < len; i++)
            {
                if (!glyphTypeface.CharacterToGlyphMap.TryGetValue(text[i], out ushort glyphIndex))
                {
                    allMapped = false;
                    break;
                }
                _glyphIndicesScratch[i] = glyphIndex;
            }

            if (allMapped)
            {
                ushort[] glyphIndices = _glyphIndicesScratch.AsSpan(0, len).ToArray();
                double[] advances = GetUniformAdvances(len);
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

        DrawFormattedTextAt(dc, text, x, y, text.Length, attrs, fgBrush, dpi);
    }

    private double[] GetUniformAdvances(int length)
    {
        if (!_uniformAdvancesCache.TryGetValue(length, out double[]? advances))
        {
            advances = new double[length];
            Array.Fill(advances, _cellWidth);
            if (_uniformAdvancesCache.Count > 256)
            {
                _uniformAdvancesCache.Clear();
            }
            _uniformAdvancesCache[length] = advances;
        }
        return advances;
    }

    private void DrawFormattedTextAt(
        DrawingContext dc,
        string text,
        double x,
        double y,
        int spanCols,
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

        double drawY = y + (_baselineOffset - ft.Baseline);
        var clip = new RectangleGeometry(new Rect(x, y, spanCols * _cellWidth, _cellHeight));
        clip.Freeze();
        dc.PushClip(clip);
        try
        {
            dc.DrawText(ft, new Point(x, drawY));
        }
        finally
        {
            dc.Pop();
        }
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

        int scrollOffset;
        int cursorX;
        int cursorY;
        bool visible;
        TerminalCursorStyle style;
        int cursorSpanCols = 1;

        lock (Buffer.SyncRoot)
        {
            scrollOffset = _scrollOffset;
            cursorX = Buffer.CursorX;
            cursorY = Buffer.CursorY;
            visible = Buffer.CursorVisible;
            style = Buffer.CursorStyle;

            if (scrollOffset == 0 && cursorY >= 0 && cursorY < Buffer.Rows && cursorX >= 0 && cursorX < Buffer.Columns)
            {
                var line = Buffer.GetScreenLine(cursorY);
                if (line[cursorX].Width == 2)
                {
                    cursorSpanCols = 2;
                }
            }
        }

        if (scrollOffset > 0)
        {
            return;
        }

        double cx = PaddingHorizontal + cursorX * _cellWidth;
        double cy = PaddingVertical + cursorY * _cellHeight;
        double cursorWidth = cursorSpanCols * _cellWidth;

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
            if (IsKeyboardFocused)
            {
                Win32ImeHelper.UpdateCursorPosition(this, new Point(cx, cy), _cellHeight, bgRect.Width);
            }
            dc.DrawRectangle(GetBrush(_theme.SelectionRgb, 210), null, bgRect);
            dc.DrawText(ft, new Point(cx + 1, cy + (_baselineOffset - ft.Baseline)));
            dc.DrawRectangle(GetBrush(_theme.CursorRgb), null, new Rect(cx, cy + _cellHeight - 1.5, bgRect.Width, 1.5));
            return;
        }

        if (IsKeyboardFocused)
        {
            Win32ImeHelper.UpdateCursorPosition(this, new Point(cx, cy), _cellHeight, cursorWidth);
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
            dc.DrawRectangle(null, pen, new Rect(cx + 0.5, cy + 0.5, cursorWidth - 1.0, _cellHeight - 1.0));
            return;
        }

        if (IsBlinkingCursorStyle(style) && !_cursorBlinkOn)
        {
            return;
        }

        switch (style)
        {
            case TerminalCursorStyle.BlinkingBlock:
            case TerminalCursorStyle.SteadyBlock:
                dc.DrawRectangle(GetBrush(_theme.CursorRgb, 180), null, new Rect(cx, cy, cursorWidth, _cellHeight));
                break;

            case TerminalCursorStyle.BlinkingUnderline:
            case TerminalCursorStyle.SteadyUnderline:
                dc.DrawRectangle(cursorBrush, null, new Rect(cx, cy + _cellHeight - 2.0, cursorWidth, 2.0));
                break;

            default: // BlinkingBar / SteadyBar (2px vertical bar)
                dc.DrawRectangle(cursorBrush, null, new Rect(cx, cy + 1.0, 2.0, _cellHeight - 2.0));
                break;
        }
    }

    private static void FindRowMatchRange(
        IReadOnlyList<TerminalSearchMatch> matches,
        int absRow,
        out int startIndex,
        out int endIndex)
    {
        int count = matches.Count;
        if (count == 0)
        {
            startIndex = 0;
            endIndex = 0;
            return;
        }

        int lo = 0;
        int hi = count;
        while (lo < hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            if (matches[mid].AbsoluteRow < absRow)
            {
                lo = mid + 1;
            }
            else
            {
                hi = mid;
            }
        }

        startIndex = lo;
        int end = lo;
        while (end < count && matches[end].AbsoluteRow == absRow)
        {
            end++;
        }
        endIndex = end;
    }

    private Brush? ResolveCellBackgroundBrush(
        int absRow,
        int col,
        TerminalCellAttributes attrs,
        in TerminalSelection selection,
        TerminalSearchMatch? activeMatch,
        IReadOnlyList<TerminalSearchMatch> allMatches,
        int rowMatchStart,
        int rowMatchEnd)
    {
        if (selection.Contains(absRow, col))
        {
            return GetBrush(_theme.SelectionRgb, (byte)Math.Round(_theme.SelectionOpacity * 255));
        }

        if (activeMatch.HasValue && activeMatch.Value.Contains(absRow, col))
        {
            return GetBrush(0xF59E0B, 200); // Active search match (bright amber)
        }

        for (int i = rowMatchStart; i < rowMatchEnd; i++)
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
                                       TerminalCellFlags.Inverse | TerminalCellFlags.Invisible |
                                       TerminalCellFlags.Strikethrough;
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
        Win32ImeHelper.ResetCache();
        _cursorBlinkOn = true;
        RenderOverlayVisual();
        if (Parser.FocusReportingMode)
        {
            SendTransportBytesOnly("\x1b[I"u8.ToArray());
        }
    }

    protected override void OnLostKeyboardFocus(KeyboardFocusChangedEventArgs e)
    {
        base.OnLostKeyboardFocus(e);
        Win32ImeHelper.ResetCache();
        _imeCompositionText = string.Empty;
        RenderOverlayVisual();
        if (Parser.FocusReportingMode)
        {
            SendTransportBytesOnly("\x1b[O"u8.ToArray());
        }
    }

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        base.OnPreviewKeyDown(e);

        var mods = GetCurrentModifiers();
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;

        // Always allow Windows system Alt+F4 to close the window
        if (key == Key.F4 && mods == TerminalKeyModifiers.Alt)
        {
            return;
        }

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
        if (mods == TerminalKeyModifiers.Shift)
        {
            bool isAlt;
            int rows;
            lock (Buffer.SyncRoot)
            {
                isAlt = Buffer.IsAlternateScreen;
                rows = Buffer.Rows;
            }
            if (!isAlt)
            {
                if (key == Key.PageUp) { ScrollByLines(Math.Max(1, rows - 1)); e.Handled = true; return; }
                if (key == Key.PageDown) { ScrollByLines(-Math.Max(1, rows - 1)); e.Handled = true; return; }
            }
        }

        // Special VT / Kitty keys (including Shift+Enter and Alt+Backspace)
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

        // AltGr (Control+Alt on international keyboards) producing a printable char: let OnImeTextInput deliver it
        if ((mods & (TerminalKeyModifiers.Control | TerminalKeyModifiers.Alt)) == (TerminalKeyModifiers.Control | TerminalKeyModifiers.Alt) &&
            Win32ImeHelper.ProducesPrintableCharacter(key))
        {
            return;
        }

        // Control+Key combinations (Ctrl+C, Ctrl+D, Ctrl+Z, Ctrl+L, Ctrl+/, Ctrl+2, etc.)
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

        // Alt+Printable Meta prefix (Alt+a..z, Alt+Shift+A..Z, Alt+0..9, Alt+., etc.)
        if (AltAsMetaKey &&
            (mods & TerminalKeyModifiers.Alt) != 0 &&
            (mods & TerminalKeyModifiers.Control) == 0 &&
            TryMapAltMetaChar(key, (mods & TerminalKeyModifiers.Shift) != 0, out char metaCh))
        {
            ActivityState.HandleUserKeystroke();
            ScrollToBottom();
            SendInputBytes(new byte[] { 0x1B, (byte)metaCh });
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
            _capturedPtyMouseButton = 0;
            SendMouseEvent(0, col, screenRow, isRelease: false);
            CaptureMouse();
            e.Handled = true;
            return;
        }

        _isAltForceSelecting = IsAlternateScreenSnapshot() && altHeld;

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
            TerminalSelection prev, next;
            lock (Buffer.SyncRoot)
            {
                prev = _selection;
                next = Buffer.SelectWordAt(absRow, col);
                _selection = next;
            }
            _isSelecting = false;
            if (CopyOnSelect) CopySelectionToClipboard();
            InvalidateSelectionDiffRows(prev, next);
        }
        else if (_clickStreak == 3)
        {
            TerminalSelection prev, next;
            lock (Buffer.SyncRoot)
            {
                prev = _selection;
                next = Buffer.SelectLineAt(absRow);
                _selection = next;
            }
            _isSelecting = false;
            if (CopyOnSelect) CopySelectionToClipboard();
            InvalidateSelectionDiffRows(prev, next);
        }
        else
        {
            var pt = new TerminalPoint(absRow, col);
            TerminalSelection prev, next;
            lock (Buffer.SyncRoot)
            {
                prev = _selection;
                next = new TerminalSelection(pt, pt, TerminalSelectionMode.Character, IsActive: false);
                _selection = next;
            }
            _isSelecting = true;
            CaptureMouse();
            InvalidateSelectionDiffRows(prev, next);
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
            TerminalSelection prev;
            TerminalSelection next;
            lock (Buffer.SyncRoot)
            {
                prev = _selection;
                if (prev.Active == active)
                {
                    e.Handled = true;
                    return;
                }
                bool moved = active != prev.Anchor;
                next = new TerminalSelection(prev.Anchor, active, TerminalSelectionMode.Character, IsActive: moved);
                _selection = next;
            }

            InvalidateSelectionDiffRows(prev, next);
            e.Handled = true;
            return;
        }

        if (ShouldForwardMouseToPty(_isAltForceSelecting))
        {
            var mode = Parser.MouseMode;
            if (mode == MouseTrackingMode.ButtonEvent1002 && _capturedPtyMouseButton >= 0)
            {
                SendMouseEvent(32 + _capturedPtyMouseButton, col, screenRow, isRelease: false);
            }
            else if (mode == MouseTrackingMode.AnyEvent1003)
            {
                int code = _capturedPtyMouseButton >= 0 ? (32 + _capturedPtyMouseButton) : 35;
                SendMouseEvent(code, col, screenRow, isRelease: false);
            }
        }
    }

    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        base.OnMouseLeftButtonUp(e);
        Point pos = e.GetPosition(this);
        var (screenRow, col) = HitTestCell(pos);

        bool wasSelecting = _isSelecting;
        bool wasPtyLeftCaptured = _capturedPtyMouseButton == 0;
        _isSelecting = false;
        _isAltForceSelecting = false;
        if (wasPtyLeftCaptured)
        {
            _capturedPtyMouseButton = -1;
        }

        if (IsMouseCaptured)
        {
            ReleaseMouseCapture();
        }

        if (wasSelecting)
        {
            if (HasSelection && CopyOnSelect)
            {
                CopySelectionToClipboard();
            }
            _frameDirty = true;
            e.Handled = true;
            return;
        }

        if (wasPtyLeftCaptured || ShouldForwardMouseToPty(altHeld: false))
        {
            if (ShouldForwardMouseToPty(altHeld: false))
            {
                SendMouseEvent(0, col, screenRow, isRelease: true);
            }
            e.Handled = true;
        }
    }

    protected override void OnMouseRightButtonDown(MouseButtonEventArgs e)
    {
        base.OnMouseRightButtonDown(e);
        Focus();

        bool altHeld = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
        if (ShouldForwardMouseToPty(altHeld))
        {
            var (screenRow, col) = HitTestCell(e.GetPosition(this));
            _capturedPtyMouseButton = 2;
            SendMouseEvent(2, col, screenRow, isRelease: false);
            CaptureMouse();
            e.Handled = true;
            return;
        }

        if (RightClickPaste)
        {
            PasteFromClipboard();
            e.Handled = true;
            return;
        }

        ShowNativeContextMenu();
        e.Handled = true;
    }

    protected override void OnMouseRightButtonUp(MouseButtonEventArgs e)
    {
        base.OnMouseRightButtonUp(e);
        bool wasPtyRightCaptured = _capturedPtyMouseButton == 2;
        if (wasPtyRightCaptured)
        {
            _capturedPtyMouseButton = -1;
        }

        if (IsMouseCaptured && wasPtyRightCaptured)
        {
            ReleaseMouseCapture();
        }

        if (wasPtyRightCaptured)
        {
            if (ShouldForwardMouseToPty(altHeld: false))
            {
                var (screenRow, col) = HitTestCell(e.GetPosition(this));
                SendMouseEvent(2, col, screenRow, isRelease: true);
            }
            e.Handled = true;
        }
    }

    protected override void OnMouseDown(MouseButtonEventArgs e)
    {
        base.OnMouseDown(e);
        if (e.ChangedButton != MouseButton.Middle)
        {
            return;
        }

        Focus();
        bool altHeld = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
        if (ShouldForwardMouseToPty(altHeld))
        {
            var (screenRow, col) = HitTestCell(e.GetPosition(this));
            _capturedPtyMouseButton = 1;
            SendMouseEvent(1, col, screenRow, isRelease: false);
            CaptureMouse();
            e.Handled = true;
            return;
        }

        PasteFromClipboard();
        e.Handled = true;
    }

    protected override void OnMouseUp(MouseButtonEventArgs e)
    {
        base.OnMouseUp(e);
        if (e.ChangedButton != MouseButton.Middle)
        {
            return;
        }

        bool wasPtyMiddleCaptured = _capturedPtyMouseButton == 1;
        if (wasPtyMiddleCaptured)
        {
            _capturedPtyMouseButton = -1;
        }

        if (IsMouseCaptured && wasPtyMiddleCaptured)
        {
            ReleaseMouseCapture();
        }

        if (wasPtyMiddleCaptured)
        {
            if (ShouldForwardMouseToPty(altHeld: false))
            {
                var (screenRow, col) = HitTestCell(e.GetPosition(this));
                SendMouseEvent(1, col, screenRow, isRelease: true);
            }
            e.Handled = true;
        }
    }

    protected override void OnLostMouseCapture(MouseEventArgs e)
    {
        base.OnLostMouseCapture(e);
        if (_isSelecting)
        {
            _isSelecting = false;
            _isAltForceSelecting = false;
            if (HasSelection && CopyOnSelect)
            {
                CopySelectionToClipboard();
            }
            _frameDirty = true;
        }
        _capturedPtyMouseButton = -1;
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

        if (IsAlternateScreenSnapshot())
        {
            if (Parser.MouseMode != MouseTrackingMode.Off)
            {
                var (row, col) = HitTestCell(e.GetPosition(this));
                int btn = e.Delta > 0 ? 64 : 65;
                SendMouseEvent(btn, col, row, isRelease: false);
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
            bool notifyScrollReset = false;
            lock (Buffer.SyncRoot)
            {
                _selection = TerminalSelection.Empty;
                if (isAlt && (_scrollOffset != 0 || _hasNewOutputWhileScrolledBack))
                {
                    _scrollOffset = 0;
                    _hasNewOutputWhileScrolledBack = false;
                    notifyScrollReset = true;
                }
            }
            if (notifyScrollReset)
            {
                RaiseScrolledBackChangedOnUi(0, false);
            }
            RequestFullRedraw();
        };

        Parser.SynchronizedOutputChanged += (_, active) =>
        {
            ActivityState.HandleSynchronizedOutputChanged(active);
            if (!active)
            {
                Interlocked.Exchange(ref _syncHoldStartedAtTicks, 0);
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

        // Terminal query responses (DSR / DA1 / DA2 / CPR / Kitty ?u) go ONLY to this tab's transport
        Parser.ResponseGenerated += (_, replyBytes) => SendTransportBytesOnly(replyBytes);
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

    private bool IsAlternateScreenSnapshot()
    {
        lock (Buffer.SyncRoot)
        {
            return Buffer.IsAlternateScreen;
        }
    }

    private bool ShouldForwardMouseToPty(bool altHeld)
        => IsAlternateScreenSnapshot() && Parser.MouseMode != MouseTrackingMode.Off && !altHeld;

    private void SendMouseEvent(int buttonCode, int colZeroBased, int rowZeroBased, bool isRelease)
    {
        if (Parser.SgrMouseMode)
        {
            byte[] seq = KittyKeyEncoder.EncodeSgrMouse(buttonCode, colZeroBased + 1, rowZeroBased + 1, isRelease);
            SendInputBytes(seq);
            return;
        }

        // X10 (?9h) only reports button presses, never releases or motion
        if (Parser.MouseMode == MouseTrackingMode.X10 && (isRelease || buttonCode >= 32))
        {
            return;
        }

        byte[] x10 = KittyKeyEncoder.EncodeX10Mouse(buttonCode, colZeroBased + 1, rowZeroBased + 1, isRelease);
        SendInputBytes(x10);
    }

    private void InvalidateSelectionDiffRows(TerminalSelection prev, TerminalSelection next)
    {
        int minAbsRow = int.MaxValue;
        int maxAbsRow = int.MinValue;

        if (prev.IsActive)
        {
            var (ps, pe) = prev.Normalized();
            minAbsRow = Math.Min(minAbsRow, ps.Row);
            maxAbsRow = Math.Max(maxAbsRow, pe.Row);
        }

        if (next.IsActive)
        {
            var (ns, ne) = next.Normalized();
            minAbsRow = Math.Min(minAbsRow, ns.Row);
            maxAbsRow = Math.Max(maxAbsRow, ne.Row);
        }

        if (minAbsRow <= maxAbsRow)
        {
            if (prev.IsActive && next.IsActive && prev.Anchor == next.Anchor)
            {
                minAbsRow = Math.Min(prev.Active.Row, next.Active.Row);
                maxAbsRow = Math.Max(prev.Active.Row, next.Active.Row);
            }

            for (int r = 0; r < _renderedRowAbsIndices.Length; r++)
            {
                int renderedAbs = _renderedRowAbsIndices[r];
                if (renderedAbs >= minAbsRow && renderedAbs <= maxAbsRow)
                {
                    _renderedRowAbsIndices[r] = -1;
                }
            }
        }

        _frameDirty = true;
    }

    private void RaiseScrolledBackChangedOnUi(int scrollOffset, bool hasNewOutput)
    {
        if (Dispatcher.CheckAccess())
        {
            ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(scrollOffset, hasNewOutput));
            return;
        }

        if (Interlocked.Exchange(ref _scrollNotifyPending, 1) == 0)
        {
            Dispatcher.BeginInvoke(DispatcherPriority.Background, new Action(() =>
            {
                Interlocked.Exchange(ref _scrollNotifyPending, 0);
                int offset;
                bool hasNew;
                lock (Buffer.SyncRoot)
                {
                    offset = _scrollOffset;
                    hasNew = _hasNewOutputWhileScrolledBack;
                }
                ScrolledBackChanged?.Invoke(this, new ScrolledBackEventArgs(offset, hasNew));
            }));
        }
    }

    private (int ScreenRow, int Col) HitTestCell(Point p)
    {
        int cols, rows;
        lock (Buffer.SyncRoot)
        {
            cols = Buffer.Columns;
            rows = Buffer.Rows;
        }
        int col = Math.Clamp((int)Math.Floor((p.X - PaddingHorizontal) / _cellWidth), 0, Math.Max(0, cols - 1));
        int row = Math.Clamp((int)Math.Floor((p.Y - PaddingVertical) / _cellHeight), 0, Math.Max(0, rows - 1));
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
        int nextOffset;
        bool hasNewOutput;
        bool changed;
        lock (Buffer.SyncRoot)
        {
            int maxScroll = Buffer.ScrollbackCount;
            nextOffset = Math.Clamp(_scrollOffset + deltaUp, 0, maxScroll);
            changed = nextOffset != _scrollOffset;
            if (changed)
            {
                _scrollOffset = nextOffset;
                if (_scrollOffset == 0)
                {
                    _hasNewOutputWhileScrolledBack = false;
                }
            }
            hasNewOutput = _hasNewOutputWhileScrolledBack;
        }

        if (changed)
        {
            _frameDirty = true;
            RaiseScrolledBackChangedOnUi(nextOffset, hasNewOutput);
        }
    }

    private void ScrollToAbsoluteRow(int absRow)
    {
        int nextOffset;
        bool hasNewOutput;
        lock (Buffer.SyncRoot)
        {
            int sb = Buffer.ScrollbackCount;
            int desiredTop = Math.Clamp(absRow - Buffer.Rows / 2, 0, sb);
            _scrollOffset = Math.Clamp(sb - desiredTop, 0, sb);
            if (_scrollOffset == 0)
            {
                _hasNewOutputWhileScrolledBack = false;
            }
            nextOffset = _scrollOffset;
            hasNewOutput = _hasNewOutputWhileScrolledBack;
        }
        _frameDirty = true;
        RaiseScrolledBackChangedOnUi(nextOffset, hasNewOutput);
    }

    private void RecordSubmittedRowBeforeEnter()
    {
        string rowText;
        bool isAlt;
        lock (Buffer.SyncRoot)
        {
            isAlt = Buffer.IsAlternateScreen;
            rowText = Buffer.GetScreenLine(Buffer.CursorY).ToPlainText(trimRight: true);
        }

        if (!string.IsNullOrWhiteSpace(rowText))
        {
            ActivityState.HandleCommandSubmitted(rowText);
            if (!isAlt)
            {
                // Anchor prompt directory BEFORE applying relative `cd` target on the same row!
                DirectoryTracker.HandlePromptLine(rowText);
                DirectoryTracker.HandleCommandSubmitted(rowText);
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
            string prefix = Buffer.GetScreenLine(Buffer.CursorY)
                .ToPlainTextRange(0, Math.Max(0, Buffer.CursorX - 1), trimRight: true);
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
            Key.OemQuestion => '/',
            Key.D2 => '2',
            Key.Space => ' ',
            _ => '\0'
        };
        return ctrlChar != '\0';
    }

    private static bool TryMapAltMetaChar(Key key, bool shift, out char ch)
    {
        if (key >= Key.A && key <= Key.Z)
        {
            ch = (char)((shift ? 'A' : 'a') + (key - Key.A));
            return true;
        }

        if (key >= Key.D0 && key <= Key.D9)
        {
            int digit = key - Key.D0;
            if (!shift)
            {
                ch = (char)('0' + digit);
            }
            else
            {
                const string shiftedDigits = ")!@#$%^&*(";
                ch = shiftedDigits[digit];
            }
            return true;
        }

        ch = key switch
        {
            Key.OemPeriod => shift ? '>' : '.',
            Key.OemComma => shift ? '<' : ',',
            Key.OemQuestion => shift ? '?' : '/',
            Key.OemMinus => shift ? '_' : '-',
            Key.OemPlus => shift ? '+' : '=',
            Key.Oem1 => shift ? ':' : ';',
            Key.OemQuotes => shift ? '"' : '\'',
            Key.OemOpenBrackets => shift ? '{' : '[',
            Key.OemCloseBrackets => shift ? '}' : ']',
            Key.OemPipe => shift ? '|' : '\\',
            Key.Oem3 => shift ? '~' : '`',
            Key.Space => ' ',
            _ => '\0'
        };
        return ch != '\0';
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
