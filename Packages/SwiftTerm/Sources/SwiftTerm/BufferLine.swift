//
//  BufferLine.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/26/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation
import os

/// BufferLines represents a single line of text displayed on the terminal

public final class BufferLine: CustomDebugStringConvertible {
    public enum RenderLineMode: Sendable, Hashable {
        /// Render each character using a single cell
        case single
        /// Render character using two cells
        case doubleWidth
        /// Render the top of a character using two cells
        case doubledTop
        /// Renders the bottom of a character, using two cells
        case doubledDown
    }
    // Reserve disjoint ranges so a line's generation is also a stable global
    // row-cache key. Most character writes never touch the shared allocator.
    private static let strideSize: UInt64 = 4096
    private static let identitySequence = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static func allocateCacheIdentity() -> UInt64 {
        identitySequence.withLock { $0 += strideSize; return $0 }
    }

    private func advanceGeneration() {
        let next = contentGeneration + 1
        contentGeneration = next % Self.strideSize == 0 ? Self.allocateCacheIdentity() : next
    }

    var isWrapped: Bool {
        didSet {
            if isWrapped != oldValue { renderVersion &+= 1 }
        }
    }
    public private(set) var cacheIdentity: UInt64
    /// Stable monotonic paragraph identifier inherited across soft-wrapped continuation rows
    /// and preserved across width reflows for deterministic reading/selection anchors.
    var logicalLineID: UInt64
    /// Starting cell offset of this row within its logical paragraph (`0` for non-wrapped lines).
    var logicalCellOffset: Int = 0
    /// Parser-owned. Unlike the legacy renderVersion this never resets on recycle.
    public private(set) var contentGeneration: UInt64 = 0
    public internal(set) var renderVersion: UInt64 = 0 {
        didSet { advanceGeneration() }
    }
    var renderMode: RenderLineMode = .single {
        didSet {
            if renderMode != oldValue { renderVersion &+= 1 }
        }
    }
    private var data: UnsafeMutableBufferPointer<CharData>
    private var dataSize: Int

    private var fillCharacter: CharData //used to initialise data

    var images: [TerminalImage]? = nil {
        didSet {
            if images != nil || oldValue != nil { renderVersion &+= 1 }
        }
    }

    var semanticMarkers: [BufferLineSemanticMarker]? = nil {
        didSet { if semanticMarkers != oldValue { advanceGeneration() } }
    }

    public init (cols: Int, fillData: CharData? = nil, isWrapped: Bool = false)
    {
        self.fillCharacter = (fillData == nil) ? CharData.Null : fillData!
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
        buf.initialize(repeating: fillCharacter)
        data = buf
        dataSize = cols
        self.isWrapped = isWrapped
        self.cacheIdentity = Self.allocateCacheIdentity()
        self.logicalLineID = self.cacheIdentity
        self.logicalCellOffset = 0
        self.contentGeneration = cacheIdentity
    }

    public init (from other: BufferLine)
    {
        fillCharacter = other.fillCharacter
        isWrapped = other.isWrapped
        renderMode = other.renderMode
        images = other.images
        semanticMarkers = other.semanticMarkers
        let otherSize = other.dataSize
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: otherSize)
        #if os(Linux) || os(Windows)
        for i in 0..<otherSize {
            buf.initializeElement(at: i, to: other.data[i])
        }
        #else
        _ = buf.initialize(fromContentsOf: other.data[0..<otherSize])
        #endif
        
        data = buf
        dataSize = otherSize
        self.cacheIdentity = Self.allocateCacheIdentity()
        self.logicalLineID = other.logicalLineID
        self.logicalCellOffset = other.logicalCellOffset
        self.contentGeneration = cacheIdentity
        self.renderVersion = 0
    }

    /// Clones a line directly into a buffer of `targetCols` cells (zero double allocation on widen-reflow).
    init (from other: BufferLine, targetCols: Int, fillData: CharData)
    {
        fillCharacter = other.fillCharacter
        isWrapped = other.isWrapped
        renderMode = other.renderMode
        images = other.images
        semanticMarkers = other.semanticMarkers
        let copyCount = min(other.dataSize, targetCols)
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: targetCols)
        #if os(Linux) || os(Windows)
        for i in 0..<copyCount {
            buf.initializeElement(at: i, to: other.data[i])
        }
        #else
        if copyCount > 0 {
            _ = buf.initialize(fromContentsOf: other.data[0..<copyCount])
        }
        #endif
        if copyCount < targetCols {
            for i in copyCount..<targetCols {
                buf.initializeElement(at: i, to: fillData)
            }
        }
        data = buf
        dataSize = targetCols
        self.cacheIdentity = Self.allocateCacheIdentity()
        self.logicalLineID = other.logicalLineID
        self.logicalCellOffset = other.logicalCellOffset
        self.contentGeneration = cacheIdentity
        self.renderVersion = 0
    }

    init (snapshotOf other: BufferLine)
    {
        fillCharacter = other.fillCharacter
        isWrapped = other.isWrapped
        renderMode = other.renderMode
        images = other.images
        semanticMarkers = other.semanticMarkers
        let otherSize = other.dataSize
        let buf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: otherSize)
        #if os(Linux) || os(Windows)
        for i in 0..<otherSize {
            buf.initializeElement(at: i, to: other.data[i])
        }
        #else
        _ = buf.initialize(fromContentsOf: other.data[0..<otherSize])
        #endif

        data = buf
        dataSize = otherSize
        self.cacheIdentity = other.cacheIdentity
        self.logicalLineID = other.logicalLineID
        self.logicalCellOffset = other.logicalCellOffset
        self.renderVersion = other.renderVersion
        self.contentGeneration = Self.allocateCacheIdentity()
    }

    deinit {
        data.deinitialize()
        data.deallocate()
    }

    /// Returns the number of CharData cells in this row
    public var count: Int { dataSize }

    // Synchronous bulk access only. Neither pointer may escape its closure.
    func withCells<R>(_ body: (UnsafeBufferPointer<CharData>) throws -> R) rethrows -> R {
        try body(UnsafeBufferPointer(start: data.baseAddress, count: dataSize))
    }

    func loadCells(_ body: (UnsafeMutableBufferPointer<CharData>) throws -> Void) rethrows {
        defer { renderVersion &+= 1 }
        try body(UnsafeMutableBufferPointer(start: data.baseAddress, count: dataSize))
    }

    public func getData() -> [CharData] {
        Array(data[0..<dataSize])
    }

    /// Accesses the CharIndex at the specified position
    public subscript (index : Int /*, callingMethod: String = #function */) -> CharData {
        get {
            // The x value in a buffer can point beyond the column, due to the way that we allow
            // buffer.x to grow (this is to support some wrapmodes and write on the edge)
            guard dataSize > 0 else { return fillCharacter }
            return data[min(max(0, index), dataSize - 1)]
        }
        set(value) {
            guard dataSize > 0 else { return }
            if index >= dataSize {
                print("BufferLine: You passed an index out of range, adjusting to prevent crash, but you should debug")
            }
            data[min(max(0, index), dataSize - 1)] = value
            renderVersion &+= 1
        }
    }

    /// Returns the number of character cells the element at this position occupies.
    public func getWidth (index: Int) -> Int {
        guard index >= 0 && index < dataSize else { return 1 }
        return Int (data [index].width)
    }

    func clear(with attribute: Attribute) {
        let empty = CharData(attribute: attribute)
        data.update(repeating: empty)
        isWrapped = false
        renderMode = .single
        images = nil
        semanticMarkers = nil
        cacheIdentity = Self.allocateCacheIdentity()
        logicalLineID = cacheIdentity
        logicalCellOffset = 0
        contentGeneration = cacheIdentity
        renderVersion = 0
    }
    /// Test whether contains any chars.
    public func hasContent (index: Int) -> Bool {
        guard index >= 0 && index < dataSize else {
            return false
        }
        return data [index].code != 0 || data [index].attribute != CharData.defaultAttr;
    }

    /// True if the buffer line has any values stored in it, false otherwise
    public func hasAnyContent () -> Bool {
        for i in 0..<dataSize {
            if hasContent(index: i) {
                return true
            }
        }
        return false
    }

    /// Cleans up orphaned half-cells when mutating `[start..<end]` would cleave a 2-cell wide character.
    private func sanitizeWideBoundariesBeforeMutation(start: Int, end: Int) {
        guard start < end, dataSize > 0 else { return }
        if start > 0 && start < dataSize && data[start].width == 0 && data[start - 1].width == 2 {
            data[start - 1] = CharData(attribute: data[start - 1].attribute)
        }
        if end > 0 && end < dataSize && data[end].width == 0 && data[end - 1].width == 2 {
            data[end] = CharData(attribute: data[end].attribute)
        }
    }

    /// Repeatedly inserts a CharData elements into the buffer line.
    /// - Parameters:
    ///  - pos: position where to insert the data
    ///  - n: the number of times the data is inserted
    ///  - fillData: the data that will be filled into the line
    public func insertCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        let len = min(dataSize, rightMargin + 1)
        guard len > 0, n > 0 else { return }
        let pos = pos % len
        sanitizeWideBoundariesBeforeMutation(start: pos, end: len)
        if n < len - pos {
            for i in (0..<len-pos-n).reversed() {
                data [pos+n+i] = data [pos+i]
            }
            for i in 0..<n {
                data [pos+i] = fillData
            }
        } else {
            for i in pos..<len {
                data [i] = fillData
            }
        }
        if data[len - 1].width == 2 {
            data[len - 1] = CharData(attribute: data[len - 1].attribute)
        }
        renderVersion &+= 1
    }

    /// Removes the cells at the specified position, shifting data leftwards
    public func deleteCells (pos: Int, n: Int, rightMargin: Int, fillData: CharData)
    {
        let len = min(dataSize, rightMargin + 1)
        guard len > 0, n > 0 else { return }
        let p = pos % len
        sanitizeWideBoundariesBeforeMutation(start: p, end: len)
        let shiftEnd = min(len, p + n)
        if shiftEnd < len && data[shiftEnd].width == 0 && shiftEnd > 0 && data[shiftEnd - 1].width == 2 {
            data[shiftEnd] = CharData(attribute: data[shiftEnd].attribute)
        }
        if n < len - p {
            for i in 0..<len-p-n {
                data [p+i] = data [p+n+i]
            }
            for i in len-n..<len {
                data [i] = fillData
            }
        } else {
            for i in p..<len {
                data [i] = fillData
            }
        }
        renderVersion &+= 1
    }

    /// Replaces the cells in the start to end range with the specified fill data
    public func replaceCells (start: Int, end: Int, fillData : CharData)
    {
        let length = dataSize
        let clampedStart = max(0, start)
        let clampedEnd = min(length, end)
        guard clampedStart < clampedEnd else { return }
        sanitizeWideBoundariesBeforeMutation(start: clampedStart, end: clampedEnd)
        var idx = clampedStart
        while idx < clampedEnd {
            data [idx] = fillData
            idx += 1
        }
        renderVersion &+= 1
    }

    /// Resizes the buffer line, if the new size is larger, the empty region is filled with
    /// `fillData` values, if it is smaller, the data is trimmed
    public func resize (cols: Int, fillData: CharData)
    {
        let len = dataSize
        if len == cols {
            return
        }

        if cols > len {
            let newBuf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
            
            // Copy existing data
#if os(Linux) || os(Windows)
            if len > 0 {
                for i in 0..<len {
                    newBuf.initializeElement(at: i, to: data[i])
                }
            }
#else
            if len > 0 {
                _ = newBuf.initialize(fromContentsOf: data[0..<len])
            }
#endif
            
            // Fill remainder with fillData
            for i in len..<cols {
                newBuf.initializeElement(at: i, to: fillData)
            }
            data.deallocate()
            data = newBuf
            dataSize = cols
        } else {
            if cols > 0 {
                let newBuf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: cols)
#if os(Linux) || os(Windows)
                for i in 0..<cols {
                    newBuf.initializeElement(at: i, to: data[i])
                }
#else
                _ = newBuf.initialize(fromContentsOf: data[0..<cols])
#endif
                data.deinitialize()
                data.deallocate()
                data = newBuf
                dataSize = cols
            } else {
                data.deinitialize()
                data.deallocate()
                data = UnsafeMutableBufferPointer<CharData>.allocate(capacity: 0)
                dataSize = 0
            }
        }
        renderVersion &+= 1
    }

    /// Fills the entire bufferline with the specified ``CharData``
    public func fill (with: CharData)
    {
        data.update(repeating: with)
        renderVersion &+= 1
    }

    /// Fills the specified region of the bufferline with the specified ``CharData``
    /// - Parameters:
    ///  - with: the ``CharData`` to fill the region with
    ///  - atCol: starting column to fill at
    ///  - len: number of columns to fill
    public func fill (with: CharData, atCol: Int, len: Int)
    {
        let start = max(0, atCol)
        let end = min(dataSize, atCol + max(0, len))
        guard start < end else { return }
        sanitizeWideBoundariesBeforeMutation(start: start, end: end)
        for col in start..<end { data[col] = with }
        renderVersion &+= 1
    }

    /// Fills the current BufferLine with the contents of another BufferLine.
    public func copyFrom (line: BufferLine)
    {
        let srcSize = line.dataSize
        if data.count < srcSize {
            data.deinitialize()
            data.deallocate()
            let newBuf = UnsafeMutableBufferPointer<CharData>.allocate(capacity: srcSize)
#if os(Linux) || os(Windows)
            for i in 0..<srcSize {
                newBuf.initializeElement(at: i, to: line.data[i])
            }
#else
            _ = newBuf.initialize(fromContentsOf: line.data[0..<srcSize])
#endif
            data = newBuf
        } else {
            for i in 0..<srcSize {
                data[i] = line.data[i]
            }
        }
        dataSize = srcSize
        isWrapped = line.isWrapped
        logicalLineID = line.logicalLineID
        logicalCellOffset = line.logicalCellOffset
        renderMode = line.renderMode
        images = line.images
        semanticMarkers = line.semanticMarkers
        renderVersion &+= 1
    }

    /// Returns the trimmed length in terms of cells used from the BufferLine
    ///
    public func getTrimmedLength () -> Int
    {
        for i in (0..<dataSize).reversed() {
            if data [i].code != 0 {
                return i + Int(data[i].width)
            }
        }
        return 0
    }

    /// Returns the cell count excluding trailing empty cells (`code == 0`) and trailing unstyled
    /// ASCII spaces (`code == 32` with default attributes and no OSC 8 payload), used on the final
    /// row of a logical paragraph during width reflow so shell `PROMPT_SP` / TUI space-padding does
    /// not wrap into phantom blank continuation rows when narrowing.
    func getReflowTrimmedLength () -> Int
    {
        for i in (0..<dataSize).reversed() {
            let cell = data [i]
            if cell.code == 0 {
                continue
            }
            if cell.code == 32 && cell.attribute == CharData.defaultAttr && !cell.hasPayload {
                continue
            }
            return i + Int(cell.width)
        }
        return 0
    }

    /// Copies a range of CharData elements from another bufferline into this one
    /// - Parameters:
    ///  - src: the buffer line to copy from
    ///  - srcCol: the column index in the other buffer line
    ///  - dstCol: the destination in this buffer line
    ///  - len: the number of elements to copy
    public func copyFrom (_ src: BufferLine, srcCol: Int, dstCol: Int, len: Int, sanitizeWideBoundaries: Bool = true)
    {
        guard len > 0, dataSize > 0, src.dataSize > 0 else { return }
        let safeSrcCol = max(0, srcCol)
        let safeDstCol = max(0, dstCol)
        let effectiveLen = min(len, min(src.dataSize - safeSrcCol, dataSize - safeDstCol))
        guard effectiveLen > 0 else { return }

        let dstEnd = safeDstCol + effectiveLen
        let leftBrokenAttr: Attribute? = (sanitizeWideBoundaries && safeDstCol > 0 && data[safeDstCol].width == 0 && data[safeDstCol - 1].width == 2)
            ? data[safeDstCol - 1].attribute
            : nil
        let rightBrokenAttr: Attribute? = (sanitizeWideBoundaries && dstEnd < dataSize && data[dstEnd].width == 0 && data[dstEnd - 1].width == 2)
            ? data[dstEnd].attribute
            : nil

        if src === self && safeSrcCol > safeDstCol {
            // Overlapping forward copy: go left-to-right (already safe)
            for i in 0..<effectiveLen {
                data[safeDstCol + i] = data[safeSrcCol + i]
            }
        } else if src === self && safeSrcCol < safeDstCol {
            // Overlapping backward copy: go right-to-left to avoid clobbering
            for i in stride(from: effectiveLen - 1, through: 0, by: -1) {
                data[safeDstCol + i] = data[safeSrcCol + i]
            }
        } else if !(src === self && safeSrcCol == safeDstCol) {
            for i in 0..<effectiveLen {
                data[safeDstCol + i] = src.data[safeSrcCol + i]
            }
        }

        if sanitizeWideBoundaries {
            if let attr = leftBrokenAttr {
                data[safeDstCol - 1] = CharData(attribute: attr)
            }
            if let attr = rightBrokenAttr {
                data[dstEnd] = CharData(attribute: attr)
            }
            if data[safeDstCol].width == 0 {
                data[safeDstCol] = CharData(attribute: data[safeDstCol].attribute)
            }
            if data[dstEnd - 1].width == 2 {
                data[dstEnd - 1] = CharData(attribute: data[dstEnd - 1].attribute)
            }
        }
        renderVersion &+= 1
    }

    /// Returns the contents of the line as a string in the specified range
    /// - Parameter trimRight: if `true`, then this will trim any empty space from the right side
    /// of the terminal, otherwise, blanks will be included
    /// - Parameter startCol: the starting column to copy the data from, defaults toe zero if not provided
    /// - Parameter endCol: the end column (not included) to consume.  If the value -1, this copies all the way to the end
    /// - Returns: a string containing the contents of the BufferLine from [startCol..<endCol]
    public func translateToString (trimRight: Bool = false, startCol: Int = 0, endCol: Int = -1, skipNullCellsFollowingWide: Bool = false, characterProvider: ((CharData) -> Character)? = nil) -> String
    {
        var ec = endCol == -1 ? dataSize : endCol
        if trimRight {
            ec = max (startCol, min (ec, getTrimmedLength()))
        }
        let limit = max(ec, startCol)
        if !skipNullCellsFollowingWide {
            var result = ""
            for i in startCol..<limit {
                let character = characterProvider?(data [i]) ?? data [i].getCharacter ()
                result.append (character)
            }
            return result
        }
        var result = ""
        var idx = startCol
        while idx < limit {
            if idx > 0 && data [idx].code == 0 && data [idx-1].width == 2 {
                idx += 1
                continue
            }
            let cell = data [idx]
            let character = characterProvider?(cell) ?? cell.getCharacter ()
            result.append (character)
            if cell.width == 2 {
                let nextIndex = idx + 1
                if nextIndex < limit && data [nextIndex].code == 0 {
                    idx += 2
                    continue
                }
            }
            idx += 1
        }
        return result
    }

    /// Attaches the specified terminal image to this buffer line.
    /// This method is internal - use Buffer.attachImage() to attach images with proper tracking.
    func attach (image: TerminalImage) {
        if var imageArray = self.images {
            imageArray.append (image)
            images = imageArray
        } else {
            images = [image]
        }
        renderVersion &+= 1
    }

    public var debugDescription: String {
        get {
            translateToString()
        }
    }
}

