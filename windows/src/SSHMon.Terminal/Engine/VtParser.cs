using System.Buffers.Text;
using System.Runtime.InteropServices;
using System.Text;

namespace SSHMon.Terminal.Engine;

/// <summary>
/// Full streaming VT100/xterm/24-bit TrueColor/Kitty/OSC state machine parser.
/// Pure C# with zero UI dependencies.
/// </summary>
public sealed class VtParser
{
    private enum State
    {
        Ground,
        Escape,
        EscapeIntermediate,
        CsiEntry,
        CsiParam,
        CsiIntermediate,
        CsiIgnore,
        OscString,
        OscEscape,
        DcsIgnore,
        DcsEscape,
        SosPmApcIgnore,
        SosPmApcEscape
    }

    public const int MaxOsc52DecodedBytes = 1024 * 1024; // 1 MiB strict security cap
    private const int MaxOscBufferBytes = 2 * 1024 * 1024; // Safety cap for OSC payloads
    private const int OscTrimCapacityThreshold = 64 * 1024;
    private const int MaxCsiParams = 32;

    private readonly TerminalBuffer _buffer;
    private readonly List<byte> _oscBytes = new(256);
    private readonly StringBuilder _csiRaw = new(64);
    private readonly Stack<KittyKeyboardFlags> _kittyStack = new();

    private volatile bool _applicationCursorKeys;
    private volatile bool _applicationKeypad;
    private volatile bool _bracketedPasteMode;
    private volatile bool _focusReportingMode;
    private volatile bool _sgrMouseMode;
    private volatile int _mouseMode = (int)MouseTrackingMode.Off;
    private volatile bool _synchronizedOutputActive;
    private volatile int _activeKittyFlags;

    private State _state = State.Ground;
    private char _escapeIntermediate;
    private char _csiPrefix;
    private char _csiIntermediate;

    // Incremental UTF-8 decoder state
    private int _utf8CodePoint;
    private int _utf8Remaining;
    private int _utf8MinCodePoint;

    // Character set G0/G1 (false = US ASCII, true = DEC Special Graphics)
    private bool _g0DecGraphics;
    private bool _g1DecGraphics;
    private bool _useG1;
    private int _lastPrintedCodePoint = ' ';

    public TerminalBuffer Buffer => _buffer;

    // Active terminal modes (volatile-backed for lock-free cross-thread reads from the WPF UI thread)
    public bool ApplicationCursorKeys => _applicationCursorKeys;
    public bool ApplicationKeypad => _applicationKeypad;
    public bool BracketedPasteMode => _bracketedPasteMode;
    public bool FocusReportingMode => _focusReportingMode;
    public bool SgrMouseMode => _sgrMouseMode;
    public MouseTrackingMode MouseMode => (MouseTrackingMode)_mouseMode;
    public bool SynchronizedOutputActive => _synchronizedOutputActive;
    public KittyKeyboardFlags KittyFlags => (KittyKeyboardFlags)_activeKittyFlags;

    // Protocol events (raised outside or after state updates; callers may subscribe safely)
    public event EventHandler? BellReceived;
    public event EventHandler<OscTitleEventArgs>? TitleChanged;
    public event EventHandler<string>? DirectoryReported;
    public event EventHandler<Osc133PromptEventArgs>? SemanticPromptReceived;
    public event EventHandler<TerminalProgressReport>? ProgressReported;
    public event EventHandler<Osc52ClipboardEventArgs>? Osc52ClipboardWriteRequested;
    public event EventHandler<bool>? AlternateScreenChanged;
    public event EventHandler<bool>? SynchronizedOutputChanged;
    public event EventHandler<KittyKeyboardFlags>? KittyKeyboardFlagsChanged;
    public event EventHandler<byte[]>? ResponseGenerated;

    public VtParser(TerminalBuffer buffer)
    {
        _buffer = buffer ?? throw new ArgumentNullException(nameof(buffer));
    }

    public void Feed(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return;
        }
        Feed(Encoding.UTF8.GetBytes(text));
    }

    public void Feed(ReadOnlySpan<byte> data)
    {
        if (data.IsEmpty)
        {
            return;
        }

        // Collect events to dispatch cleanly after releasing buffer lock to prevent deadlocks
        List<Action>? deferredEvents = null;

        lock (_buffer.SyncRoot)
        {
            for (int i = 0; i < data.Length; i++)
            {
                ProcessByte(data[i], ref deferredEvents);
            }
        }

        if (deferredEvents is not null)
        {
            foreach (var action in deferredEvents)
            {
                action();
            }
        }
    }

    public void Reset()
    {
        lock (_buffer.SyncRoot)
        {
            _state = State.Ground;
            ClearOscBuffer();
            _csiRaw.Clear();
            _escapeIntermediate = '\0';
            _csiPrefix = '\0';
            _csiIntermediate = '\0';
            _utf8Remaining = 0;
            _g0DecGraphics = false;
            _g1DecGraphics = false;
            _useG1 = false;
            _applicationCursorKeys = false;
            _applicationKeypad = false;
            _bracketedPasteMode = false;
            _focusReportingMode = false;
            _sgrMouseMode = false;
            _mouseMode = (int)MouseTrackingMode.Off;
            _synchronizedOutputActive = false;
            _kittyStack.Clear();
            _activeKittyFlags = 0;
            _buffer.Reset();
        }
    }

    private void SyncKittyFlagsSnapshot()
    {
        _activeKittyFlags = _kittyStack.Count > 0 ? (int)_kittyStack.Peek() : 0;
    }

    private void ClearOscBuffer()
    {
        _oscBytes.Clear();
        if (_oscBytes.Capacity > OscTrimCapacityThreshold)
        {
            _oscBytes.Capacity = 256;
        }
    }

    private void EnqueueEvent(ref List<Action>? deferred, Action callback)
    {
        deferred ??= new List<Action>(4);
        deferred.Add(callback);
    }

    private void ProcessByte(byte b, ref List<Action>? deferred)
    {
        // Handle OSC / DCS / APC string states first (they consume raw bytes until BEL or ST)
        switch (_state)
        {
            case State.OscString:
                if (b == 0x07) // BEL terminates OSC
                {
                    DispatchOsc(ref deferred);
                    _state = State.Ground;
                }
                else if (b == 0x1B) // ESC might start ST (ESC \)
                {
                    _state = State.OscEscape;
                }
                else if (b == 0x18 || b == 0x1A) // CAN / SUB abort
                {
                    ClearOscBuffer();
                    _state = State.Ground;
                }
                else if (_oscBytes.Count < MaxOscBufferBytes)
                {
                    _oscBytes.Add(b);
                }
                return;

            case State.OscEscape:
                if (b == (byte)'\\') // ST terminates OSC
                {
                    DispatchOsc(ref deferred);
                    _state = State.Ground;
                }
                else
                {
                    // Escaped out into a new sequence
                    ClearOscBuffer();
                    _state = State.Escape;
                    ProcessEscapeByte(b, ref deferred);
                }
                return;

            case State.DcsIgnore:
                if (b == 0x1B) _state = State.DcsEscape;
                else if (b == 0x18 || b == 0x1A) _state = State.Ground;
                return;

            case State.DcsEscape:
                if (b == (byte)'\\') _state = State.Ground;
                else if (b != 0x1B) _state = State.DcsIgnore;
                return;

            case State.SosPmApcIgnore:
                if (b == 0x1B) _state = State.SosPmApcEscape;
                else if (b == 0x18 || b == 0x1A) _state = State.Ground;
                return;

            case State.SosPmApcEscape:
                if (b == (byte)'\\') _state = State.Ground;
                else if (b != 0x1B) _state = State.SosPmApcIgnore;
                return;
        }

        // Everywhere C0 controls (except when inside UTF-8 continuation bytes)
        if (b == 0x1B) // ESC always starts a new escape sequence
        {
            FlushIncompleteUtf8();
            _state = State.Escape;
            _escapeIntermediate = '\0';
            return;
        }

        if (b == 0x18 || b == 0x1A) // CAN / SUB
        {
            FlushIncompleteUtf8();
            _state = State.Ground;
            return;
        }

        if (_state == State.Ground)
        {
            ProcessGroundByte(b, ref deferred);
            return;
        }

        // Execute C0 controls even in CSI/Escape (per VT500 spec)
        if (b < 0x20)
        {
            ExecuteC0(b, ref deferred);
            return;
        }

        switch (_state)
        {
            case State.Escape:
                ProcessEscapeByte(b, ref deferred);
                break;
            case State.EscapeIntermediate:
                ProcessEscapeIntermediateByte(b);
                break;
            case State.CsiEntry:
                ProcessCsiEntryByte(b, ref deferred);
                break;
            case State.CsiParam:
                ProcessCsiParamByte(b, ref deferred);
                break;
            case State.CsiIntermediate:
                ProcessCsiIntermediateByte(b, ref deferred);
                break;
            case State.CsiIgnore:
                if (b >= 0x40 && b <= 0x7E)
                {
                    _state = State.Ground;
                }
                break;
        }
    }

    private void ProcessGroundByte(byte b, ref List<Action>? deferred)
    {
        if (_utf8Remaining > 0)
        {
            if ((b & 0xC0) == 0x80)
            {
                _utf8CodePoint = (_utf8CodePoint << 6) | (b & 0x3F);
                _utf8Remaining--;
                if (_utf8Remaining == 0)
                {
                    int cp = _utf8CodePoint;
                    if (cp < _utf8MinCodePoint || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
                    {
                        cp = 0xFFFD;
                    }
                    PrintCodePoint(cp);
                }
                return;
            }
            else
            {
                // Broken UTF-8 sequence; emit replacement and reprocess current byte
                PrintCodePoint(0xFFFD);
                _utf8Remaining = 0;
            }
        }

        if (b < 0x20)
        {
            ExecuteC0(b, ref deferred);
            return;
        }

        if (b < 0x7F)
        {
            PrintCodePoint(TranslateCharset(b));
            return;
        }

        if (b == 0x7F) // DEL ignored in ground
        {
            return;
        }

        // UTF-8 leading byte
        if ((b & 0xE0) == 0xC0)
        {
            _utf8CodePoint = b & 0x1F;
            _utf8Remaining = 1;
            _utf8MinCodePoint = 0x80;
        }
        else if ((b & 0xF0) == 0xE0)
        {
            _utf8CodePoint = b & 0x0F;
            _utf8Remaining = 2;
            _utf8MinCodePoint = 0x800;
        }
        else if ((b & 0xF8) == 0xF0)
        {
            _utf8CodePoint = b & 0x07;
            _utf8Remaining = 3;
            _utf8MinCodePoint = 0x10000;
        }
        else
        {
            PrintCodePoint(0xFFFD);
        }
    }

    private void FlushIncompleteUtf8()
    {
        if (_utf8Remaining > 0)
        {
            _utf8Remaining = 0;
            PrintCodePoint(0xFFFD);
        }
    }

    private void PrintCodePoint(int cp)
    {
        _lastPrintedCodePoint = cp;
        _buffer.WriteCodePoint(cp);
    }

    private int TranslateCharset(byte ascii)
    {
        bool useDec = _useG1 ? _g1DecGraphics : _g0DecGraphics;
        if (!useDec || ascii < 0x5F || ascii > 0x7E)
        {
            return ascii;
        }

        return ascii switch
        {
            0x5F => 0x00A0, // NBSP
            0x60 => 0x25C6, // ◆
            0x61 => 0x2592, // ▒
            0x62 => 0x2409,
            0x63 => 0x240C,
            0x64 => 0x240D,
            0x65 => 0x240A,
            0x66 => 0x00B0, // °
            0x67 => 0x00B1, // ±
            0x68 => 0x2424,
            0x69 => 0x240B,
            0x6A => 0x2518, // ┘
            0x6B => 0x2510, // ┐
            0x6C => 0x250C, // ┌
            0x6D => 0x2514, // └
            0x6E => 0x253C, // ┼
            0x6F => 0x23BA,
            0x70 => 0x23BB,
            0x71 => 0x2500, // ─
            0x72 => 0x23BC,
            0x73 => 0x23BD,
            0x74 => 0x251C, // ├
            0x75 => 0x2524, // ┤
            0x76 => 0x2534, // ┴
            0x77 => 0x252C, // ┬
            0x78 => 0x2502, // │
            0x79 => 0x2264, // ≤
            0x7A => 0x2265, // ≥
            0x7B => 0x03C0, // π
            0x7C => 0x2260, // ≠
            0x7D => 0x00A3, // £
            0x7E => 0x00B7, // ·
            _ => ascii
        };
    }

    private void ExecuteC0(byte b, ref List<Action>? deferred)
    {
        switch (b)
        {
            case 0x07: // BEL
                EnqueueEvent(ref deferred, () => BellReceived?.Invoke(this, EventArgs.Empty));
                break;
            case 0x08: // BS
                _buffer.Backspace();
                break;
            case 0x09: // HT
                _buffer.AdvanceTab();
                break;
            case 0x0A: // LF
            case 0x0B: // VT
            case 0x0C: // FF
                _buffer.LineFeed();
                break;
            case 0x0D: // CR
                _buffer.CarriageReturn();
                break;
            case 0x0E: // SO (Shift Out -> G1)
                _useG1 = true;
                break;
            case 0x0F: // SI (Shift In -> G0)
                _useG1 = false;
                break;
        }
    }

    private void ProcessEscapeByte(byte b, ref List<Action>? deferred)
    {
        if (b >= 0x20 && b <= 0x2F)
        {
            _escapeIntermediate = (char)b;
            _state = State.EscapeIntermediate;
            return;
        }

        switch ((char)b)
        {
            case '[': // CSI
                _csiRaw.Clear();
                _csiPrefix = '\0';
                _csiIntermediate = '\0';
                _state = State.CsiEntry;
                break;

            case ']': // OSC
                _oscBytes.Clear();
                _state = State.OscString;
                break;

            case 'P': // DCS
                _state = State.DcsIgnore;
                break;

            case 'X': // SOS
            case '^': // PM
            case '_': // APC
                _state = State.SosPmApcIgnore;
                break;

            case '7': // DECSC - Save Cursor
                _buffer.SaveCursor();
                _state = State.Ground;
                break;

            case '8': // DECRC - Restore Cursor
                _buffer.RestoreCursor();
                _state = State.Ground;
                break;

            case 'D': // IND - Index
                _buffer.LineFeed();
                _state = State.Ground;
                break;

            case 'E': // NEL - Next Line
                _buffer.CarriageReturn();
                _buffer.LineFeed();
                _state = State.Ground;
                break;

            case 'H': // HTS - Horizontal Tab Set
                _buffer.SetTabStopAtCursor();
                _state = State.Ground;
                break;

            case 'M': // RI - Reverse Index
                _buffer.ReverseIndex();
                _state = State.Ground;
                break;

            case 'c': // RIS - Full Reset
                ResetInternal(ref deferred);
                _state = State.Ground;
                break;

            case '=': // DECKPAM
                _applicationKeypad = true;
                _state = State.Ground;
                break;

            case '>': // DECKPNM
                _applicationKeypad = false;
                _state = State.Ground;
                break;

            default:
                _state = State.Ground;
                break;
        }
    }

    private void ProcessEscapeIntermediateByte(byte b)
    {
        if (b >= 0x20 && b <= 0x2F)
        {
            _escapeIntermediate = (char)b;
            return;
        }

        char final = (char)b;
        if (_escapeIntermediate == '(')
        {
            _g0DecGraphics = final == '0';
        }
        else if (_escapeIntermediate == ')')
        {
            _g1DecGraphics = final == '0';
        }
        else if (_escapeIntermediate == '#' && final == '8')
        {
            // DECALN screen alignment test (fill with 'E')
            for (int r = 0; r < _buffer.Rows; r++)
            {
                var line = _buffer.GetScreenLine(r);
                for (int c = 0; c < _buffer.Columns; c++)
                {
                    line.SetCell(c, new TerminalCell
                    {
                        CodePoint = 'E',
                        Attributes = TerminalCellAttributes.Default,
                        Width = 1
                    });
                }
            }
            _buffer.MarkAllDirty();
        }

        _state = State.Ground;
    }

    private void ProcessCsiEntryByte(byte b, ref List<Action>? deferred)
    {
        if (b is (byte)'?' or (byte)'>' or (byte)'<' or (byte)'=')
        {
            _csiPrefix = (char)b;
            _state = State.CsiParam;
            return;
        }

        if ((b >= (byte)'0' && b <= (byte)'9') || b == (byte)';' || b == (byte)':')
        {
            _csiRaw.Append((char)b);
            _state = State.CsiParam;
            return;
        }

        if (b >= 0x20 && b <= 0x2F)
        {
            _csiIntermediate = (char)b;
            _state = State.CsiIntermediate;
            return;
        }

        if (b >= 0x40 && b <= 0x7E)
        {
            DispatchCsi((char)b, ref deferred);
            _state = State.Ground;
            return;
        }

        _state = State.CsiIgnore;
    }

    private void ProcessCsiParamByte(byte b, ref List<Action>? deferred)
    {
        if ((b >= (byte)'0' && b <= (byte)'9') || b == (byte)';' || b == (byte)':')
        {
            if (_csiRaw.Length < 256)
            {
                _csiRaw.Append((char)b);
            }
            return;
        }

        if (b >= 0x20 && b <= 0x2F)
        {
            _csiIntermediate = (char)b;
            _state = State.CsiIntermediate;
            return;
        }

        if (b >= 0x40 && b <= 0x7E)
        {
            DispatchCsi((char)b, ref deferred);
            _state = State.Ground;
            return;
        }

        _state = State.CsiIgnore;
    }

    private void ProcessCsiIntermediateByte(byte b, ref List<Action>? deferred)
    {
        if (b >= 0x20 && b <= 0x2F)
        {
            _csiIntermediate = (char)b;
            return;
        }

        if (b >= 0x40 && b <= 0x7E)
        {
            DispatchCsi((char)b, ref deferred);
            _state = State.Ground;
            return;
        }

        _state = State.CsiIgnore;
    }

    private void DispatchCsi(char final, ref List<Action>? deferred)
    {
        string rawParams = _csiRaw.ToString();

        // Kitty Keyboard Protocol sequences (`CSI > flags u`, `CSI < count u`, `CSI ? u`, `CSI = flags ; mode u`)
        if (final == 'u' && _csiIntermediate == '\0' && _csiPrefix is '>' or '<' or '?' or '=')
        {
            HandleKittyKeyboardCsi(rawParams, ref deferred);
            return;
        }

        // DEC Private Modes (`CSI ? ... h / l`)
        if (_csiPrefix == '?' && _csiIntermediate == '\0' && (final == 'h' || final == 'l'))
        {
            bool enable = final == 'h';
            int[] modes = ParseIntParams(rawParams);
            foreach (int mode in modes)
            {
                HandleDecPrivateMode(mode, enable, ref deferred);
            }
            return;
        }

        // DECSCUSR Cursor Style (`CSI Ps SP q`)
        if (_csiPrefix == '\0' && _csiIntermediate == ' ' && final == 'q')
        {
            int style = ParseSingleParam(rawParams, 0);
            _buffer.CursorStyle = style switch
            {
                0 => TerminalCursorStyle.BlinkingBar,
                1 => TerminalCursorStyle.BlinkingBlock,
                2 => TerminalCursorStyle.SteadyBlock,
                3 => TerminalCursorStyle.BlinkingUnderline,
                4 => TerminalCursorStyle.SteadyUnderline,
                5 => TerminalCursorStyle.BlinkingBar,
                6 => TerminalCursorStyle.SteadyBar,
                _ => TerminalCursorStyle.BlinkingBar
            };
            return;
        }

        // Secondary DA (`CSI > c`)
        if (_csiPrefix == '>' && _csiIntermediate == '\0' && final == 'c')
        {
            byte[] reply = Encoding.ASCII.GetBytes("\x1b[>41;388;0c");
            EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
            return;
        }

        // Reject any unrecognized CSI intermediate byte before standard CSI dispatch
        if (_csiIntermediate != '\0')
        {
            return;
        }

        // Restrict `?`-prefixed CSI strictly to DEC-private sequences (preventing ?s/?r/?4m from corrupting state)
        if (_csiPrefix == '?')
        {
            int[] decParams = ParseIntParams(rawParams);
            int DecPZero(int idx, int def) => idx < decParams.Length && decParams[idx] >= 0 ? decParams[idx] : def;
            switch (final)
            {
                case 'J': // DECSED - Selective Erase in Display
                    _buffer.EraseInDisplay(DecPZero(0, 0));
                    break;

                case 'K': // DECSEL - Selective Erase in Line
                    _buffer.EraseInLine(DecPZero(0, 0));
                    break;

                case 'n': // DECXCPR - Extended Cursor Position Report (`CSI ? 6 n` -> `CSI ? row ; col R`)
                    if (DecPZero(0, 0) == 6)
                    {
                        int row = _buffer.CursorY + 1;
                        int col = _buffer.CursorX + 1;
                        byte[] reply = Encoding.ASCII.GetBytes($"\x1b[?{row};{col}R");
                        EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
                    }
                    break;
            }
            return;
        }

        if (_csiPrefix != '\0')
        {
            return;
        }

        int[] p = ParseIntParams(rawParams);
        int P(int idx, int def) => idx < p.Length && p[idx] > 0 ? p[idx] : def;
        int PZero(int idx, int def) => idx < p.Length && p[idx] >= 0 ? p[idx] : def;

        switch (final)
        {
            case 'A': // CUU - Cursor Up
                _buffer.MoveCursorRelative(0, -P(0, 1), clampToScrollRegion: _buffer.CursorY >= _buffer.ScrollTop && _buffer.CursorY <= _buffer.ScrollBottom);
                break;

            case 'B': // CUD - Cursor Down
                _buffer.MoveCursorRelative(0, P(0, 1), clampToScrollRegion: _buffer.CursorY >= _buffer.ScrollTop && _buffer.CursorY <= _buffer.ScrollBottom);
                break;

            case 'C': // CUF - Cursor Forward
                _buffer.MoveCursorRelative(P(0, 1), 0);
                break;

            case 'D': // CUB - Cursor Backward
                _buffer.MoveCursorRelative(-P(0, 1), 0);
                break;

            case 'E': // CNL - Cursor Next Line
                _buffer.CarriageReturn();
                _buffer.MoveCursorRelative(0, P(0, 1));
                break;

            case 'F': // CPL - Cursor Previous Line
                _buffer.CarriageReturn();
                _buffer.MoveCursorRelative(0, -P(0, 1));
                break;

            case 'G': // CHA - Cursor Character Absolute (1-based)
            case '`':
                _buffer.SetCursorPosition(P(0, 1) - 1, _buffer.CursorY);
                break;

            case 'H': // CUP - Cursor Position (row;col 1-based)
            case 'f': // HVP
            {
                int row = P(0, 1) - 1;
                int col = P(1, 1) - 1;
                if (_buffer.OriginMode)
                {
                    row += _buffer.ScrollTop;
                }
                _buffer.SetCursorPosition(col, row);
                break;
            }

            case 'd': // VPA - Vertical Position Absolute (1-based)
            {
                int row = P(0, 1) - 1;
                if (_buffer.OriginMode)
                {
                    row += _buffer.ScrollTop;
                }
                _buffer.SetCursorPosition(_buffer.CursorX, row);
                break;
            }

            case 'I': // CHT - Cursor Forward Tabulation
                _buffer.AdvanceTab(P(0, 1));
                break;

            case 'Z': // CBT - Cursor Backward Tabulation
                _buffer.BackwardTab(P(0, 1));
                break;

            case 'J': // ED - Erase in Display
                _buffer.EraseInDisplay(PZero(0, 0));
                break;

            case 'K': // EL - Erase in Line
                _buffer.EraseInLine(PZero(0, 0));
                break;

            case 'L': // IL - Insert Lines
                _buffer.InsertLines(P(0, 1));
                break;

            case 'M': // DL - Delete Lines
                _buffer.DeleteLines(P(0, 1));
                break;

            case '@': // ICH - Insert Characters
                _buffer.InsertCharacters(P(0, 1));
                break;

            case 'P': // DCH - Delete Characters
                _buffer.DeleteCharacters(P(0, 1));
                break;

            case 'X': // ECH - Erase Characters
                _buffer.EraseCharacters(P(0, 1));
                break;

            case 'S': // SU - Scroll Up
                _buffer.ScrollUp(P(0, 1));
                break;

            case 'T': // SD - Scroll Down
                _buffer.ScrollDown(P(0, 1));
                break;

            case 'b': // REP - Repeat preceding graphic char
            {
                int repeat = Math.Min(P(0, 1), _buffer.Columns * _buffer.Rows);
                for (int k = 0; k < repeat; k++)
                {
                    _buffer.WriteCodePoint(_lastPrintedCodePoint);
                }
                break;
            }

            case 'g': // TBC - Tab Clear
            {
                int mode = PZero(0, 0);
                if (mode == 0) _buffer.ClearTabStopAtCursor();
                else if (mode == 3) _buffer.ClearAllTabStops();
                break;
            }

            case 'r': // DECSTBM - Set Top and Bottom Margins
                _buffer.SetScrollRegion(PZero(0, 0), PZero(1, 0));
                break;

            case 's': // SCOSC - Save Cursor Position
                _buffer.SaveCursor();
                break;

            case 'u': // SCORC - Restore Cursor Position
                _buffer.RestoreCursor();
                break;

            case 'm': // SGR - Select Graphic Rendition
                ApplySgr(rawParams);
                break;

            case 'c': // DA1 - Primary Device Attributes
            {
                byte[] reply = Encoding.ASCII.GetBytes("\x1b[?62;22c");
                EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
                break;
            }

            case 'n': // DSR - Device Status Report
            {
                int code = PZero(0, 0);
                if (code == 5)
                {
                    byte[] reply = Encoding.ASCII.GetBytes("\x1b[0n");
                    EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
                }
                else if (code == 6)
                {
                    int row = _buffer.CursorY + 1;
                    int col = _buffer.CursorX + 1;
                    byte[] reply = Encoding.ASCII.GetBytes($"\x1b[{row};{col}R");
                    EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
                }
                break;
            }
        }
    }

    private void HandleDecPrivateMode(int mode, bool enable, ref List<Action>? deferred)
    {
        switch (mode)
        {
            case 1: // DECCKM - Application Cursor Keys
                _applicationCursorKeys = enable;
                break;

            case 6: // DECOM - Origin Mode
                _buffer.OriginMode = enable;
                _buffer.SetCursorPosition(0, enable ? _buffer.ScrollTop : 0);
                break;

            case 7: // DECAWM - Auto-Wrap Mode
                _buffer.AutoWrapMode = enable;
                break;

            case 25: // DECTCEM - Cursor Visible
                _buffer.CursorVisible = enable;
                break;

            case 47:
            case 1047:
            {
                bool changed = enable
                    ? _buffer.EnterAlternateScreen(saveCursor: false, clearAlt: mode == 1047)
                    : _buffer.ExitAlternateScreen(restoreCursor: false);
                if (changed)
                {
                    bool alt = _buffer.IsAlternateScreen;
                    EnqueueEvent(ref deferred, () => AlternateScreenChanged?.Invoke(this, alt));
                }
                break;
            }

            case 1049: // Alternate Screen Buffer with Save/Restore Cursor
            {
                bool changed = enable
                    ? _buffer.EnterAlternateScreen(saveCursor: true, clearAlt: true)
                    : _buffer.ExitAlternateScreen(restoreCursor: true);
                if (changed)
                {
                    bool alt = _buffer.IsAlternateScreen;
                    EnqueueEvent(ref deferred, () => AlternateScreenChanged?.Invoke(this, alt));
                }
                break;
            }

            case 9:
                _mouseMode = (int)(enable ? MouseTrackingMode.X10 : (MouseMode == MouseTrackingMode.X10 ? MouseTrackingMode.Off : MouseMode));
                break;

            case 1000:
                _mouseMode = (int)(enable ? MouseTrackingMode.Normal1000 : (MouseMode == MouseTrackingMode.Normal1000 ? MouseTrackingMode.Off : MouseMode));
                break;

            case 1002:
                _mouseMode = (int)(enable ? MouseTrackingMode.ButtonEvent1002 : (MouseMode == MouseTrackingMode.ButtonEvent1002 ? MouseTrackingMode.Off : MouseMode));
                break;

            case 1003:
                _mouseMode = (int)(enable ? MouseTrackingMode.AnyEvent1003 : (MouseMode == MouseTrackingMode.AnyEvent1003 ? MouseTrackingMode.Off : MouseMode));
                break;

            case 1004:
                _focusReportingMode = enable;
                break;

            case 1006:
                _sgrMouseMode = enable;
                break;

            case 2004:
                _bracketedPasteMode = enable;
                break;

            case 2026: // DEC Synchronized Output (Anti-Flicker for AI CLIs / TUIs)
                if (_synchronizedOutputActive != enable)
                {
                    _synchronizedOutputActive = enable;
                    bool active = enable;
                    EnqueueEvent(ref deferred, () => SynchronizedOutputChanged?.Invoke(this, active));
                }
                break;
        }
    }

    private void HandleKittyKeyboardCsi(string rawParams, ref List<Action>? deferred)
    {
        switch (_csiPrefix)
        {
            case '?': // Query current flags
            {
                int current = (int)KittyFlags;
                byte[] reply = Encoding.ASCII.GetBytes($"\x1b[?{current}u");
                EnqueueEvent(ref deferred, () => ResponseGenerated?.Invoke(this, reply));
                break;
            }

            case '>': // Push flags onto stack
            {
                int flagsVal = ParseSingleParam(rawParams, 0);
                var next = (KittyKeyboardFlags)(flagsVal & 0x1F);
                if (_kittyStack.Count < 16)
                {
                    _kittyStack.Push(next);
                    SyncKittyFlagsSnapshot();
                }
                var effective = KittyFlags;
                EnqueueEvent(ref deferred, () => KittyKeyboardFlagsChanged?.Invoke(this, effective));
                break;
            }

            case '<': // Pop N entries from stack
            {
                int count = Math.Max(1, ParseSingleParam(rawParams, 1));
                for (int i = 0; i < count && _kittyStack.Count > 0; i++)
                {
                    _kittyStack.Pop();
                }
                SyncKittyFlagsSnapshot();
                var effective = KittyFlags;
                EnqueueEvent(ref deferred, () => KittyKeyboardFlagsChanged?.Invoke(this, effective));
                break;
            }

            case '=': // Progressive enhancement set/or/and
            {
                int[] p = ParseIntParams(rawParams);
                int flagsVal = p.Length > 0 && p[0] >= 0 ? p[0] : 0;
                int mode = p.Length > 1 && p[1] >= 0 ? p[1] : 1;
                var current = KittyFlags;
                var updated = mode switch
                {
                    2 => current | (KittyKeyboardFlags)(flagsVal & 0x1F),
                    3 => current & ~(KittyKeyboardFlags)(flagsVal & 0x1F),
                    _ => (KittyKeyboardFlags)(flagsVal & 0x1F)
                };
                if (_kittyStack.Count > 0) _kittyStack.Pop();
                _kittyStack.Push(updated);
                SyncKittyFlagsSnapshot();
                EnqueueEvent(ref deferred, () => KittyKeyboardFlagsChanged?.Invoke(this, updated));
                break;
            }
        }
    }

    private void ApplySgr(string rawParams)
    {
        if (string.IsNullOrEmpty(rawParams))
        {
            _buffer.CurrentAttributes = TerminalCellAttributes.Default;
            return;
        }

        string[] parts = rawParams.Split(';');
        var attr = _buffer.CurrentAttributes;

        for (int i = 0; i < parts.Length; i++)
        {
            string part = parts[i];
            if (part.Contains(':'))
            {
                // Colon-separated ITU T.416 subparameters (e.g., `38:2::255:128:0` or `38:5:196`)
                attr = ApplyColonSgr(part, attr);
                continue;
            }

            int code = string.IsNullOrEmpty(part) ? 0 : ParseNonNegativeInt(part, 0);
            switch (code)
            {
                case 0:
                    attr = TerminalCellAttributes.Default;
                    break;
                case 1:
                    attr = attr.WithFlag(TerminalCellFlags.Bold, true);
                    break;
                case 2:
                    attr = attr.WithFlag(TerminalCellFlags.Dim, true);
                    break;
                case 3:
                    attr = attr.WithFlag(TerminalCellFlags.Italic, true);
                    break;
                case 4:
                    attr = attr.WithFlag(TerminalCellFlags.Underline, true);
                    break;
                case 5:
                case 6:
                    attr = attr.WithFlag(TerminalCellFlags.Blink, true);
                    break;
                case 7:
                    attr = attr.WithFlag(TerminalCellFlags.Inverse, true);
                    break;
                case 8:
                    attr = attr.WithFlag(TerminalCellFlags.Invisible, true);
                    break;
                case 9:
                    attr = attr.WithFlag(TerminalCellFlags.Strikethrough, true);
                    break;
                case 21:
                    attr = attr.WithFlag(TerminalCellFlags.Underline, true);
                    break;
                case 22:
                    attr = attr.WithFlag(TerminalCellFlags.Bold, false).WithFlag(TerminalCellFlags.Dim, false);
                    break;
                case 23:
                    attr = attr.WithFlag(TerminalCellFlags.Italic, false);
                    break;
                case 24:
                    attr = attr.WithFlag(TerminalCellFlags.Underline, false);
                    break;
                case 25:
                    attr = attr.WithFlag(TerminalCellFlags.Blink, false);
                    break;
                case 27:
                    attr = attr.WithFlag(TerminalCellFlags.Inverse, false);
                    break;
                case 28:
                    attr = attr.WithFlag(TerminalCellFlags.Invisible, false);
                    break;
                case 29:
                    attr = attr.WithFlag(TerminalCellFlags.Strikethrough, false);
                    break;

                case >= 30 and <= 37:
                    attr = attr.WithForeground(TerminalColor.FromAnsi((byte)(code - 30)));
                    break;
                case 39:
                    attr = attr.WithForeground(TerminalColor.Default);
                    break;

                case >= 40 and <= 47:
                    attr = attr.WithBackground(TerminalColor.FromAnsi((byte)(code - 40)));
                    break;
                case 49:
                    attr = attr.WithBackground(TerminalColor.Default);
                    break;

                case >= 90 and <= 97:
                    attr = attr.WithForeground(TerminalColor.FromAnsi((byte)(code - 90 + 8)));
                    break;

                case >= 100 and <= 107:
                    attr = attr.WithBackground(TerminalColor.FromAnsi((byte)(code - 100 + 8)));
                    break;

                case 38:
                case 48:
                {
                    bool isFg = code == 38;
                    if (i + 1 < parts.Length)
                    {
                        int mode = ParseNonNegativeInt(parts[i + 1], -1);
                        if (mode == 5 && i + 2 < parts.Length)
                        {
                            byte idx = (byte)Math.Clamp(ParseNonNegativeInt(parts[i + 2], 0), 0, 255);
                            var color = TerminalColor.FromPalette256(idx);
                            attr = isFg ? attr.WithForeground(color) : attr.WithBackground(color);
                            i += 2;
                        }
                        else if (mode == 2 && i + 4 < parts.Length)
                        {
                            byte r = (byte)Math.Clamp(ParseNonNegativeInt(parts[i + 2], 0), 0, 255);
                            byte g = (byte)Math.Clamp(ParseNonNegativeInt(parts[i + 3], 0), 0, 255);
                            byte bl = (byte)Math.Clamp(ParseNonNegativeInt(parts[i + 4], 0), 0, 255);
                            var color = TerminalColor.FromRgb(r, g, bl);
                            attr = isFg ? attr.WithForeground(color) : attr.WithBackground(color);
                            i += 4;
                        }
                    }
                    break;
                }
            }
        }

        _buffer.CurrentAttributes = attr;
    }

    private static TerminalCellAttributes ApplyColonSgr(string token, TerminalCellAttributes attr)
    {
        string[] sub = token.Split(':');
        if (sub.Length < 2)
        {
            return attr;
        }

        int head = ParseNonNegativeInt(sub[0], -1);
        if (head == 4)
        {
            int style = ParseNonNegativeInt(sub[1], 1);
            return attr.WithFlag(TerminalCellFlags.Underline, style != 0);
        }

        if (head != 38 && head != 48)
        {
            return attr;
        }

        bool isFg = head == 38;
        int mode = ParseNonNegativeInt(sub[1], -1);
        if (mode == 5 && sub.Length >= 3)
        {
            byte idx = (byte)Math.Clamp(ParseNonNegativeInt(sub[2], 0), 0, 255);
            var color = TerminalColor.FromPalette256(idx);
            return isFg ? attr.WithForeground(color) : attr.WithBackground(color);
        }

        if (mode == 2)
        {
            // Both `38:2:r:g:b` (len 5) and ITU `38:2:colorspace:r:g:b` (len >= 6)
            int offset = sub.Length >= 6 ? 3 : 2;
            if (sub.Length >= offset + 3)
            {
                byte r = (byte)Math.Clamp(ParseNonNegativeInt(sub[offset], 0), 0, 255);
                byte g = (byte)Math.Clamp(ParseNonNegativeInt(sub[offset + 1], 0), 0, 255);
                byte bl = (byte)Math.Clamp(ParseNonNegativeInt(sub[offset + 2], 0), 0, 255);
                var color = TerminalColor.FromRgb(r, g, bl);
                return isFg ? attr.WithForeground(color) : attr.WithBackground(color);
            }
        }

        return attr;
    }

    private void DispatchOsc(ref List<Action>? deferred)
    {
        if (_oscBytes.Count == 0)
        {
            return;
        }

        string payload = Encoding.UTF8.GetString(CollectionsMarshal.AsSpan(_oscBytes));
        ClearOscBuffer();

        int sep = payload.IndexOf(';');
        if (sep <= 0)
        {
            return;
        }

        if (!int.TryParse(payload.AsSpan(0, sep), out int oscCode))
        {
            return;
        }

        string body = payload[(sep + 1)..];
        switch (oscCode)
        {
            case 0:
            case 1:
            case 2:
                EnqueueEvent(ref deferred, () => TitleChanged?.Invoke(this, new OscTitleEventArgs(oscCode, body)));
                break;

            case 7:
                EnqueueEvent(ref deferred, () => DirectoryReported?.Invoke(this, body));
                break;

            case 9:
                HandleOsc9(body, ref deferred);
                break;

            case 52:
                HandleOsc52WriteOnly(body, ref deferred);
                break;

            case 133:
                HandleOsc133(body, ref deferred);
                break;
        }
    }

    private void HandleOsc9(string body, ref List<Action>? deferred)
    {
        // ConEmu / Windows Terminal / Ghostty progress reporting: `9;4;<state>;<progress>`
        if (!body.StartsWith("4;", StringComparison.Ordinal) && body != "4")
        {
            return;
        }

        string[] parts = body.Split(';');
        int stateCode = parts.Length >= 2 ? ParseNonNegativeInt(parts[1], 0) : 0;
        int progress = parts.Length >= 3 ? Math.Clamp(ParseNonNegativeInt(parts[2], 0), 0, 100) : 0;

        var state = stateCode switch
        {
            0 => ProgressReportState.Remove,
            1 => ProgressReportState.Set,
            2 => ProgressReportState.Error,
            3 => ProgressReportState.Indeterminate,
            4 => ProgressReportState.Pause,
            _ => ProgressReportState.Remove
        };

        var report = new TerminalProgressReport(state, progress);
        EnqueueEvent(ref deferred, () => ProgressReported?.Invoke(this, report));
    }

    private void HandleOsc52WriteOnly(string body, ref List<Action>? deferred)
    {
        // Format: `OSC 52 ; <selection-targets> ; <base64-data>`
        int sep = body.IndexOf(';');
        if (sep < 0)
        {
            return;
        }

        string target = body[..sep];
        string data = body[(sep + 1)..].Trim();

        // SECURITY: Strictly write-only! Reject any `?` clipboard read query unconditionally.
        if (string.IsNullOrEmpty(data) || data == "?" || data.Contains('?'))
        {
            return;
        }

        // Pre-decode upper bound check: 1 MiB binary encodes to <= 1,398,104 Base64 chars (excluding whitespace)
        if (data.Length > 1_450_000)
        {
            return;
        }

        // Strip any embedded ASCII whitespace before decoding
        byte[] utf8Base64 = Encoding.ASCII.GetBytes(data.Replace("\r", "").Replace("\n", "").Replace(" ", ""));
        int maxDecodedLen = Base64.GetMaxDecodedFromUtf8Length(utf8Base64.Length);
        if (maxDecodedLen > MaxOsc52DecodedBytes + 4)
        {
            return;
        }

        byte[] decoded = new byte[maxDecodedLen];
        var status = Base64.DecodeFromUtf8(utf8Base64, decoded, out _, out int bytesWritten);
        if (status != System.Buffers.OperationStatus.Done || bytesWritten > MaxOsc52DecodedBytes)
        {
            return;
        }

        string text = Encoding.UTF8.GetString(decoded, 0, bytesWritten);
        var args = new Osc52ClipboardEventArgs(target, text, bytesWritten);
        EnqueueEvent(ref deferred, () => Osc52ClipboardWriteRequested?.Invoke(this, args));
    }

    private void HandleOsc133(string body, ref List<Action>? deferred)
    {
        string trimmed = body.Trim();
        if (trimmed.Length == 0)
        {
            return;
        }
        char kind = char.ToUpperInvariant(trimmed[0]);
        if (kind is 'A' or 'B' or 'C' or 'D')
        {
            var args = new Osc133PromptEventArgs(kind, trimmed);
            EnqueueEvent(ref deferred, () => SemanticPromptReceived?.Invoke(this, args));
        }
    }

    private void ResetInternal(ref List<Action>? deferred)
    {
        bool wasAlt = _buffer.IsAlternateScreen;
        bool wasSync = _synchronizedOutputActive;
        bool hadKitty = _kittyStack.Count > 0;

        _g0DecGraphics = false;
        _g1DecGraphics = false;
        _useG1 = false;
        _applicationCursorKeys = false;
        _applicationKeypad = false;
        _bracketedPasteMode = false;
        _focusReportingMode = false;
        _sgrMouseMode = false;
        _mouseMode = (int)MouseTrackingMode.Off;
        _synchronizedOutputActive = false;
        _kittyStack.Clear();
        _activeKittyFlags = 0;
        ClearOscBuffer();
        _buffer.Reset();

        if (wasAlt) EnqueueEvent(ref deferred, () => AlternateScreenChanged?.Invoke(this, false));
        if (wasSync) EnqueueEvent(ref deferred, () => SynchronizedOutputChanged?.Invoke(this, false));
        if (hadKitty) EnqueueEvent(ref deferred, () => KittyKeyboardFlagsChanged?.Invoke(this, KittyKeyboardFlags.None));
    }

    private static int[] ParseIntParams(string raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return Array.Empty<int>();
        }

        string[] parts = raw.Split(';');
        int count = Math.Min(parts.Length, MaxCsiParams);
        int[] result = new int[count];
        for (int i = 0; i < count; i++)
        {
            string p = parts[i];
            int colon = p.IndexOf(':');
            if (colon >= 0)
            {
                p = p[..colon];
            }
            result[i] = string.IsNullOrEmpty(p) ? -1 : ParseNonNegativeInt(p, -1);
        }
        return result;
    }

    private static int ParseSingleParam(string raw, int defaultValue)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return defaultValue;
        }
        int sep = raw.IndexOfAny(new[] { ';', ':' });
        ReadOnlySpan<char> span = sep >= 0 ? raw.AsSpan(0, sep) : raw.AsSpan();
        return int.TryParse(span, out int val) && val >= 0 ? val : defaultValue;
    }

    private static int ParseNonNegativeInt(string s, int fallback)
        => int.TryParse(s, out int v) && v >= 0 ? v : fallback;
}
