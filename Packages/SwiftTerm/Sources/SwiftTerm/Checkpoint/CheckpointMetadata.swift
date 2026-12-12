import Foundation

/// Capture only with the viewport lock held. The rest of the image is immutable
/// on the parser queue until serializeState returns.
struct CheckpointViewport: Codable {
    let normal, alternate: Int
    let scrolling: Bool
    let unseen: Int

    init(_ terminal: Terminal) {
        normal = terminal.normalBuffer.yDisp
        alternate = terminal.altBuffer.yDisp
        scrolling = terminal.userScrolling
        unseen = terminal.viewport.unseenLinesBelow
    }
}

struct CheckpointAttribute: Codable {
    let foreground, background: UInt32
    let stroke: UInt32?
    let style, underline: UInt8

    init(_ value: Attribute) {
        foreground = Self.pack(value.fg)
        background = Self.pack(value.bg)
        stroke = value.underlineColor.map(Self.pack)
        style = value.style.rawValue
        underline = value.underlineStyle.rawValue
    }

    static func pack(_ color: Attribute.Color) -> UInt32 {
        switch color {
        case .defaultColor: return 0
        case .defaultInvertedColor: return 1
        case .ansi256(let c): return 0x100 | UInt32(c)
        case .trueColor(let r, let g, let b):
            return 0x1000000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
        }
    }

    static func unpack(_ value: UInt32) throws -> Attribute.Color {
        switch value {
        case 0: return .defaultColor
        case 1: return .defaultInvertedColor
        case 0x100...0x1ff: return .ansi256(code: UInt8(truncatingIfNeeded: value))
        case 0x1000000...0x1ffffff:
            return .trueColor(red: UInt8(truncatingIfNeeded: value >> 16),
                              green: UInt8(truncatingIfNeeded: value >> 8),
                              blue: UInt8(truncatingIfNeeded: value))
        default: throw TerminalCheckpointError.corrupt
        }
    }

    func decode() throws -> Attribute {
        guard let kind = UnderlineStyle(rawValue: underline) else { throw TerminalCheckpointError.corrupt }
        return try Attribute(fg: Self.unpack(foreground), bg: Self.unpack(background),
                             style: CharacterStyle(rawValue: style), underlineStyle: kind,
                             underlineColor: stroke.map(Self.unpack))
    }
}

private struct Keyboard: Codable {
    let flags, modifyOtherKeys: Int
    let stack: [Int]

    init(_ state: Terminal.KeyboardModeState) {
        flags = state.flags.rawValue
        modifyOtherKeys = state.modifyOtherKeys
        stack = state.stack.map(\.rawValue)
    }

    var state: Terminal.KeyboardModeState {
        .init(flags: .init(rawValue: flags), stack: stack.map(KittyKeyboardFlags.init(rawValue:)),
              modifyOtherKeys: modifyOtherKeys)
    }
}

private struct PaletteColor: Codable {
    let r, g, b: UInt16

    init(_ color: Color) {
        r = color.red
        g = color.green
        b = color.blue
    }

    var color: Color { Color(red: r, green: g, blue: b) }
}

/// Data in flight at a slice boundary. Image transfer payloads never enter the
/// archive. Keep the string state to consume their terminator on resumption.
private struct ParserContinuation: Codable {
    let state: UInt8
    let parameters: [Int]
    let osc, apc, collect, parameterText, utf8: [UInt8]
    let status: [UInt8]?

    init(_ terminal: Terminal) {
        let parser = terminal.parser
        // Discard partially received image data. A non-graphics APC has
        // the same terminators as OSC, and consumes the tail without
        // interpreting it as a title or invoking an image decoder.
        let skipImage = parser.currentState == .oscString && parser._osc.starts(with: "1337;File=".utf8)
        state = skipImage ? ParserState.apcString.rawValue : parser.currentState.rawValue
        parameters = parser._pars
        osc = skipImage ? [] : parser._osc
        apc = skipImage || parser._apc.first == UInt8(ascii: "G") ? [UInt8(ascii: "?")] : parser._apc
        collect = parser._collect
        parameterText = parser._parsTxt
        utf8 = terminal.readingBuffer.putbackBuffer
        status = (parser.activeDcsHandler as? Terminal.DECRQSS)?.data
    }

    func install(_ t: Terminal) {
        let p = t.parser
        p.currentState = ParserState(rawValue: state) ?? .ground
        p._pars = parameters
        p._osc = osc
        p._apc = apc
        p._collect = collect
        p._parsTxt = parameterText
        p.activeDcsHandler = status.map { data in
            let handler = Terminal.DECRQSS(terminal: t)
            handler.data = data
            return handler
        }
        t.readingBuffer = Terminal.ReadingBuffer(putbackBuffer: utf8)
    }
}

struct CheckpointMetadata: Codable {
    let cols, rows, tabs: Int
    let scrollback: Int?
    let normal, alternate: CheckpointScreen
    let viewport: CheckpointViewport
    let isAlternate, synchronized: Bool
    private let keypad, cursor, focus, hidden, origin, margin, insert, wrap: Bool
    private let reverseWrap, bracketed, clusters, blink, wide, lineFeed, smooth, reverse, eightBit: Bool
    private let setUTF, setHex, queryUTF, queryHex: Bool
    private let title, icon, cursorStyle: String
    private let titles, icons: [String]
    private let directory, document, hyperlink: String?
    private let linkX, linkY, gcharset, mouse: Int
    private let gLevel, mouseProtocol, conformance: UInt8
    private let charset: [UInt8: String]?
    private let gCharsets: [[UInt8: String]?]
    private let keyboard, altKeyboard: Keyboard
    private let attribute: CheckpointAttribute
    private let parser: ParserContinuation
    private let foreground, background: PaletteColor
    private let cursorColor: PaletteColor?
    private let installed, defaults, colors: [PaletteColor]
    private let base16, convertEol, sixel: Bool
    private let name: String
    private static var mouseModes: [Terminal.MouseMode] {
        [.off, .x10, .vt200, .buttonEventTracking, .anyEvent]
    }

    init(_ t: Terminal, viewport: CheckpointViewport) {
        cols = t.cols
        rows = t.rows
        tabs = t.tabStopWidth
        scrollback = t.normalBuffer.scrollback
        normal = CheckpointScreen(t.normalBuffer)
        alternate = CheckpointScreen(t.altBuffer)
        self.viewport = viewport
        isAlternate = t.isCurrentBufferAlternate
        synchronized = t.isSynchronizedOutputActive
        keypad = t.applicationKeypad
        cursor = t.applicationCursor
        focus = t.sendFocus
        hidden = t.cursorHidden
        origin = t.originMode
        margin = t.marginMode
        insert = t.insertMode
        wrap = t.wraparound
        reverseWrap = t.reverseWraparound
        bracketed = t.bracketedPasteMode
        clusters = t.isGraphemeClusterModeEnabled
        blink = t.cursorBlink
        wide = t.allow80To132
        lineFeed = t.lineFeedMode
        smooth = t.smoothScroll
        reverse = t.reverseVideo
        eightBit = t.cc.send8bit
        setUTF = t.xtermTitleSetUtf
        setHex = t.xtermTitleSetHex
        queryUTF = t.xtermTitleQueryUtf
        queryHex = t.xtermTitleQueryHex
        title = t.terminalTitle
        icon = t.iconTitle
        titles = t.terminalTitleStack
        icons = t.terminalIconStack
        cursorStyle = String(describing: t.options.cursorStyle)
        directory = t.hostCurrentDirectory
        document = t.hostCurrentDocument
        hyperlink = t.hyperLinkTracking?.payload
        linkX = t.hyperLinkTracking?.start.col ?? 0
        linkY = t.hyperLinkTracking?.start.row ?? 0
        gcharset = t.gcharset
        mouse = Self.mouseModes.firstIndex(of: t.mouseMode) ?? 0
        gLevel = t.gLevel
        mouseProtocol = t.mouseProtocol.rawValue
        conformance = t.conformance.rawValue
        charset = t.charset
        gCharsets = t.gCharsets
        keyboard = Keyboard(t.keyboardModeNormal)
        altKeyboard = Keyboard(t.keyboardModeAlt)
        attribute = CheckpointAttribute(t.curAttr)
        parser = ParserContinuation(t)
        foreground = PaletteColor(t.foregroundColor)
        background = PaletteColor(t.backgroundColor)
        cursorColor = t.cursorColor.map(PaletteColor.init)
        installed = t.installedColors.map(PaletteColor.init)
        defaults = t.defaultAnsiColors.map(PaletteColor.init)
        colors = t.ansiColors.map(PaletteColor.init)
        base16 = t.options.ansi256PaletteStrategy == .base16Lab
        convertEol = t.options.convertEol
        sixel = t.options.enableSixelReported
        name = t.options.termName
    }

    func validatedAttribute(dropped: Int) throws -> Attribute {
        guard (2...65_535).contains(cols), (1...65_535).contains(rows),
              (1...65_535).contains(tabs), (0...4_000_000).contains(scrollback ?? 0),
              (rows...rows + (scrollback ?? 0)).contains(normal.count),
              alternate.base == 0, alternate.count == rows || (!isAlternate && alternate.count == 0),
              dropped >= 0, dropped <= normal.base, normal.base <= normal.count - rows,
              (normal.count - dropped + alternate.count) * cols <= 100_000_000,
              gCharsets.count == 4, gLevel < 4, Self.mouseModes.indices.contains(mouse),
              (gCharsets + [charset]).allSatisfy({ $0?.values.contains("") != true }),
              ParserState(rawValue: parser.state) != nil, parser.utf8.count <= 3,
              !parser.parameters.isEmpty, parser.parameters.allSatisfy({ (0...Int.max / 10 - 10).contains($0) }),
              Terminal.MouseProtocolEncoding(rawValue: mouseProtocol) != nil,
              Terminal.TerminalConformance(rawValue: conformance) != nil,
              CursorStyle.from(string: cursorStyle) != nil,
              installed.count == 16, defaults.count == 256, colors.count == 256,
              linkX >= 0, linkY >= 0, viewport.normal >= 0, viewport.alternate >= 0,
              viewport.unseen >= 0, viewport.unseen < Int.max / 2
        else { throw TerminalCheckpointError.corrupt }
        return try attribute.decode()
    }

    func install(_ t: Terminal, dropped: Int, attr: Attribute) {
        t.cols = cols
        t.rows = rows
        t.tabStopWidth = tabs
        t.options.cols = cols
        t.options.rows = rows
        t.options.tabStopWidth = tabs
        t.options.scrollback = scrollback ?? 0
        t.options.cursorStyle = CursorStyle.from(string: cursorStyle) ?? .blinkBlock
        // Suppress two automatic Lab palette rebuilds under the publish
        // lock. The image already includes both derived and custom colors.
        t.options.ansi256PaletteStrategy = .xterm
        t.options.convertEol = convertEol
        t.options.enableSixelReported = sixel
        t.options.termName = name
        t.viewport = TerminalViewport()
        t.viewport.unseenLinesBelow = viewport.unseen
        t.userScrolling = viewport.scrolling
        t.applicationKeypad = keypad
        t.applicationCursor = cursor
        t.sendFocus = focus
        t.cursorHidden = hidden
        t.originMode = origin
        t.setMarginMode(margin)
        t.setInsertMode(insert)
        t.setWraparound(wrap)
        t.reverseWraparound = reverseWrap
        t.bracketedPasteMode = bracketed
        t.isGraphemeClusterModeEnabled = clusters
        t.cursorBlink = blink
        t.allow80To132 = wide
        t.lineFeedMode = lineFeed
        t.smoothScroll = smooth
        t.reverseVideo = reverse
        t.cc.send8bit = eightBit
        t.xtermTitleSetUtf = setUTF
        t.xtermTitleSetHex = setHex
        t.xtermTitleQueryUtf = queryUTF
        t.xtermTitleQueryHex = queryHex
        t.terminalTitle = title
        t.iconTitle = icon
        t.terminalTitleStack = titles
        t.terminalIconStack = icons
        t.hostCurrentDirectory = directory
        t.hostCurrentDocument = document
        let offset = isAlternate ? 0 : dropped
        t.hyperLinkTracking = hyperlink.map { (Position(col: linkY < offset ? 0 : linkX, row: max(0, linkY - offset)), $0) }
        t.gcharset = gcharset
        t.mouseMode = Self.mouseModes[mouse]
        t.mouseProtocol = Terminal.MouseProtocolEncoding(rawValue: mouseProtocol) ?? .x10
        t.conformance = Terminal.TerminalConformance(rawValue: conformance) ?? .vt500
        t.gLevel = gLevel
        t.charset = charset
        t.gCharsets = gCharsets
        t.keyboardModeNormal = keyboard.state
        t.keyboardModeAlt = altKeyboard.state
        t.curAttr = attr
        parser.install(t)
        t.foregroundColor = foreground.color
        t.backgroundColor = background.color
        t.cursorColor = cursorColor?.color
        t.options.ansi256PaletteStrategy = base16 ? .base16Lab : .xterm
        t.installedColors = installed.map(\.color)
        t.defaultAnsiColors = defaults.map(\.color)
        t.ansiColors = colors.map(\.color)
        t.kittyGraphicsState = KittyGraphicsState()
        t.kittyPlacementContext = nil
        t.blankLine = BufferLine(cols: 0)
        t.refresh(startRow: 0, endRow: rows - 1)
        if synchronized { t.beginSynchronizedOutput() }
    }
}
