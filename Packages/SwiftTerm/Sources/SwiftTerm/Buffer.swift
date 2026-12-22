//
//  Buffer.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/26/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

/**
 * The buffer represents the contents shown to the user.
 *
 * The buffer object contains both the lines that are shwon the user (including the scorllback) as well
 * as attributes like the cursor (x, y) position, the defined scroll region, the tab stops, the left and right margins and the scrolling delta.
 *
 * Some of the saved state information is also tracked here.
 */
public final class Buffer {
    private var _lines: CircularBufferLineList
    weak var stateOwner: TerminalStateGuard?
    var xDisp, xBase: Int
    private var _yDisp: Int
    private var _x, _y, _yBase: Int
    private var _linesWithImagesCount: Int = 0
    private var _imageHistoryRows: Set<Int> = []
    private var _imageRowIndexValid: Bool = true
    var offLockRetiredImages: [Any] = []
    var semanticTracker = BufferSemanticTracker()
    
    // this keeps incrementing even as we run out of space in _lines and trim out
    // old lines.
    public internal(set) var linesTop: Int {
        didSet {
            if linesTop > oldValue {
                if _imageRowIndexValid && !_imageHistoryRows.isEmpty {
                    let threshold = linesTop
                    _imageHistoryRows = _imageHistoryRows.filter { $0 >= threshold }
                }
            } else if linesTop < oldValue && _linesWithImagesCount > 0 {
                _imageRowIndexValid = false
            }
        }
    }
    var hasPendingWrap: Bool = false
    
    /// This is the index into the `lines` array that corresponds to the top row of displayed
    /// content in the terminal when the scroll is zero.   So the terminal contents that the application
    /// has access to are `lines [yBase..(yBase+rows)]`
    public internal(set) var yBase: Int {
        get { _yBase }
        set { _yBase = newValue }
    }
    /// This property tracks the first row in the `lines` array that will be displayed as the top row
    /// when scrolling takes place, this variable is updated to move the window of visible content
    public var yDisp: Int {
        get { stateOwner?.requireLock(); return _yDisp }
        set {
            stateOwner?.requireLock()
            _yDisp = max(0, newValue)
        }
    }
    /**
     * This is the cursor column 0-based, due to the way that the terminal must behave, buffer.x sometimes can
     * be beyond the boundary of the buffer, so it is important that any writes to a line with [buffer.x] first
     * does so by clamping the value to cols-1.
     *
     */
    public var x: Int {
        get { return _x }
        set(newValue) {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _x = newValue
            hasPendingWrap = false
        }
    }
    
    /**
     * This is the cursor row 0-based
     */
    public var y: Int {
        get { return _y }
        set(newValue) {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _y = newValue
        }
    }
    
    private var _scrollBottom: Int
    /**
     * This sets the bottom of the scrolling region in the buffer when Origin Mode is turned on
     */
    public var scrollBottom: Int {
        get { _scrollBottom }
        set {
            if newValue < 0 {
                #if DEBUG
                abort()
                #else
                return
                #endif
            }
            _scrollBottom = newValue
        }
    }
    
    var _scrollTop: Int

    /**
     * This sets the top scrolling region in the buffer when Origin Mode is turned on
     */
    public var scrollTop: Int {
        set(newValue) {
            if newValue >= 0 {
                _scrollTop = newValue
            }
        }
        get {
            return _scrollTop
        }
    }
    var tabStops: [Bool]
    
    /**
     * This records the saved X position
     */
    public var savedX: Int
    
    /**
     * This records the saved Y position
     */
    public var savedY: Int

    /// Saved state for the origin mode
    var savedOriginMode: Bool = false
    /// Saved state for the origin mode
    var savedMarginMode: Bool = false
    /// Saved state for the wrap around mode
    var savedWraparound: Bool = false
    /// Saved state for the reverse wrap around mode
    var savedReverseWraparound: Bool = false

    /**
     * The left margin, 0-indexed, used when marginMode is turned on
     */
    public var marginLeft: Int {
        get {
            _marginLeft
        }
        set {
            _marginLeft = newValue
        }
    }
    private var _marginLeft: Int = 0

    /**
     * The right margin, 0-indexed, used when marginMode is turned on
     */
    public var marginRight: Int {
        get {
            _marginRight
        }
        set {
            _marginRight = newValue
        }
    }
    private var _marginRight: Int = 0
    
    /**
     * This represents the saved attributed
     */
    public var savedAttr = CharData.defaultAttr
    
    /**
     * This tracks the current charset
     */
    public var savedCharset: [UInt8:String]? = nil
    
    var hasScrollback : Bool
    var cols: Int {
        get { _cols }
        set { _cols = newValue }
    }
    var rows: Int {
        get { _rows }
        set { _rows = newValue }
    }
    private var _cols: Int
    private var _rows: Int
    
    var scrollback: Int?
    
    var lines : CircularBufferLineList {
        get { return _lines }
    }

    /// Returns true if any lines in this buffer have images attached
    public var hasAnyImages: Bool {
        return _linesWithImagesCount > 0
    }

    /// Attaches an image to the line at the given index, tracking the count of lines with images
    func attachImage(_ image: TerminalImage, toLineAt index: Int) {
        let line = lines[index]
        let hadImages = line.images != nil
        line.attach(image: image)
        if !hadImages {
            _linesWithImagesCount += 1
        }
        if _imageRowIndexValid {
            _imageHistoryRows.insert(linesTop + index)
        }
        stateOwner?.imagesDidMutatePlacements()
    }

    /// Clears images from the line at the given index, tracking the count of lines with images
    func clearImagesFromLine(at index: Int) {
        let line = lines[index]
        if let old = line.images {
            stateOwner?.retireForOffLockRelease(old)
            _linesWithImagesCount = max(0, _linesWithImagesCount - 1)
            line.images = nil
            if _imageRowIndexValid {
                _imageHistoryRows.remove(linesTop + index)
            }
            stateOwner?.imagesDidMutatePlacements()
        }
    }

    func invalidateImageRowIndex() {
        if _linesWithImagesCount > 0 {
            _imageRowIndexValid = false
        }
    }

    /// Returns ascending buffer row indices within `range` that currently have attached images.
    /// O(1) when `!hasAnyImages`; O(rows with images) when index is valid.
    func rowsContainingImages(in range: Range<Int>) -> [Int] {
        guard _linesWithImagesCount > 0 else { return [] }
        let lower = max(0, range.lowerBound)
        let upper = min(lines.count, range.upperBound)
        guard lower < upper else { return [] }
        if !_imageRowIndexValid {
            recalculateLinesWithImagesCount()
        }
        guard !_imageHistoryRows.isEmpty else { return [] }
        var result: [Int] = []
        result.reserveCapacity(_imageHistoryRows.count)
        var stale: [Int] = []
        for histRow in _imageHistoryRows {
            let idx = histRow - linesTop
            if idx < 0 || idx >= lines.count {
                stale.append(histRow)
                continue
            }
            if lines.existingLine(at: idx)?.images == nil {
                stale.append(histRow)
                continue
            }
            if idx >= lower && idx < upper {
                result.append(idx)
            }
        }
        for s in stale {
            _imageHistoryRows.remove(s)
        }
        if result.count > 1 {
            result.sort()
        }
        return result
    }

    /// Retires any attached images in `range` so large inline payloads deallocate outside the guard lock.
    func retireImagesInRange(_ range: Range<Int>) {
        guard hasAnyImages else { return }
        let indices = rowsContainingImages(in: range)
        guard !indices.isEmpty else { return }
        for idx in indices {
            if let imgs = lines.existingLine(at: idx)?.images {
                if let owner = stateOwner {
                    owner.retireForOffLockRelease(imgs)
                } else {
                    offLockRetiredImages.append(imgs)
                }
            }
        }
    }

    /// Recalculates the count of lines with images and rebuilds the row index (used after reflow/splice).
    func recalculateLinesWithImagesCount() {
        var count = 0
        var indexed: Set<Int> = []
        for i in 0..<lines.count {
            if lines.existingLine(at: i)?.images != nil {
                count += 1
                indexed.insert(linesTop + i)
            }
        }
        _linesWithImagesCount = count
        _imageHistoryRows = indexed
        _imageRowIndexValid = true
    }

    private func setupLinesCallbacks() {
        _lines.onLineRecycled = { [weak self] hadImages in
            if hadImages {
                guard let self else { return }
                self._linesWithImagesCount = max(0, self._linesWithImagesCount - 1)
                self._imageHistoryRows.remove(self.linesTop)
                self.stateOwner?.imagesDidMutatePlacements()
            }
        }
        _lines.onLinePushed = { [weak self] hasImages in
            if hasImages {
                guard let self else { return }
                self._linesWithImagesCount += 1
                if self._imageRowIndexValid {
                    self._imageHistoryRows.insert(self.linesTop + max(0, self._lines.count - 1))
                }
            }
        }
    }
    
    private var curAttr: Attribute = Attribute.empty
    private var insertMode: Bool = false
    private var marginMode: Bool = false
    private var wraparound: Bool = false
    var scroll: (_ isWrapped: Bool)->() = { x in
        fatalError("This should be set after creating a buffer")
    }
    
    func setInsertMode(_ value: Bool) {
        self.insertMode = value
    }

    func setMarginMode(_ value: Bool) {
        self.marginMode = value
    }

    func setWraparound(_ value: Bool) {
        self.wraparound = value
    }

    public init (cols: Int, rows: Int, tabStopWidth: Int, scrollback: Int?) {
        self.hasScrollback = scrollback != nil
        _yDisp = 0
        xDisp = 0
        _yBase = 0
        tabStops = [Bool]()
        savedX = 0
        savedY = 0
        xBase = 0
        _scrollTop = 0
        _scrollBottom = rows - 1
        linesTop = 0
        _x = 0
        _y = 0
        self._cols = cols
        self._rows = rows
        self.scrollback = scrollback
        
        let len = hasScrollback ? (scrollback ?? 0) + rows : rows
        _lines = CircularBufferLineList (maxLength: len)
        _lines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()
        setupTabStops (tabStopWidth: tabStopWidth)
    }

    /// Lightweight DEC 2026 display snapshot: shares immutable scrollback lines via CoW
    /// (protected by `CircularBufferLineList.recycle`'s uniqueness check) and only snapshots
    /// active-screen lines (`yBase..<total`) with `BufferLine(snapshotOf:)` so `rowRenderCache`
    /// identities remain valid and scrolling deep into history never triggers O(N) deep cloning.
    init (snapshotOf source: Buffer, tabStopWidth: Int) {
        self.hasScrollback = source.hasScrollback
        self._yDisp = source.yDisp
        self.xDisp = source.xDisp
        self._yBase = source._yBase
        self.tabStops = source.tabStops
        self.savedX = source.savedX
        self.savedY = source.savedY
        self.savedOriginMode = source.savedOriginMode
        self.savedMarginMode = source.savedMarginMode
        self.savedWraparound = source.savedWraparound
        self.savedReverseWraparound = source.savedReverseWraparound
        self._marginLeft = source._marginLeft
        self._marginRight = source._marginRight
        self.savedAttr = source.savedAttr
        self.savedCharset = source.savedCharset
        self.xBase = source.xBase
        self._scrollTop = source._scrollTop
        self._scrollBottom = source._scrollBottom
        self.linesTop = source.linesTop
        self._x = source._x
        self._y = source._y
        self._cols = source._cols
        self._rows = source._rows
        self.scrollback = source.scrollback
        self._linesWithImagesCount = source._linesWithImagesCount
        self._imageHistoryRows = source._imageHistoryRows
        self._imageRowIndexValid = source._imageRowIndexValid
        self.semanticTracker = source.semanticTracker
        self.curAttr = source.curAttr
        self.insertMode = source.insertMode
        self.marginMode = source.marginMode
        self.wraparound = source.wraparound

        _lines = CircularBufferLineList(shallowCopyOf: source._lines)
        _lines.makeEmpty = { [unowned self] _ in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()

        let total = source._lines.count
        let activeStart = max(0, min(source._yBase, total))
        if activeStart < total {
            for idx in activeStart..<total {
                _lines[idx] = BufferLine(snapshotOf: source._lines[idx])
            }
        }
    }

    /// Deep-clones `source` for off-lock resize staging on the parser thread without mutating
    /// `source` or touching `source.yDisp` / `source.stateOwner`.
    init(cloningForOffLockResize source: Buffer, targetCols: Int, initialYDisp: Int) {
        self.hasScrollback = source.hasScrollback
        self._yDisp = initialYDisp
        self.xDisp = source.xDisp
        self._yBase = source._yBase
        self.tabStops = source.tabStops
        self.savedX = source.savedX
        self.savedY = source.savedY
        self.savedOriginMode = source.savedOriginMode
        self.savedMarginMode = source.savedMarginMode
        self.savedWraparound = source.savedWraparound
        self.savedReverseWraparound = source.savedReverseWraparound
        self._marginLeft = source._marginLeft
        self._marginRight = source._marginRight
        self.savedAttr = source.savedAttr
        self.savedCharset = source.savedCharset
        self.xBase = source.xBase
        self._scrollTop = source._scrollTop
        self._scrollBottom = source._scrollBottom
        self.linesTop = source.linesTop
        self._x = source._x
        self._y = source._y
        self.hasPendingWrap = source.hasPendingWrap
        self._cols = source._cols
        self._rows = source._rows
        self.scrollback = source.scrollback
        self._linesWithImagesCount = 0
        self._imageHistoryRows = []
        self._imageRowIndexValid = true
        self.semanticTracker = source.semanticTracker
        self.curAttr = source.curAttr
        self.insertMode = source.insertMode
        self.marginMode = source.marginMode
        self.wraparound = source.wraparound
        self.stateOwner = nil

        let total = source._lines.count
        let cloneCols = max(source._cols, targetCols)
        let list = CircularBufferLineList(maxLength: max(source._lines.maxLength, total))
        for idx in 0..<total {
            if let existing = source._lines.existingLine(at: idx) {
                let copy = BufferLine(from: existing, targetCols: cloneCols, fillData: CharData.Null)
                list.push(copy)
                if copy.images != nil {
                    self._linesWithImagesCount += 1
                    self._imageHistoryRows.insert(source.linesTop + idx)
                }
            } else {
                list.push(BufferLine(cols: cloneCols, fillData: CharData.Null))
            }
        }
        self._lines = list
        self._lines.makeEmpty = { [unowned self] _ in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()
    }
        
    public func getCorrectBufferLength (_ rows: Int) -> Int
    {
        if hasScrollback {
            let correct = rows + (scrollback ?? 0)
            return correct > Int32.max ? Int (Int32.max) : correct
        } else {
            return rows
        }
    }
    
    public func getNullCell (attribute: Attribute? = nil) -> CharData
    {
        let fgbg = attribute == nil ? Attribute.empty : attribute!.justColor ()
        return CharData(attribute: fgbg, scalar: UnicodeScalar(32)!, size: 1)
    }
    
    public func getBlankLine (attribute: Attribute, isWrapped: Bool = false) -> BufferLine
    {
        let cd = CharData (attribute: attribute)
        
        return BufferLine(cols: cols, fillData: cd, isWrapped: isWrapped)
    }
    
    func makeEmptyLine (_ line: Int) -> BufferLine
    {
        return getBlankLine(attribute: CharData.defaultAttr, isWrapped: false)
    }
    
    /**
     * Returns the CharData at the specified position, the screen coordinate is what the user
     * sees.
     */
    public func getChar (at: Position) -> CharData
    {
        let bufferRow = lines [at.row+yDisp]
        let col = at.col
        if col >= bufferRow.count || col < 0 {
            return CharData.Null
        }
        return bufferRow [at.col]
    }

    public func getChar (atBufferRelative: Position) -> CharData
    {
        let bufferRow = lines [atBufferRelative.row]
        let col = atBufferRelative.col
        if col >= bufferRow.count || col < 0 {
            return CharData.Null
        }
        return bufferRow [atBufferRelative.col]
    }

    public func clear ()
    {
        yDisp = 0
        yBase = 0
        xBase = 0
        linesTop = 0
        x = 0
        y = 0

        let hadImages = hasAnyImages
        if hadImages {
            stateOwner?.retireForOffLockRelease(_lines)
        }
        _lines = CircularBufferLineList (maxLength: getCorrectBufferLength(rows))
        _lines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
        setupLinesCallbacks()
        _linesWithImagesCount = 0
        _imageHistoryRows.removeAll(keepingCapacity: false)
        _imageRowIndexValid = true
        if hadImages {
            stateOwner?.imagesDidMutatePlacements()
        }
        semanticTracker.reset()
        lastBufferStorage = (0, 0, 0, 0)
        scrollTop = 0
        scrollBottom = rows - 1

        // Figure out how to do this elegantly
        // SetupTabStops ()
    }
    
    public func softReset ()
    {
        savedAttr = CharData.defaultAttr
        savedY = 0
        savedX = 0
        savedCharset = CharSets.defaultCharset
        marginRight = cols-1
        marginLeft = 0
        savedWraparound = false
        savedOriginMode = false
        savedMarginMode = false
        savedReverseWraparound = false
    }
    
    public var isCursorInViewPort : Bool {
        get {
            let absoluteY = yBase + y
            return absoluteY >= yDisp && absoluteY < yDisp + rows
        }
    }
    
    public func fillViewportRows (attribute : Attribute? = nil)
    {
        // TODO: limitation in original, this does not cope with partial fills, it is either zero or nothing
        if _lines.count != 0 {
            return
        }
        let attr = attribute != nil ? attribute! : CharData.defaultAttr
        for _ in 0..<rows {
            _lines.push (getBlankLine (attribute: attr))
        }
    }
    
    public var isReflowEnabled: Bool {
        return hasScrollback
    }
    
    public func resize (newCols : Int, newRows : Int)
    {
        let newCols = max(2, newCols)
        let newRows = max(1, newRows)
        let rawCursorX = _x
        hasPendingWrap = false

        if !marginMode || marginRight >= cols - 1 {
            marginRight = newCols - 1
            if !marginMode {
                marginLeft = 0
            }
        } else if marginRight > newCols - 1 {
            marginRight = newCols - 1
        }
        if marginLeft > marginRight {
            marginLeft = marginRight
        }

        let wasAtBottom = (yDisp >= _yBase)
        let newMaxLength = getCorrectBufferLength(newRows)
        if newMaxLength > lines.maxLength {
            lines.maxLength = newMaxLength
        }

        if lines.count > 0 {
            // Deal with columns increasing before reflow so destination rows can hold unwrapped cells
            if cols < newCols {
                for i in 0..<lines.count {
                    lines [i].resize (cols: newCols, fillData: CharData.Null)
                }
            }

            var cursorAbsY = _yBase + _y
            if rows < newRows {
                for _ in rows..<newRows {
                    if lines.count < newRows + yBase {
                        if hasScrollback && yBase > 0 {
                            // Pull scrollback history smoothly down into view (iTerm2 behavior)
                            yBase -= 1
                            if wasAtBottom || yDisp > yBase {
                                yDisp = yBase
                            }
                        } else {
                            lines.push (BufferLine (cols: max(cols, newCols), fillData: CharData.Null))
                        }
                    }
                }
            } else if rows > newRows {
                for _ in (newRows..<rows).reversed () {
                    if lines.count > newRows + yBase {
                        let lastIdx = lines.count - 1
                        let lastLine = lines [lastIdx]
                        let isTrailingBlankBelowCursor = lastIdx > cursorAbsY
                            && !lastLine.hasAnyContent()
                            && (lastLine.images?.isEmpty ?? true)
                        if isTrailingBlankBelowCursor {
                            lines.pop ()
                        } else {
                            // Never drop non-blank TUI / subagent status lines below the cursor
                            yBase += 1
                            if wasAtBottom {
                                yDisp = yBase
                            }
                        }
                    }
                }
            }

            // Reduce max length if needed after adjustments, this is done after as it
            // would otherwise cut data from the bottom of the buffer.
            if newMaxLength < lines.maxLength {
                // Trim from the top of the buffer and adjust ybase and ydisp.
                let amountToTrim = lines.count - newMaxLength
                if amountToTrim > 0 {
                    if hasAnyImages {
                        retireImagesInRange(0..<amountToTrim)
                    }
                    evictSemanticMarkers(in: 0..<amountToTrim)
                    lines.trimStart(count: amountToTrim)
                    if hasScrollback || stateOwner != nil {
                        linesTop += amountToTrim
                    }
                    yBase = max (yBase - amountToTrim, 0)
                    yDisp = max (yDisp - amountToTrim, 0)
                    cursorAbsY = max (cursorAbsY - amountToTrim, 0)
                }

                lines.maxLength = newMaxLength
            }

            if wasAtBottom {
                yDisp = yBase
            } else {
                yDisp = min(max(0, yDisp), yBase)
            }

            y = min(max(0, cursorAbsY - yBase), newRows - 1)
            savedX = min (savedX, newCols - 1)
            savedY = min(max(0, savedY), newRows - 1)
            scrollTop = 0
        }

        scrollBottom = newRows - 1
        if tabStops.count > newCols {
            tabStops.removeSubrange (newCols..<tabStops.count)
        } else if tabStops.count < newCols {
            tabStops.append(contentsOf: repeatElement(false, count: newCols - tabStops.count))
        }
        
        if lines.count > 0 && isReflowEnabled && cols != newCols {
            reflow (newCols, newRows, rawCursorX: rawCursorX, wasAtBottom: wasAtBottom)
            if cols > newCols {
                for i in 0..<lines.count {
                    lines [i].resize (cols: newCols, fillData: CharData.Null)
                }
            }
        } else {
            if lines.count > 0 && cols > newCols {
                for i in 0..<lines.count {
                    lines [i].resize (cols: newCols, fillData: CharData.Null)
                }
            }
            x = min(max(0, rawCursorX), newCols - 1)
        }
        
        #if DEBUG
        // DEBUG: Post-condition
        if lines.count > 0 {
            for i in 0..<lines.count {
                let line = lines [i]
                if line.count < newCols {
                    print ("stop here newCols=\(newCols) but the element has: \(line.count)")
                    abort ()
                }
            }
        }
        #endif
        lastBufferStorage = (0, 0, 0, 0)
        rows = newRows
        cols = newCols
    }
    
    public func changeHistorySize (_ newScrollback: Int?)
    {
        _ = changeHistorySizeReturningTrimmedCount(newScrollback)
    }

    @discardableResult
    func changeHistorySizeReturningTrimmedCount (_ newScrollback: Int?) -> Int
    {
        let normalized = newScrollback.map { max(0, $0) }
        self.scrollback = normalized
        self.hasScrollback = normalized != nil

        let newMaxLength = getCorrectBufferLength(rows)
        let oldMaxLength = lines.maxLength
        var trimmedCount = 0

        if newMaxLength != oldMaxLength {
            if newMaxLength > oldMaxLength {
                // Increase buffer size - just update maxLength
                lines.maxLength = newMaxLength
            } else {
                // Decrease buffer size - trim oldest rows while preserving reading anchor
                let amountToTrim = lines.count - newMaxLength
                if amountToTrim > 0 {
                    trimmedCount = amountToTrim
                    let wasAtBottom = (yDisp >= yBase)
                    let oldYBase = yBase
                    if hasAnyImages {
                        retireImagesInRange(0..<amountToTrim)
                    }
                    if let stateOwner {
                        var retiredLines: [BufferLine] = []
                        retiredLines.reserveCapacity(amountToTrim)
                        for idx in 0..<amountToTrim {
                            if let line = lines.existingLine(at: idx) {
                                retiredLines.append(line)
                            }
                        }
                        if !retiredLines.isEmpty {
                            stateOwner.retireForOffLockRelease(retiredLines)
                        }
                    }
                    evictSemanticMarkers(in: 0..<amountToTrim)
                    lines.trimStart(count: amountToTrim)
                    if hasScrollback || stateOwner != nil {
                        linesTop += amountToTrim
                    }
                    yBase = max(oldYBase - amountToTrim, 0)
                    if wasAtBottom {
                        yDisp = yBase
                    } else {
                        yDisp = min(yBase, max(yDisp - amountToTrim, 0))
                    }
                    if amountToTrim > oldYBase {
                        y = max(0, y - (amountToTrim - oldYBase))
                    }
                    lastBufferStorage = (0, 0, 0, 0)
                    semanticTracker.noteLayoutInvalidated()
                }
                lines.maxLength = newMaxLength
            }
        }
        return trimmedCount
    }

    func evictSemanticMarkers(in range: Range<Int>) {
        guard semanticTracker.hasTrackedBlocks else { return }
        let lower = max(0, range.lowerBound)
        let upper = min(lines.count, range.upperBound)
        guard lower < upper else { return }
        for idx in lower..<upper {
            if let markers = lines.existingLine(at: idx)?.semanticMarkers, !markers.isEmpty {
                semanticTracker.noteEvictedMarkers(markers)
            }
        }
    }
    
    func translateBufferLineToString (lineIndex: Int, trimRight: Bool, startCol: Int = 0, endCol: Int = -1, skipNullCellsFollowingWide: Bool = false, characterProvider: ((CharData) -> Character)? = nil) -> String
    {
        let line = _lines [lineIndex]
        return line.translateToString(trimRight: trimRight, startCol: startCol, endCol: endCol, skipNullCellsFollowingWide: skipNullCellsFollowingWide, characterProvider: characterProvider)
    }
    
    func setupTabStops (index: Int = -1, tabStopWidth: Int)
    {
        var idx = index
        
        if idx != -1 {
            if tabStops.count > cols {
                tabStops.removeSubrange(cols...)
            } else {
                for _ in cols..<tabStops.count {
                    tabStops.append(false)
                }
            }
            let from = min (index, cols - 1)
            if !tabStops [from] {
                idx = previousTabStop (from)
            }
        } else {
            tabStops = Array.init (repeating: false, count: cols)
            idx = 0
        }
        for i in stride(from: idx, to: cols, by: tabStopWidth) {
            tabStops [i] = true
        }
    }
    
    func tabSet (pos : Int)
    {
        if pos < tabStops.count {
            tabStops [pos] = true
        }
    }
    
    func tabClear (pos : Int)
    {
        if pos < tabStops.count {
            tabStops [pos] = false
        }
    }
    
    func clearTabStops ()
    {
        tabStops = Array.init (repeating: false, count: tabStops.count)
    }
    
    func previousTabStop (_ index : Int = -1) -> Int
    {
        var idx = index == -1 ? x : index
        while idx > 0 && !tabStops [idx-1] {
            idx = idx - 1
        }
        if idx > 0 {
            idx -= 1
        }
        return idx >= cols ? cols - 1 : idx
    }
    
    func nextTabStop (marginMode: Bool, _ index : Int = -1) -> Int
    {
        // Users marginMode because apparently for tabs, there is no need to have originMode set
        let limit = marginMode ? marginRight : (cols-1)
        var idx = index == -1 ? x : index
        
        repeat {
            idx = idx + 1
            if idx > limit {
                break
            }
            if tabStops [idx] {
                break
            }
        } while idx < limit
        return idx >= limit ? limit : idx
    }
    
    func getWrappedLineTrimmedLength (_ lines: CircularBufferLineList, _ row: Int, _ cols: Int) -> Int
    {
        return getWrappedLineTrimmedLength (lines [row], row == lines.count - 1 ? nil : lines [row + 1], cols)
    }

    func getWrappedLineTrimmedLength (_ lines: [BufferLine], _ row: Int, _ cols: Int) -> Int
    {
        return getWrappedLineTrimmedLength (lines [row], row == lines.count - 1 ? nil : lines [row+1], cols)
    }

    func getWrappedLineTrimmedLength (_ line: BufferLine, _ nextLine: BufferLine?, _ cols: Int) -> Int
    {
        // If this is the last row in the wrapped line, get the actual trimmed length
        if nextLine == nil {
            return line.getTrimmedLength ()
        }

        // Detect whether the following line starts with a wide character and the end of the current line
        // is null, if so then we can be pretty sure the null character should be excluded from the line
        // length]
        let endsInNull = !(line.hasContent (index: cols - 1)) && line.getWidth (index: cols - 1) == 1
        let followingLineStartsWithWide = nextLine?.getWidth (index: 0) == 2

        if endsInNull && followingLineStartsWithWide {
            return cols - 1
        }

        return cols
    }

    func getFinalRowReflowLength (_ line: BufferLine, isCursorRow: Bool, rawCursorX: Int, cols: Int) -> Int
    {
        let reflowLen = line.getReflowTrimmedLength ()
        guard isCursorRow else {
            return reflowLen
        }
        let clampedCursor = min(max(0, rawCursorX), cols)
        return max(reflowLen, min(clampedCursor, line.getTrimmedLength ()))
    }

    private struct WiderReflowPlan {
        var toRemove: [Int]
        var removedAboveCursor: Int
        var removedBeforeYDisp: Int
        var cursorDeltaInsideBlock: Int
        var mappedCursorX: Int?
    }

    private func planWiderReflow (oldCols: Int, newCols: Int, bufferAbsoluteY: Int, rawCursorX: Int, oldYDisp: Int, nullChar: CharData) -> WiderReflowPlan
    {
        var toRemove : [Int] = []
        var removedAboveCursor = 0
        var removedBeforeYDisp = 0
        var cursorDeltaInsideBlock = 0
        var mappedCursorX: Int? = nil

        var y = 0
        while y < lines.count-1 {
            defer { y = y + 1 }
            var i = y + 1
            var nextLine = lines [i]
            if !nextLine.isWrapped {
                continue
            }

            var wrappedLines : [BufferLine] = [lines [y]]
            while i < lines.count && nextLine.isWrapped {
                wrappedLines.append (nextLine)
                i += 1
                if i < lines.count {
                    nextLine = lines [i]
                }
            }

            func sourceRowLength(_ rowInBlock: Int) -> Int {
                if rowInBlock == wrappedLines.count - 1 {
                    return getFinalRowReflowLength(
                        wrappedLines[rowInBlock],
                        isCursorRow: bufferAbsoluteY == (i - 1),
                        rawCursorX: rawCursorX,
                        cols: oldCols
                    )
                }
                return getWrappedLineTrimmedLength(wrappedLines, rowInBlock, oldCols)
            }

            let cursorInBlock = bufferAbsoluteY >= y && bufferAbsoluteY < i
            var logicalCursorOffset = 0
            let oldCursorRowInBlock = bufferAbsoluteY - y
            if cursorInBlock {
                for r in 0..<oldCursorRowInBlock {
                    logicalCursorOffset += sourceRowLength(r)
                }
                logicalCursorOffset += min(max(0, rawCursorX), oldCols)
            }

            let sourceMarkers = wrappedLines.map(\.semanticMarkers)
            let hasSemanticMarkers = sourceMarkers.contains { $0?.isEmpty == false }
            let sourceLengths = hasSemanticMarkers ? (0..<wrappedLines.count).map { sourceRowLength($0) } : []

            // Copy buffer data to new locations
            var destLineIndex = 0
            var destCol = sourceRowLength(destLineIndex)
            var srcLineIndex = 1
            var srcCol = 0
            while srcLineIndex < wrappedLines.count {
                let srcTrimmedLineLength = sourceRowLength(srcLineIndex)
                let srcRemainingCells = srcTrimmedLineLength - srcCol
                let destRemainingCells = newCols - destCol
                let cellsToCopy = min (srcRemainingCells, destRemainingCells)

                if cellsToCopy > 0 && destLineIndex < wrappedLines.count {
                    wrappedLines [destLineIndex].copyFrom (wrappedLines [srcLineIndex], srcCol: srcCol,
                                                           dstCol: destCol, len: cellsToCopy, sanitizeWideBoundaries: false)
                }

                destCol += cellsToCopy
                if destCol == newCols {
                    destLineIndex += 1
                    destCol = 0
                }

                srcCol += cellsToCopy
                if srcCol == srcTrimmedLineLength {
                    srcLineIndex += 1
                    srcCol = 0
                }

                // Make sure the last cell isn't wide, if it is copy it to the current dest
                if destCol == 0 && destLineIndex != 0 && destLineIndex < wrappedLines.count {
                    if wrappedLines [destLineIndex - 1].getWidth(index: newCols - 1) == 2 {
                        wrappedLines [destLineIndex].copyFrom (wrappedLines [destLineIndex - 1], srcCol: newCols - 1, dstCol: destCol, len: 1, sanitizeWideBoundaries: false)
                        destCol += 1
                        wrappedLines [destLineIndex - 1].replaceCells (start: newCols - 1, end: newCols, fillData: nullChar)
                    }
                }
            }

            if destLineIndex < wrappedLines.count {
                wrappedLines [destLineIndex].replaceCells (start: destCol, end: newCols, fillData: nullChar)
            }

            // Work backwards and remove any rows at the end that only contain null cells
            var countToRemove = 0
            var ix = wrappedLines.count - 1
            while ix > 0 {
                defer { ix = ix - 1 }
                if ix > destLineIndex || wrappedLines [ix].getTrimmedLength () == 0 {
                    countToRemove += 1
                } else {
                    break
                }
            }

            if cursorInBlock {
                var keptCount = wrappedLines.count - countToRemove
                var rem = logicalCursorOffset
                var newRowInBlock = 0
                while newRowInBlock < keptCount - 1 {
                    let rowLen = getWrappedLineTrimmedLength (wrappedLines, newRowInBlock, newCols)
                    if rem < rowLen {
                        break
                    }
                    rem -= rowLen
                    newRowInBlock += 1
                }
                if rem >= newCols && countToRemove > 0 {
                    countToRemove -= 1
                    keptCount += 1
                    wrappedLines [keptCount - 1].replaceCells (start: 0, end: newCols, fillData: nullChar)
                    wrappedLines [keptCount - 1].isWrapped = true
                    rem -= getWrappedLineTrimmedLength (wrappedLines, newRowInBlock, newCols)
                    newRowInBlock = keptCount - 1
                }
                cursorDeltaInsideBlock = oldCursorRowInBlock - newRowInBlock
                mappedCursorX = min(max(0, rem), newCols - 1)
            }

            let keptCount = wrappedLines.count - countToRemove
            if keptCount > 0 {
                let paraID = wrappedLines[0].logicalLineID
                var accOffset = 0
                for r in 0..<keptCount {
                    if r > 0 {
                        wrappedLines[r].isWrapped = true
                    }
                    wrappedLines[r].logicalLineID = paraID
                    wrappedLines[r].logicalCellOffset = accOffset
                    if r < keptCount - 1 {
                        accOffset += getWrappedLineTrimmedLength(wrappedLines, r, newCols)
                    }
                }
            }
            if hasSemanticMarkers {
                let effectiveKept = max(1, keptCount)
                var destLengths: [Int] = []
                destLengths.reserveCapacity(effectiveKept)
                var totalCells = sourceLengths.reduce(0, +)
                for r in 0..<effectiveKept {
                    if r < effectiveKept - 1 {
                        let len = getWrappedLineTrimmedLength(wrappedLines, r, newCols)
                        destLengths.append(len)
                        totalCells = max(0, totalCells - len)
                    } else {
                        destLengths.append(totalCells)
                    }
                }
                for r in effectiveKept..<wrappedLines.count {
                    wrappedLines[r].semanticMarkers = nil
                }
                BufferSemanticTracker.remapParagraphMarkers(
                    sourceMarkersByRow: sourceMarkers,
                    sourceRowLengths: sourceLengths,
                    destLines: Array(wrappedLines[0..<effectiveKept]),
                    destRowLengths: destLengths,
                    newCols: newCols
                )
            }

            if countToRemove > 0 {
                let removeStart = y + wrappedLines.count - countToRemove
                toRemove.append (removeStart)
                toRemove.append (countToRemove)
                if i <= bufferAbsoluteY {
                    removedAboveCursor += countToRemove
                }
                if i <= oldYDisp {
                    removedBeforeYDisp += countToRemove
                } else if y < oldYDisp {
                    removedBeforeYDisp += max(0, oldYDisp - removeStart)
                }
            }

            y += wrappedLines.count - 1
        }

        return WiderReflowPlan(
            toRemove: toRemove,
            removedAboveCursor: removedAboveCursor,
            removedBeforeYDisp: removedBeforeYDisp,
            cursorDeltaInsideBlock: cursorDeltaInsideBlock,
            mappedCursorX: mappedCursorX
        )
    }
    
    func reflowWider (_ oldCols: Int, _ oldRows: Int, _ newCols: Int, _ newRows: Int, rawCursorX: Int, wasAtBottom: Bool)
    {
        let oldCursorAbsY = yBase + y
        let oldYDisp = yDisp
        let plan = planWiderReflow(
            oldCols: oldCols,
            newCols: newCols,
            bufferAbsoluteY: oldCursorAbsY,
            rawCursorX: rawCursorX,
            oldYDisp: oldYDisp,
            nullChar: CharData.Null
        )
        let toRemove = plan.toRemove

        if toRemove.count > 0 {
            let layout = CircularList<Int> (maxLength: lines.count)
            layout.makeEmpty = { line in 0 }

            var nextToRemoveIndex = 0
            var nextToRemoveStart = toRemove [nextToRemoveIndex]
            var countRemovedSoFar = 0

            var i = 0
            while i < lines.count {
                if nextToRemoveStart == i {
                    nextToRemoveIndex += 1
                    let countToRemove = toRemove [nextToRemoveIndex]

                    i += countToRemove - 1
                    countRemovedSoFar += countToRemove

                    nextToRemoveStart = Int.max
                    if nextToRemoveIndex < toRemove.count - 1 {
                        nextToRemoveIndex += 1
                        nextToRemoveStart = toRemove [nextToRemoveIndex]
                    }
                } else {
                    layout.push (i)
                }
                i += 1
            }

            let newLayoutLines = CircularBufferLineList (maxLength: lines.maxLength)
            newLayoutLines.makeEmpty = { [unowned self] line in getBlankLine(attribute: CharData.defaultAttr, isWrapped: false) }
            for i in 0..<layout.count {
                newLayoutLines.push (lines [layout [i]])
            }

            for i in 0..<newLayoutLines.count {
                lines [i] = newLayoutLines [i]
            }
            lines.count = layout.count

            while lines.count < newRows {
                lines.push (BufferLine (cols: newCols, fillData: CharData.Null))
            }

            let newCursorAbsY = max(0, min(lines.count - 1, oldCursorAbsY - plan.removedAboveCursor - plan.cursorDeltaInsideBlock))
            let maxValidYBase = max(0, lines.count - newRows)
            yBase = maxValidYBase
            if wasAtBottom {
                yDisp = yBase
            } else {
                yDisp = min(max(0, oldYDisp - plan.removedBeforeYDisp), yBase)
            }
            y = min(max(0, newCursorAbsY - yBase), newRows - 1)
            savedY = min(max(0, savedY), newRows - 1)
        } else if plan.cursorDeltaInsideBlock != 0 {
            let newCursorAbsY = max(0, min(lines.count - 1, oldCursorAbsY - plan.cursorDeltaInsideBlock))
            y = min(max(0, newCursorAbsY - yBase), newRows - 1)
        }

        if let mappedX = plan.mappedCursorX {
            x = mappedX
        } else {
            x = min(max(0, rawCursorX), newCols - 1)
        }
    }
    
    // Gets the new line lengths for a given wrapped line. The purpose of this function it to pre-
    // compute the wrapping points since wide characters may need to be wrapped onto the following line.
    // This function will return an array of numbers of where each line wraps to, the resulting array
    // will only contain the values `newCols` (when the line does not end with a wide character) and
    // `newCols - 1` (when the line does end with a wide character), except for the last value which
    // will contain the remaining items to fill the line.
    // Calling this with a `newCols` value of `1` will lock up.
    func getNewLineLengths (wrappedLines: [BufferLine], oldCols: Int, newCols: Int, lastLineLength: Int? = nil) -> [Int]
    {
        var newLineLengths : [Int] = []

        func rowLength(_ index: Int) -> Int {
            if index == wrappedLines.count - 1, let lastLineLength {
                return lastLineLength
            }
            return getWrappedLineTrimmedLength(wrappedLines, index, oldCols)
        }

        var cellsNeeded = 0
        for i in 0..<wrappedLines.count {
               cellsNeeded += rowLength(i)
        }

        // Use srcCol and srcLine to find the new wrapping point, use that to get the cellsAvailable and
        // linesNeeded
        var srcCol = 0;
        var srcLine = 0;
        var cellsAvailable = 0;
        while cellsAvailable < cellsNeeded {
               if cellsNeeded - cellsAvailable < newCols {
                       // Add the final line and exit the loop
                       newLineLengths.append (cellsNeeded - cellsAvailable)
                       break;
               }

               srcCol += newCols
               while srcLine < wrappedLines.count {
                       let oldTrimmedLength = rowLength(srcLine)
                       if srcCol > oldTrimmedLength {
                               srcCol -= oldTrimmedLength
                               srcLine += 1
                       } else {
                               break
                       }
               }

               let endsWithWide = srcLine < wrappedLines.count &&
                                  srcCol > 0 &&
                                  wrappedLines [srcLine].getWidth(index: srcCol - 1) == 2
               if endsWithWide {
                       srcCol -= 1
               }

               let lineLength = endsWithWide ? newCols - 1 : newCols
               newLineLengths.append (lineLength)
               cellsAvailable += lineLength
        }

        return newLineLengths
    }

    struct InsertionSet {
        var lines: [BufferLine]
        var start: Int
        var isNull: Bool
        public static func Null () -> InsertionSet { InsertionSet (lines: [], start: 0, isNull: true) }
    }
    
    func reflowNarrower (_ oldCols: Int, _ oldRows: Int, _ newCols: Int, _ newRows: Int, rawCursorX: Int, wasAtBottom: Bool)
    {
        var toInsert : [InsertionSet] = []
        var countToInsert = 0

        let origLinesCount = lines.count
        let origYBase = yBase
        let origCursorAbsY = origYBase + self.y
        let origYDisp = yDisp
        var addedAboveCursor = 0
        var addedBeforeYBase = 0
        var addedAboveYDisp = 0
        var cursorDeltaInsideBlock = 0
        var mappedCursorX = min(max(0, rawCursorX), newCols - 1)

        // Go backwards across paragraphs so insertion offsets accumulate cleanly
        var y = lines.count - 1
        while y >= 0 {
            defer { y -= 1 }
            var nextLine = lines [y]
            let lineLength = getFinalRowReflowLength(
                nextLine,
                isCursorRow: y == origCursorAbsY,
                rawCursorX: rawCursorX,
                cols: oldCols
            )
            if !nextLine.isWrapped && lineLength <= newCols {
                continue
            }

            // Gather wrapped lines and adjust y to be the starting line of this logical paragraph
            var wrappedLines : [BufferLine] = [nextLine]
            while nextLine.isWrapped && y > 0 {
                y -= 1
                nextLine = lines [y]
                wrappedLines.insert (nextLine, at: 0)
            }

            let oldWrappedCount = wrappedLines.count
            let lastLineLength = getFinalRowReflowLength(
                wrappedLines [oldWrappedCount - 1],
                isCursorRow: origCursorAbsY == (y + oldWrappedCount - 1),
                rawCursorX: rawCursorX,
                cols: oldCols
            )
            let cursorInBlock = origCursorAbsY >= y && origCursorAbsY < y + oldWrappedCount
            var logicalCursorOffset = 0
            if cursorInBlock {
                let cursorRowInBlock = origCursorAbsY - y
                for r in 0..<cursorRowInBlock {
                    let rLen = (r == oldWrappedCount - 1) ? lastLineLength : getWrappedLineTrimmedLength (wrappedLines, r, oldCols)
                    logicalCursorOffset += rLen
                }
                logicalCursorOffset += min(max(0, rawCursorX), oldCols)
            }

            let sourceMarkers = wrappedLines.map(\.semanticMarkers)
            let hasSemanticMarkers = sourceMarkers.contains { $0?.isEmpty == false }
            let sourceLengths: [Int] = hasSemanticMarkers
                ? (0..<oldWrappedCount).map { r in (r == oldWrappedCount - 1) ? lastLineLength : getWrappedLineTrimmedLength(wrappedLines, r, oldCols) }
                : []

            var destLineLengths = getNewLineLengths (
                wrappedLines: wrappedLines,
                oldCols: oldCols,
                newCols: newCols,
                lastLineLength: lastLineLength
            )
            if destLineLengths.isEmpty {
                if cursorInBlock {
                    cursorDeltaInsideBlock = 0 - (origCursorAbsY - y)
                    mappedCursorX = min(max(0, logicalCursorOffset), newCols - 1)
                }
                continue
            }
            while destLineLengths.count < oldWrappedCount {
                destLineLengths.append(0)
            }
            let linesToAdd = destLineLengths.count - oldWrappedCount

            var newLines : [BufferLine] = []
            if linesToAdd > 0 {
                for _ in 0..<linesToAdd {
                    let newLine = getBlankLine (attribute: CharData.defaultAttr, isWrapped: true)
                    newLines.append (newLine)
                }
            }

            if newLines.count > 0 {
                toInsert.append (InsertionSet (lines: newLines, start: y + oldWrappedCount + countToInsert, isNull: false))
                countToInsert += newLines.count
            }
            for l in newLines {
                wrappedLines.append (l)
            }

            // Copy buffer data to new locations backwards to allow safe in-place expansion
            var destLineIndex = destLineLengths.count - 1
            var destCol = destLineLengths [destLineIndex]
            while destCol == 0 && destLineIndex > 0 {
                destLineIndex -= 1
                destCol = destLineLengths [destLineIndex]
            }

            var srcLineIndex = oldWrappedCount - 1
            var srcCol = lastLineLength
            while srcLineIndex >= 0 && srcCol == 0 {
                srcLineIndex -= 1
                if srcLineIndex >= 0 {
                    srcCol = getWrappedLineTrimmedLength (wrappedLines, srcLineIndex, oldCols)
                }
            }

            while srcLineIndex >= 0 && destLineIndex >= 0 {
                let cellsToCopy = min (srcCol, destCol)
                if cellsToCopy > 0 {
                    wrappedLines [destLineIndex].copyFrom (
                        wrappedLines [srcLineIndex],
                        srcCol: srcCol - cellsToCopy,
                        dstCol: destCol - cellsToCopy,
                        len: cellsToCopy,
                        sanitizeWideBoundaries: false
                    )
                }
                destCol -= cellsToCopy
                if destCol == 0 {
                    destLineIndex -= 1
                    while destLineIndex >= 0 && destLineLengths [destLineIndex] == 0 {
                        destLineIndex -= 1
                    }
                    if destLineIndex >= 0 {
                        destCol = destLineLengths [destLineIndex]
                    }
                }

                srcCol -= cellsToCopy
                while srcCol == 0 && srcLineIndex >= 0 {
                    srcLineIndex -= 1
                    if srcLineIndex >= 0 {
                        srcCol = getWrappedLineTrimmedLength (wrappedLines, srcLineIndex, oldCols)
                    }
                }
            }

            // Clear remaining cells beyond destLineLengths[i] on all rows of this paragraph
            let clearEnd = max(oldCols, newCols)
            let paraID = wrappedLines[0].logicalLineID
            var accOffset = 0
            for i in 0..<wrappedLines.count {
                if i > 0 {
                    wrappedLines [i].isWrapped = true
                }
                wrappedLines [i].logicalLineID = paraID
                wrappedLines [i].logicalCellOffset = accOffset
                let targetLen = i < destLineLengths.count ? destLineLengths [i] : 0
                accOffset += targetLen
                if targetLen < clearEnd {
                    wrappedLines [i].replaceCells (start: targetLen, end: clearEnd, fillData: CharData.Null)
                }
            }
            if hasSemanticMarkers {
                BufferSemanticTracker.remapParagraphMarkers(
                    sourceMarkersByRow: sourceMarkers,
                    sourceRowLengths: sourceLengths,
                    destLines: wrappedLines,
                    destRowLengths: destLineLengths,
                    newCols: newCols
                )
            }

            func addedRowsBeforeBoundary(_ boundaryRow: Int) -> Int {
                guard linesToAdd > 0 else { return 0 }
                if y + oldWrappedCount <= boundaryRow {
                    return linesToAdd
                }
                guard y < boundaryRow else { return 0 }
                var prefixCells = 0
                for r in 0..<(boundaryRow - y) {
                    let rLen = (r == oldWrappedCount - 1) ? lastLineLength : getWrappedLineTrimmedLength (wrappedLines, r, oldCols)
                    prefixCells += rLen
                }
                var newPrefixRows = 0
                var acc = 0
                while newPrefixRows < destLineLengths.count && acc < prefixCells {
                    acc += destLineLengths [newPrefixRows]
                    newPrefixRows += 1
                }
                return max(0, min(linesToAdd, newPrefixRows - (boundaryRow - y)))
            }

            if cursorInBlock {
                var rem = logicalCursorOffset
                var newRowInBlock = 0
                while newRowInBlock < destLineLengths.count - 1 {
                    let rowLen = destLineLengths [newRowInBlock]
                    if rem < rowLen {
                        break
                    }
                    rem -= rowLen
                    newRowInBlock += 1
                }
                cursorDeltaInsideBlock = newRowInBlock - (origCursorAbsY - y)
                mappedCursorX = min(max(0, rem), newCols - 1)
            } else if y + oldWrappedCount <= origCursorAbsY {
                addedAboveCursor += max(0, linesToAdd)
            }

            addedBeforeYBase += addedRowsBeforeBoundary(origYBase)
            addedAboveYDisp += addedRowsBeforeBoundary(origYDisp)
        }

        if countToInsert > 0 {
            let trimmedFromTop = max(0, origLinesCount + countToInsert - lines.maxLength)
            rearrange (toInsert, countToInsert)
            if hasScrollback && trimmedFromTop > 0 {
                linesTop += trimmedFromTop
            }

            let finalCursorAbsY = max(0, min(lines.count - 1, origCursorAbsY + addedAboveCursor + cursorDeltaInsideBlock - trimmedFromTop))

            // Only consume trailing blank padding rows for lines added on the active screen (`addedInViewport`),
            // never for scrollback-only wraps above `origYBase`, so prompts near the top of a cleared screen
            // expand downward smoothly without jumping when history wraps.
            let addedInViewport = max(0, countToInsert - addedBeforeYBase)
            var removablePadding = addedInViewport
            while removablePadding > 0 && lines.count > newRows {
                let lastIdx = lines.count - 1
                let lastLine = lines [lastIdx]
                if lastIdx > finalCursorAbsY && !lastLine.hasAnyContent() && (lastLine.images?.isEmpty ?? true) && (lastLine.semanticMarkers?.isEmpty ?? true) {
                    lines.pop ()
                    removablePadding -= 1
                } else {
                    break
                }
            }

            yBase = max(0, lines.count - newRows)
            if wasAtBottom {
                yDisp = yBase
            } else {
                yDisp = min(max(0, origYDisp + addedAboveYDisp - trimmedFromTop), yBase)
            }
            self.y = min(max(0, finalCursorAbsY - yBase), newRows - 1)
            savedY = min(max(0, savedY), newRows - 1)
        } else if cursorDeltaInsideBlock != 0 {
            let finalCursorAbsY = max(0, min(lines.count - 1, origCursorAbsY + cursorDeltaInsideBlock))
            self.y = min(max(0, finalCursorAbsY - yBase), newRows - 1)
        }

        self.x = mappedCursorX
    }

    func rearrange (_ toInsert: [InsertionSet], _ countToInsert: Int)
    {
        // Rearrange lines in the buffer if there are any insertions, this is done at the end rather
        // than earlier so that it's a single O(n) pass through the buffer, instead of O(n^2) from many
        // costly calls to CircularList.splice.
        if toInsert.count > 0 {
            // Record buffer insert events and then play them back backwards so that the indexes are
            // correct
            // let insertEvents : [Int] = []

            // Record original lines so they don't get overridden when we rearrange the list
            let originalLines = CircularBufferLineList (maxLength: lines.maxLength)
            for i in 0..<lines.count {
                originalLines.push (lines [i])
            }

            let originalLinesLength = lines.count

            var originalLineIndex = originalLinesLength - 1
            var nextToInsertIndex = 0
            var nextToInsert = toInsert [nextToInsertIndex]
            lines.count = min (lines.maxLength, lines.count + countToInsert)
        
            var countInsertedSoFar = 0
            var i = min (lines.maxLength - 1, originalLinesLength + countToInsert - 1)
            while i >= 0 {
                defer { i = i-1 }
                if !nextToInsert.isNull && nextToInsert.start > originalLineIndex + countInsertedSoFar {
                        // Insert extra lines here, adjusting i as needed
                    for nexti in (0..<nextToInsert.lines.count).reversed() {
                        if i < 0 {
                            // if we reflow and the content has to be scrolled back past the beginning
                            // of the buffer then we end up loosing those lines
                            break
                        }
                        lines [i] = nextToInsert.lines [nexti]
                        i -= 1
                    }

                    i += 1

                    countInsertedSoFar += nextToInsert.lines.count
                    if nextToInsertIndex < toInsert.count - 1 {
                        nextToInsertIndex += 1
                       nextToInsert = toInsert [nextToInsertIndex]
                    } else {
                        nextToInsert = InsertionSet.Null ()
                    }
                } else {
                    lines [i] = originalLines [originalLineIndex]
                    originalLineIndex -= 1
                }
            }
        }
    }
    
    func reflow (_ newCols: Int, _ newRows: Int, rawCursorX: Int, wasAtBottom: Bool)
    {
        if cols == newCols {
            return
        }

        if newCols > cols {
            reflowWider (cols, rows, newCols, newRows, rawCursorX: rawCursorX, wasAtBottom: wasAtBottom)
        } else {
            reflowNarrower (cols, rows, newCols, newRows, rawCursorX: rawCursorX, wasAtBottom: wasAtBottom)
        }
        if hasAnyImages {
            recalculateLinesWithImagesCount()
        }
        semanticTracker.noteReflowInvalidated()
    }
    
    
    func dump ()
    {
        var str = ""
        str += "xDisp=\(xDisp), yDisp=\(yDisp), xBase=\(xBase), yBase=\(yBase)\n"
        str += "scrollTop=\(scrollTop) scrollBottom=\(scrollBottom)\n"
        str += "count=\(lines.count) maxLength=\(lines.maxLength)\n"
        for i in 0..<_lines.getArray().count {
            var txt: String
            if let r = _lines.getArray()[i] {
                txt = r.debugDescription.replacingOccurrences(of: "\u{0}", with: " ")
            } else {
                txt = "<empty>"
            }
            let flag = i >= yDisp ? ">>" : "  "
            let istr = String (format: "%03d", i)
            let cstr = String (format: "%03d", _lines.debugGetCyclicIndex(i))
            str += "[\(istr):\(cstr)]\(flag)\(txt)\n"
        }
        let file = "/Users/miguel/Downloads/Logs/dump-\(UUID().uuidString)"
        do {
            try str.write(to: URL.init (fileURLWithPath: file), atomically: false, encoding: .utf8)

        } catch {
            print ("Could not log the dump() contents to \(file)")
        }
    }
    
    // This variable holds the last location that we poked a Character on.   This is required
    // because combining unicode characters come after the character, so we need to poke back
    // at this location.   We track the buffer (so we can distinguish Alt/Normal), the buffer line
    // that we fetched, and the column.
    var lastBufferStorage: (y: Int, x: Int, cols: Int, rows: Int) = (0, 0, 0, 0)

    /// Bulk-inserts ASCII characters (all width-1, non-combining).
    /// Returns number of bytes consumed. Returns 0 if insert mode is active.
    func insertAsciiRun(_ bytes: ArraySlice<UInt8>, attribute: Attribute) -> Int {
        guard !insertMode else { return 0 }
        let right = marginMode ? _marginRight : _cols - 1
        var consumed = 0
        var idx = bytes.startIndex

        while idx < bytes.endIndex {
            if _x > right {
                guard wraparound else { break }
                _x = marginMode ? _marginLeft : 0
                if _y >= _scrollBottom {
                    scroll(true)
                } else {
                    let prevLine = _lines[_y + _yBase]
                    _y += 1
                    let curLine = _lines[_y + _yBase]
                    curLine.isWrapped = true
                    curLine.logicalLineID = prevLine.logicalLineID
                    curLine.logicalCellOffset = prevLine.logicalCellOffset + prevLine.getTrimmedLength()
                }
            }
            let available = right - _x + 1
            let runLen = min(available, bytes.endIndex - idx)
            let row = _lines[_y + _yBase]
            if _x > 0 && _x < _cols && row[_x].width == 0 && row[_x - 1].width == 2 {
                row[_x - 1] = CharData(attribute: row[_x - 1].attribute)
            }
            let runEnd = _x + runLen
            if runEnd > 0 && runEnd < _cols && row[runEnd].width == 0 && row[runEnd - 1].width == 2 {
                row[runEnd] = CharData(attribute: row[runEnd].attribute)
            }
            // One generation per contiguous edit, including long log lines.
            row.loadCells { cells in
                for i in 0..<runLen {
                    cells[_x + i] = CharData(attribute: attribute, code: Int32(bytes[idx + i]), size: 1)
                }
            }
            _x += runLen
            hasPendingWrap = (_x > right)
            consumed += runLen
            idx += runLen
        }
        if consumed > 0 {
            lastBufferStorage = (_y + _yBase, _x - 1, _cols, _rows)
        }
        return consumed
    }

    func insertCharacter(_ charData: CharData) {
        var chWidth = Int (charData.width)
        
        let right = marginMode ? _marginRight : _cols - 1
        // goto next line if ch would overflow
        // TODO: needs a global min terminal width of 2
        // FIXME: additionally ensure chWidth fits into a line
        //   -->  maybe forbid cols<xy at higher level as it would
        //        introduce a bad runtime penalty here
        if _x + chWidth - 1 > right {
            // autowrap - DECAWM
            // automatically wraps to the beginning of the next line
            if wraparound {
                _x = marginMode ? _marginLeft : 0
                
                if _y >= _scrollBottom {
                    scroll (true)
                } else {
                    // The line already exists (eg. the initial viewport), mark it as a
                    // wrapped line
                    let prevLine = _lines[_y + _yBase]
                    _y += 1
                    let curLine = _lines [_y + _yBase]
                    curLine.isWrapped = true
                    curLine.logicalLineID = prevLine.logicalLineID
                    curLine.logicalCellOffset = prevLine.logicalCellOffset + prevLine.getTrimmedLength()
                }
                // row changed, get it again
            } else {
                if (chWidth == 2) {
                    // FIXME: check for xterm behavior
                    // What to do here? We got a wide char that does not fit into last cell
                    return
                }
                // FIXME: Do we have to set buffer.x to cols - 1, if not wrapping?
                _x = right
            }
        }
        let bufferRow = _lines[_y+_yBase]

        // insert mode: move characters to right
        if insertMode {
            var empty = CharData.Null
            empty.attribute = curAttr
            // right shift cells according to the width
            bufferRow.insertCells (pos: _x, n: chWidth, rightMargin: marginMode ? _marginRight : _cols-1, fillData: empty)
            // test last cell - since the last cell has only room for
            // a halfwidth char any fullwidth shifted there is lost
            // and will be set to eraseChar
            let lastCell = bufferRow [_cols - 1]
            if lastCell.width == 2 {
                bufferRow [_cols - 1] = empty
            }
        }

        // write current char to buffer and advance cursor
        lastBufferStorage = (_y + _yBase, _x, _cols, _rows)
        if _x >= _cols {
            _x = _cols-1
        }
        if !insertMode {
            let writeEnd = min(_cols, _x + max(1, chWidth))
            if _x > 0 && _x < _cols && bufferRow[_x].width == 0 && bufferRow[_x - 1].width == 2 {
                bufferRow[_x - 1] = CharData(attribute: bufferRow[_x - 1].attribute)
            }
            if writeEnd > 0 && writeEnd < _cols && bufferRow[writeEnd].width == 0 && bufferRow[writeEnd - 1].width == 2 {
                bufferRow[writeEnd] = CharData(attribute: bufferRow[writeEnd].attribute)
            }
        }
        bufferRow[_x] = charData
        _x += 1

        // fullwidth char - also set next cell to placeholder stub and advance cursor
        // for graphemes bigger than fullwidth we can simply loop to zero
        // we already made sure above, that buffer.x + chWidth will not overflow right
        if chWidth > 1 {
            let wideEmpty = CharData(attribute: curAttr, scalar: UnicodeScalar(0)!, size: 0)
            chWidth -= 1
            while chWidth != 0 && _x < _cols {
                bufferRow [_x] = wideEmpty
                _x += 1
                chWidth -= 1
            }
        }
        hasPendingWrap = (_x > right)
        
    }
    
    func dumpConsole ()
    {
        let debugBuffer = self
        for y in 0..<debugBuffer._lines.maxLength {
            let flag = y == debugBuffer.yDisp ? "D" : " "
            let yb   = y == debugBuffer.yBase ? "B" : " "
            let istr = String (format: "%03d", y)
            let cstr = String (format: "%03d", debugBuffer._lines.debugGetCyclicIndex(y))
        
            print ("[\(istr):\(cstr)]\(flag)\(yb) \(debugBuffer._lines.getArray() [y].debugDescription)")
        }
    }    
}

