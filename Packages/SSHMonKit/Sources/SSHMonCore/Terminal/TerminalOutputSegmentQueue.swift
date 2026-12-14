import Foundation

/// Ordered FIFO queue of coalesced `AirTTYTerminalOutput` segments and barriers.
/// Owned and synchronized exclusively by `TerminalOutputCoalescer`'s condition lock.
struct TerminalOutputSegmentQueue {
    struct QueuedSegment {
        var bytes: [UInt8]
        var readOffset = 0
        let kind: AirTTYTerminalOutput.Kind
        var offsets: Range<UInt64>
        let shellGeneration: UInt64
        let validOffsetSpan: Bool

        var remainingCount: Int { bytes.count - readOffset }

        init(_ segment: AirTTYTerminalOutput, validOffsetSpan: Bool) {
            self.bytes = Array(segment.bytes)
            self.kind = segment.kind
            self.offsets = segment.offsets
            self.shellGeneration = segment.shellGeneration
            self.validOffsetSpan = validOffsetSpan
        }

        mutating func append(_ incoming: AirTTYTerminalOutput) {
            if readOffset > 0 && readOffset >= bytes.count {
                bytes.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset >= 65_536 && readOffset * 2 >= bytes.count {
                bytes.removeFirst(readOffset)
                readOffset = 0
            }
            bytes.append(contentsOf: incoming.bytes)
            if kind != .synthetic {
                offsets = offsets.lowerBound..<incoming.offsets.upperBound
            }
        }

        func takeAll() -> AirTTYTerminalOutput {
            let payload = readOffset == 0 ? Data(bytes) : Data(bytes[readOffset..<bytes.count])
            return AirTTYTerminalOutput(bytes: payload, kind: kind, offsets: offsets, shellGeneration: shellGeneration)
        }

        mutating func takePrefix(_ count: Int) -> AirTTYTerminalOutput {
            precondition(validOffsetSpan && count > 0 && count < remainingCount)
            let payload = Data(bytes[readOffset..<(readOffset + count)])
            readOffset += count
            let takenOffsets: Range<UInt64>
            if kind == .synthetic {
                takenOffsets = offsets
            } else {
                let split = offsets.lowerBound + UInt64(count)
                takenOffsets = offsets.lowerBound..<split
                offsets = split..<offsets.upperBound
            }
            return AirTTYTerminalOutput(bytes: payload, kind: kind, offsets: takenOffsets, shellGeneration: shellGeneration)
        }
    }

    enum Entry {
        case segment(QueuedSegment)
        case barrier(costBytes: Int, action: @Sendable () -> Void)
    }

    enum DequeuedEntry {
        case segmentBatch(segments: [AirTTYTerminalOutput], byteCount: Int)
        case barrier(costBytes: Int, action: @Sendable () -> Void)
    }

    private var entries: [Entry?] = []
    private var head = 0
    private(set) var pendingSegmentBytes = 0
    private(set) var pendingBarrierCount = 0
    private(set) var pendingBarrierBytes = 0

    var isEmpty: Bool { head >= entries.count }

    static func hasValidOffsetSpan(_ segment: AirTTYTerminalOutput) -> Bool {
        segment.kind == .synthetic
            ? segment.offsets.isEmpty
            : (segment.offsets.upperBound - segment.offsets.lowerBound) == UInt64(segment.bytes.count)
    }

    static func sliceSegment(
        _ segment: AirTTYTerminalOutput,
        baseIndex: Data.Index,
        consumed: Int,
        count: Int
    ) -> AirTTYTerminalOutput {
        guard !(consumed == 0 && count == segment.bytes.count) else { return segment }
        let start = baseIndex + consumed
        let chunkOffsets: Range<UInt64>
        if segment.kind == .synthetic {
            chunkOffsets = segment.offsets
        } else {
            let lo = segment.offsets.lowerBound + UInt64(consumed)
            chunkOffsets = lo..<(lo + UInt64(count))
        }
        return AirTTYTerminalOutput(
            bytes: Data(segment.bytes[start..<(start + count)]),
            kind: segment.kind,
            offsets: chunkOffsets,
            shellGeneration: segment.shellGeneration
        )
    }

    private static func canCoalesce(
        _ last: QueuedSegment,
        with incoming: AirTTYTerminalOutput,
        incomingValid: Bool
    ) -> Bool {
        guard last.validOffsetSpan, incomingValid,
              last.kind == incoming.kind, last.shellGeneration == incoming.shellGeneration
        else { return false }
        return incoming.kind == .synthetic
            ? last.offsets == incoming.offsets
            : last.offsets.upperBound == incoming.offsets.lowerBound
    }

    mutating func appendSegment(_ segment: AirTTYTerminalOutput, validOffsetSpan: Bool) {
        if head < entries.count,
           case .some(.segment) = entries[entries.count - 1],
           case .some(.segment(var last)) = entries.removeLast() {
            if Self.canCoalesce(last, with: segment, incomingValid: validOffsetSpan) {
                last.append(segment)
                entries.append(.segment(last))
            } else {
                entries.append(.segment(last))
                entries.append(.segment(QueuedSegment(segment, validOffsetSpan: validOffsetSpan)))
            }
        } else {
            compact()
            entries.append(.segment(QueuedSegment(segment, validOffsetSpan: validOffsetSpan)))
        }
        pendingSegmentBytes += segment.bytes.count
    }

    mutating func appendBarrier(costBytes: Int, action: @escaping @Sendable () -> Void) {
        let clampedCost = max(0, costBytes)
        compact()
        entries.append(.barrier(costBytes: clampedCost, action: action))
        pendingBarrierCount += 1
        pendingBarrierBytes += clampedCost
    }

    mutating func dequeueNext(maxBatchBytes: Int) -> DequeuedEntry? {
        while head < entries.count {
            guard let entry = entries[head] else {
                head += 1
                continue
            }
            switch entry {
            case .barrier(let costBytes, let action):
                entries[head] = nil
                head += 1
                pendingBarrierCount -= 1
                pendingBarrierBytes -= costBytes
                compact()
                return .barrier(costBytes: costBytes, action: action)
            case .segment:
                let (batch, takenBytes) = dequeueSegmentBatch(maxBatchBytes: maxBatchBytes)
                return .segmentBatch(segments: batch, byteCount: takenBytes)
            }
        }
        compact()
        return nil
    }

    private mutating func dequeueSegmentBatch(maxBatchBytes: Int) -> ([AirTTYTerminalOutput], Int) {
        var batch: [AirTTYTerminalOutput] = []
        var takenBytes = 0
        while head < entries.count {
            guard case .some(.segment(var seg)) = entries[head] else { break }
            let segLen = seg.remainingCount
            let budgetLeft = maxBatchBytes - takenBytes
            if segLen == 0 || segLen <= budgetLeft {
                entries[head] = nil
                head += 1
                batch.append(seg.takeAll())
                takenBytes += segLen
                pendingSegmentBytes -= segLen
                if segLen > 0 && takenBytes >= maxBatchBytes { break }
            } else if seg.validOffsetSpan {
                if budgetLeft > 0 {
                    entries[head] = nil
                    batch.append(seg.takePrefix(budgetLeft))
                    entries[head] = .segment(seg)
                    takenBytes += budgetLeft
                    pendingSegmentBytes -= budgetLeft
                }
                break
            } else {
                if batch.isEmpty {
                    entries[head] = nil
                    head += 1
                    batch.append(seg.takeAll())
                    takenBytes += segLen
                    pendingSegmentBytes -= segLen
                }
                break
            }
        }
        compact()
        return (batch, takenBytes)
    }

    mutating func removeAll(keepingCapacity: Bool) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        head = 0
        pendingSegmentBytes = 0
        pendingBarrierCount = 0
        pendingBarrierBytes = 0
    }

    private mutating func compact() {
        while head < entries.count && entries[head] == nil {
            head += 1
        }
        if head >= entries.count {
            entries.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64 && head * 2 >= entries.count {
            entries.removeFirst(head)
            head = 0
        }
    }
}
