//
//  CircularList.swift
//  SwiftTerm
//
//  Created by Miguel de Icaza on 3/25/19.
//  Copyright © 2019 Miguel de Icaza. All rights reserved.
//

import Foundation

enum ArgumentError : Error {
    case invalidArgument(String)
}

class CircularList<T> {
    private var array: [T?]
    private var startIndex: Int
    var count: Int {
        get {
            return _count
        }
        set {
            let clamped = max(0, min(newValue, maxLength))
            if clamped > array.count {
                let start = array.count
                for _ in start..<clamped {
                    array.append (nil)
                }
            } else if clamped < _count && !array.isEmpty {
                for i in clamped..<_count {
                    array[getCyclicIndex(i)] = nil
                }
            }
            _count = clamped
        }
    }

    private var _count: Int
    var maxLength: Int {
        didSet {
            if maxLength != oldValue {
                let safeMax = max(0, maxLength)
                let empty : T? = nil
                var newArray = Array(repeating: empty, count: safeMax)
                let top = array.isEmpty ? 0 : min(safeMax, _count)
                for i in 0..<top {
                    newArray [i] = array [getCyclicIndex(i)]
                }
                startIndex = 0
                array = newArray
                _count = top
                return
            }
        }
    }

    ///
    /// This method is called to fill a slot that might be empty on demand, gets a -1 for a row that
    /// does not exist, or the index requested otherwise
    //
    var makeEmpty: ((_ idx: Int) -> T)? = nil

    public init (maxLength: Int)
    {
        let safeMax = max(0, maxLength)
        array = Array.init(repeating: nil, count: safeMax)
        self.maxLength = safeMax
        self._count = 0
        self.startIndex = 0
    }

    @inline(__always)
    private func getCyclicIndex(_ index: Int) -> Int {
        let cap = array.count
        let raw = (startIndex &+ index) % cap
        return raw >= 0 ? raw : raw + cap
    }

    func debugGetCyclicIndex(_ index: Int) -> Int {
        guard !array.isEmpty else { return 0 }
        return getCyclicIndex(index)
    }

    subscript (index: Int) -> T {
        get {
            guard !array.isEmpty, index >= 0, index < array.count else {
                return makeEmpty! (-1)
            }
            let idx = getCyclicIndex(index)
            if let p = array [idx] {
                return p
            } else {
                let new = makeEmpty! (index)
                array [idx] = new
                return new
            }
        }
        set (newValue){
            guard !array.isEmpty, index >= 0, index < array.count else {
                return
            }
            array [getCyclicIndex(index)] = newValue
        }
    }

    func push (_ value: T)
    {
        guard !array.isEmpty else { return }
        array [getCyclicIndex(_count)] = value
        if _count == array.count {
            startIndex = (startIndex + 1) % array.count
        } else {
            _count += 1
        }
    }

    func recycle ()
    {
        if _count != maxLength || array.isEmpty {
            print ("can only recycle when the buffer is full")
            abort ()
        }
        let index = getCyclicIndex(_count)
        startIndex = (startIndex + 1) % maxLength
        array [index] = makeEmpty! (-1)
    }

    @discardableResult
    func pop () -> T {
        let idx = getCyclicIndex(_count - 1)
        let v = array [idx]!
        array [idx] = nil
        _count -= 1
        return v
    }

    func splice (start: Int, deleteCount: Int, items: [T], change: (Int) -> Void)
    {
        guard !array.isEmpty else { return }
        let clampedStart = max(0, min(start, _count))
        let actualDelete = max(0, min(deleteCount, _count - clampedStart))
        if actualDelete > 0 {
            var i = clampedStart
            let limit = _count - actualDelete
            while i < limit {
                array [getCyclicIndex(i)] = array [getCyclicIndex(i + actualDelete)]
                change(i)
                i += 1
            }
            for clearIdx in (_count - actualDelete)..<_count {
                array [getCyclicIndex(clearIdx)] = nil
            }
            _count -= actualDelete
        }
        // add items
        let ic = items.count
        guard ic > 0 else { return }

        let newTotal = _count + ic
        if newTotal > array.count {
            let countToTrim = newTotal - array.count
            if clampedStart >= countToTrim {
                var i = _count - 1
                while i >= clampedStart {
                    array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
                    change(i + ic)
                    i -= 1
                }
                for j in 0..<ic {
                    change(clampedStart + j)
                    array [getCyclicIndex(clampedStart + j)] = items [j]
                }
                startIndex = (startIndex + countToTrim) % array.count
                _count = array.count
            } else {
                var combined: [T?] = []
                combined.reserveCapacity(newTotal)
                for idx in 0..<clampedStart {
                    combined.append(array[getCyclicIndex(idx)])
                }
                for item in items {
                    combined.append(item)
                }
                for idx in clampedStart..<_count {
                    combined.append(array[getCyclicIndex(idx)])
                }
                let sliceStart = combined.count - array.count
                for idx in 0..<array.count {
                    array[idx] = combined[sliceStart + idx]
                    change(idx)
                }
                startIndex = 0
                _count = array.count
            }
        } else {
            var i = _count - 1
            while i >= clampedStart {
                array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
                change(i + ic)
                i -= 1
            }
            for j in 0..<ic {
                change(clampedStart + j)
                array [getCyclicIndex(clampedStart + j)] = items [j]
            }
            _count = newTotal
        }
    }

    func trimStart (count: Int)
    {
        guard count > 0, _count > 0, !array.isEmpty else { return }
        let c = count > _count ? _count : count
        for i in 0..<c {
            array[getCyclicIndex(i)] = nil
        }
        _count -= c
        if _count == 0 {
            startIndex = 0
        } else {
            startIndex = (startIndex + c) % array.count
        }
    }

    func shiftElements (start: Int, count: Int, offset: Int) -> Bool
    {
        func dumpState (_ msg: String) -> Bool {
            print ("Assertion at start=\(start) count=\(count) offset=\(offset): \(msg)")
            return false
        }

        if count < 0 {
            return dumpState ("count < 0")
        }
        if count == 0 {
            return true
        }
        if start < 0 {
            return dumpState ("start < 0")
        }
        if start >= self.count {
            return dumpState ("start >= self.count")
        }
        if start + offset < 0 {
            return dumpState ("start+offset < 0")
        }
        guard !array.isEmpty else {
            return false
        }
        if offset > 0 {
            for i in (0..<count).reversed() {
                self [start + i + offset] = self [start + i]
            }
            let expandListBy = start + count + offset - self._count
            if expandListBy > 0 {
                self._count += expandListBy
                while self._count > maxLength {
                    self._count -= 1
                    startIndex = (startIndex + 1) % array.count
                }
            }
        } else if offset < 0 {
            for i in 0..<count {
                self [start + i + offset] = self [start + i]
            }
        }
        return true
    }

    var isFull: Bool {
        get {
            return count == maxLength
        }
    }
}

internal class CircularBufferLineList {
    private var array: [BufferLine?]
    private var startIndex: Int
    var count: Int {
        get { _count }
        set {
            let clamped = max(0, min(newValue, maxLength))
            if clamped > array.count {
                let start = array.count
                for _ in start..<clamped {
                    array.append (nil)
                }
            } else if clamped < _count && !array.isEmpty {
                for i in clamped..<_count {
                    let idx = getCyclicIndex(i)
                    let hadImages = array[idx]?.images != nil
                    array[idx] = nil
                    if hadImages {
                        onLineRecycled?(true)
                    }
                }
            }
            _count = clamped
        }
    }

    public var isEmpty: Bool { count == 0 }
    public func getArray() -> [BufferLine?] { array }
    public func getStartIndex() -> Int { startIndex }

    /// Read without materializing an empty slot during render or checkpoint capture.
    func existingLine(at index: Int) -> BufferLine? {
        guard index >= 0, index < _count else { return nil }
        return array[getCyclicIndex(index)]
    }

    private var _count: Int
    var maxLength: Int {
        didSet {
            if maxLength != oldValue {
                let safeMax = max(0, maxLength)
                let empty : BufferLine? = nil
                var newArray = Array(repeating: empty, count: safeMax)
                let top = array.isEmpty ? 0 : min(safeMax, _count)
                for i in 0..<top {
                    newArray [i] = array [getCyclicIndex(i)]
                }
                startIndex = 0
                array = newArray
                _count = top
                return
            }
        }
    }

    ///
    /// This method is called to fill a slot that might be empty on demand, gets a -1 for a row that
    /// does not exist, or the index requested otherwise
    //
    var makeEmpty: ((_ idx: Int) -> BufferLine)? = nil

    /// Called when a line is about to be recycled, with true if the line had images
    var onLineRecycled: ((_ hadImages: Bool) -> Void)? = nil

    /// Called when a line is pushed, with true if the line has images
    var onLinePushed: ((_ hasImages: Bool) -> Void)? = nil

    public init (maxLength: Int)
    {
        let safeMax = max(0, maxLength)
        array = Array.init(repeating: nil, count: safeMax)
        self.maxLength = safeMax
        self._count = 0
        self.startIndex = 0
    }

    /// Creates a copy-on-write shallow clone sharing existing `BufferLine` references.
    /// Callers may replace active viewport slots in the clone without mutating `other`.
    init (shallowCopyOf other: CircularBufferLineList)
    {
        self.array = other.array
        self.maxLength = other.maxLength
        self._count = other._count
        self.startIndex = other.startIndex
    }

    /// The private version exists to allow the Swift optimizer to avoid calls to
    /// `swift_beginAccess`
    @inline(__always)
    private func getCyclicIndex(_ index: Int) -> Int {
        let cap = array.count
        let raw = (startIndex &+ index) % cap
        return raw >= 0 ? raw : raw + cap
    }

    /// Public version of the same method
    func debugGetCyclicIndex(_ index: Int) -> Int {
        guard !array.isEmpty else { return 0 }
        return getCyclicIndex(index)
    }

    subscript (index: Int) -> BufferLine {
        _read {
            if array.isEmpty || index < 0 || index >= array.count {
                let fallback = makeEmpty!(-1)
                yield fallback
            } else {
                let idx = getCyclicIndex(index)
                if array[idx] == nil {
                    array[idx] = makeEmpty!(index)
                }
                yield array[idx]!
            }
        }
        set (newValue){
            guard index >= 0, index < array.count else { return }
            array [getCyclicIndex(index)] = newValue
        }
    }

    func push (_ value: BufferLine)
    {
        guard !array.isEmpty else { return }
        let targetIdx = getCyclicIndex(_count)
        if _count == array.count {
            let evictedHadImages = array[targetIdx]?.images != nil
            array [targetIdx] = value
            startIndex = (startIndex + 1) % array.count
            if evictedHadImages {
                onLineRecycled?(true)
            }
        } else {
            array [targetIdx] = value
            _count += 1
        }
        onLinePushed?(value.images != nil)
    }

    func recycle (clearAttribute: Attribute)
    {
        if _count != maxLength || array.isEmpty {
            print ("can only recycle when the buffer is full")
            abort ()
        }
        let index = getCyclicIndex(_count)
        startIndex = (startIndex + 1) % maxLength
        let hadImages = array[index]?.images != nil
        if isKnownUniquelyReferenced(&array[index]) {
            array[index]?.clear(with: clearAttribute)
        } else if let makeEmpty = makeEmpty {
            let fresh = makeEmpty(-1)
            fresh.clear(with: clearAttribute)
            array[index] = fresh
        } else {
            array[index]?.clear(with: clearAttribute)
        }
        onLineRecycled?(hadImages)
    }

    @discardableResult
    func pop () -> BufferLine {
        let idx = getCyclicIndex(_count - 1)
        let v = array [idx]!
        array [idx] = nil
        _count -= 1
        return v
    }

    func splice (start: Int, deleteCount: Int, items: [BufferLine], change: (Int) -> Void)
    {
        guard !array.isEmpty else { return }
        let clampedStart = max(0, min(start, _count))
        let actualDelete = max(0, min(deleteCount, _count - clampedStart))
        if actualDelete > 0 {
            var i = clampedStart
            let limit = _count - actualDelete
            while i < limit {
                array [getCyclicIndex(i)] = array [getCyclicIndex(i + actualDelete)]
                change(i)
                i += 1
            }
            for clearIdx in (_count - actualDelete)..<_count {
                array [getCyclicIndex(clearIdx)] = nil
            }
            _count -= actualDelete
        }
        // add items
        let ic = items.count
        guard ic > 0 else { return }

        let newTotal = _count + ic
        if newTotal > array.count {
            let countToTrim = newTotal - array.count
            if clampedStart >= countToTrim {
                var i = _count - 1
                while i >= clampedStart {
                    array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
                    change(i + ic)
                    i -= 1
                }
                for j in 0..<ic {
                    change(clampedStart + j)
                    array [getCyclicIndex(clampedStart + j)] = items [j]
                }
                startIndex = (startIndex + countToTrim) % array.count
                _count = array.count
            } else {
                var combined: [BufferLine?] = []
                combined.reserveCapacity(newTotal)
                for idx in 0..<clampedStart {
                    combined.append(array[getCyclicIndex(idx)])
                }
                for item in items {
                    combined.append(item)
                }
                for idx in clampedStart..<_count {
                    combined.append(array[getCyclicIndex(idx)])
                }
                let sliceStart = combined.count - array.count
                for idx in 0..<array.count {
                    array[idx] = combined[sliceStart + idx]
                    change(idx)
                }
                startIndex = 0
                _count = array.count
            }
        } else {
            var i = _count - 1
            while i >= clampedStart {
                array [getCyclicIndex(i + ic)] = array [getCyclicIndex(i)]
                change(i + ic)
                i -= 1
            }
            for j in 0..<ic {
                change(clampedStart + j)
                array [getCyclicIndex(clampedStart + j)] = items [j]
            }
            _count = newTotal
        }
    }

    func trimStart (count: Int)
    {
        guard count > 0, _count > 0, !array.isEmpty else { return }
        let c = count > _count ? _count : count
        for i in 0..<c {
            let idx = getCyclicIndex(i)
            let hadImages = array[idx]?.images != nil
            array[idx] = nil
            if hadImages {
                onLineRecycled?(true)
            }
        }
        _count -= c
        if _count == 0 {
            startIndex = 0
        } else {
            startIndex = (startIndex + c) % array.count
        }
    }

    func shiftElements (start: Int, count: Int, offset: Int) -> Bool
    {
        func dumpState (_ msg: String) -> Bool {
            print ("Assertion at start=\(start) count=\(count) offset=\(offset): \(msg)")
            return false
        }

        if count < 0 {
            return dumpState ("count < 0")
        }
        if count == 0 {
            return true
        }
        if start < 0 {
            return dumpState ("start < 0")
        }
        if start >= self.count {
            return dumpState ("start >= self.count")
        }
        if start + offset < 0 {
            return dumpState ("start+offset < 0")
        }
        guard !array.isEmpty else {
            return false
        }
        if offset > 0 {
            for i in (0..<count).reversed() {
                array[getCyclicIndex(start + i + offset)] = array[getCyclicIndex(start + i)]
            }
            let expandListBy = start + count + offset - self._count
            if expandListBy > 0 {
                self._count += expandListBy
                while self._count > maxLength {
                    self._count -= 1
                    startIndex = (startIndex + 1) % array.count
                }
            }
        } else if offset < 0 {
            for i in 0..<count {
                array[getCyclicIndex(start + i + offset)] = array[getCyclicIndex(start + i)]
            }
        }
        return true
    }

    var isFull: Bool {
        get {
            return count == maxLength
        }
    }
}
