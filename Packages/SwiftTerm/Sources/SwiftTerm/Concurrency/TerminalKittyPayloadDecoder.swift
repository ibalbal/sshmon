import Foundation

/// High-throughput, streaming base64 decoder and RGB24->RGBA32 expander for Kitty graphics payloads.
///
/// Decodes chunked `m=1` Kitty payloads incrementally per slice (microseconds per 4 KB chunk) so the
/// final `m=0` chunk never incurs a multi-millisecond decode/expansion spike under `TerminalStateGuard`'s
/// viewport lock. Supports fused 4-base64-byte -> 1-RGBA-pixel decoding directly into pre-reserved `Data`.
struct KittyStreamingBase64Decoder {
    enum Mode {
        case rawBytes(maxBytes: Int)
        case rgb24ToRgba32(expectedRawBytes: Int)
    }

    private static let paddingValue: UInt8 = 254
    private static let ignoreValue: UInt8 = 255

    private static let lut: [UInt8] = {
        var table = [UInt8](repeating: ignoreValue, count: 256)
        for c in UInt8(ascii: "A")...UInt8(ascii: "Z") { table[Int(c)] = c - UInt8(ascii: "A") }
        for c in UInt8(ascii: "a")...UInt8(ascii: "z") { table[Int(c)] = 26 + (c - UInt8(ascii: "a")) }
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = 52 + (c - UInt8(ascii: "0")) }
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        table[Int(UInt8(ascii: "="))] = paddingValue
        return table
    }()

    let mode: Mode
    private let maxRawBytes: Int
    private var output: Data
    private(set) var rawByteCount: Int = 0
    private(set) var isValid: Bool = true
    private var b64Carry0: UInt8 = 0
    private var b64Carry1: UInt8 = 0
    private var b64Carry2: UInt8 = 0
    private var b64CarryCount: Int = 0
    private var pendingPad: Int = 0
    private var sawPadding: Bool = false
    private var rgbCarry0: UInt8 = 0
    private var rgbCarry1: UInt8 = 0
    private var rgbCarryCount: Int = 0

    init(mode: Mode, initialCapacity: Int) {
        self.mode = mode
        switch mode {
        case .rawBytes(let maxBytes):
            self.maxRawBytes = max(0, maxBytes)
        case .rgb24ToRgba32(let expectedRawBytes):
            self.maxRawBytes = max(0, expectedRawBytes)
        }
        self.output = Data(capacity: max(0, initialCapacity))
    }

    mutating func append(_ chunk: ArraySlice<UInt8>) {
        guard isValid, !chunk.isEmpty else { return }
        let expandRGB: Bool
        switch mode {
        case .rawBytes: expandRGB = false
        case .rgb24ToRgba32: expandRGB = true
        }
        let maxRaw = maxRawBytes
        chunk.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            let total = srcBuf.count
            Self.lut.withUnsafeBufferPointer { lutBuf in
                guard let lut = lutBuf.baseAddress else { return }
                let subBlockSize = 12_288 // 12 KB base64 -> <= 12 KB RGBA + 16 B carry slack on stack
                let scratchCap = subBlockSize + 16
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: scratchCap) { dstBuf in
                    guard let dst = dstBuf.baseAddress else { return }
                    var offset = 0
                    while offset < total && isValid {
                        let subEnd = min(total, offset + subBlockSize)
                        var outIdx = 0
                        var i = offset

                        @inline(__always)
                        func emitRawByte(_ byte: UInt8) {
                            let nextCount = rawByteCount &+ 1
                            if nextCount > maxRaw {
                                isValid = false
                                return
                            }
                            rawByteCount = nextCount
                            if !expandRGB {
                                dst[outIdx] = byte
                                outIdx &+= 1
                            } else if rgbCarryCount == 0 {
                                rgbCarry0 = byte
                                rgbCarryCount = 1
                            } else if rgbCarryCount == 1 {
                                rgbCarry1 = byte
                                rgbCarryCount = 2
                            } else {
                                dst[outIdx] = rgbCarry0
                                dst[outIdx &+ 1] = rgbCarry1
                                dst[outIdx &+ 2] = byte
                                dst[outIdx &+ 3] = 255
                                outIdx &+= 4
                                rgbCarryCount = 0
                            }
                        }

                        while i < subEnd && isValid {
                            // Fused 4-byte fast path: 4 base64 chars -> 3 raw bytes (or 1 complete RGBA pixel!).
                            if b64CarryCount == 0 && !sawPadding && (!expandRGB || rgbCarryCount == 0) {
                                let remainingRaw = maxRaw - rawByteCount
                                let maxQuartets = min((subEnd - i) >> 2, remainingRaw / 3)
                                if maxQuartets > 0 {
                                    let fastEnd = i &+ (maxQuartets << 2)
                                    if expandRGB {
                                        while i < fastEnd {
                                            let v0 = lut[Int(src[i])]
                                            let v1 = lut[Int(src[i &+ 1])]
                                            let v2 = lut[Int(src[i &+ 2])]
                                            let v3 = lut[Int(src[i &+ 3])]
                                            if (v0 | v1 | v2 | v3) >= 64 { break }
                                            dst[outIdx] = (v0 << 2) | (v1 >> 4)
                                            dst[outIdx &+ 1] = (v1 << 4) | (v2 >> 2)
                                            dst[outIdx &+ 2] = (v2 << 6) | v3
                                            dst[outIdx &+ 3] = 255
                                            outIdx &+= 4
                                            rawByteCount &+= 3
                                            i &+= 4
                                        }
                                    } else {
                                        while i < fastEnd {
                                            let v0 = lut[Int(src[i])]
                                            let v1 = lut[Int(src[i &+ 1])]
                                            let v2 = lut[Int(src[i &+ 2])]
                                            let v3 = lut[Int(src[i &+ 3])]
                                            if (v0 | v1 | v2 | v3) >= 64 { break }
                                            dst[outIdx] = (v0 << 2) | (v1 >> 4)
                                            dst[outIdx &+ 1] = (v1 << 4) | (v2 >> 2)
                                            dst[outIdx &+ 2] = (v2 << 6) | v3
                                            outIdx &+= 3
                                            rawByteCount &+= 3
                                            i &+= 4
                                        }
                                    }
                                    if i >= subEnd { break }
                                }
                            }

                            let v = lut[Int(src[i])]
                            i &+= 1
                            if v == Self.ignoreValue {
                                continue
                            }
                            if v == Self.paddingValue {
                                if pendingPad > 0 {
                                    pendingPad -= 1
                                    continue
                                }
                                if sawPadding {
                                    isValid = false
                                    break
                                }
                                sawPadding = true
                                if b64CarryCount == 2 {
                                    emitRawByte((b64Carry0 << 2) | (b64Carry1 >> 4))
                                    b64CarryCount = 0
                                    pendingPad = 1
                                } else if b64CarryCount == 3 {
                                    emitRawByte((b64Carry0 << 2) | (b64Carry1 >> 4))
                                    if isValid {
                                        emitRawByte((b64Carry1 << 4) | (b64Carry2 >> 2))
                                    }
                                    b64CarryCount = 0
                                    pendingPad = 0
                                } else {
                                    isValid = false
                                    break
                                }
                                continue
                            }
                            if sawPadding {
                                isValid = false
                                break
                            }
                            switch b64CarryCount {
                            case 0:
                                b64Carry0 = v
                                b64CarryCount = 1
                            case 1:
                                b64Carry1 = v
                                b64CarryCount = 2
                            case 2:
                                b64Carry2 = v
                                b64CarryCount = 3
                            default:
                                emitRawByte((b64Carry0 << 2) | (b64Carry1 >> 4))
                                if isValid { emitRawByte((b64Carry1 << 4) | (b64Carry2 >> 2)) }
                                if isValid { emitRawByte((b64Carry2 << 6) | v) }
                                b64CarryCount = 0
                            }
                        }

                        if !isValid {
                            output = Data()
                            return
                        }
                        if outIdx > 0 {
                            output.append(dst, count: outIdx)
                        }
                        offset = subEnd
                    }
                }
            }
        }
    }

    mutating func finish() -> (data: Data, rawByteCount: Int)? {
        guard isValid, b64CarryCount == 0, pendingPad == 0, rgbCarryCount == 0 else {
            return nil
        }
        if case .rgb24ToRgba32(let expected) = mode, rawByteCount != expected {
            return nil
        }
        let result = output
        output = Data()
        return (result, rawByteCount)
    }

    /// Contiguous unsafe-pointer RGB24 -> RGBA32 expansion (for zlib/file/shm payloads).
    static func expandRGB24ToRGBA32(_ rawData: Data, width: Int, height: Int) -> Data? {
        let pixelCount = width * height
        guard pixelCount > 0, rawData.count == pixelCount * 3 else { return nil }
        var out = Data(count: pixelCount * 4)
        rawData.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }
                var s = 0
                var d = 0
                let end = pixelCount * 3
                while s < end {
                    dst[d] = src[s]
                    dst[d &+ 1] = src[s &+ 1]
                    dst[d &+ 2] = src[s &+ 2]
                    dst[d &+ 3] = 255
                    s &+= 3
                    d &+= 4
                }
            }
        }
        return out
    }
}
