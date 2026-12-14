#if canImport(Metal)
import CoreGraphics
import Foundation
import ImageIO
import Metal

/// Off-lock bitmap decoder and decoded-byte estimator converting `TerminalImagePayload`
/// into bottom-left RGBA8 bytes aligned with `Shaders.metal` (`v = 0` bottom, `v = 1` top)
/// and `styleParams.y` alpha rules.
enum TerminalImagePayloadDecoder {
    struct DecodedBitmap: Sendable {
        let pixels: Data
        let width: Int
        let height: Int
        let isPremultiplied: Bool

        var byteSize: Int { width * height * 4 }
    }

    static func decodedRGBA8ByteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let pixels = width.multipliedReportingOverflow(by: height)
        guard !pixels.overflow, pixels.partialValue > 0 else { return nil }
        let bytes = pixels.partialValue.multipliedReportingOverflow(by: 4)
        guard !bytes.overflow, bytes.partialValue > 0 else { return nil }
        return bytes.partialValue
    }

    /// Fast, zero-ImageIO PNG IHDR header parser extracting natural pixel dimensions in O(1).
    static func parsePNGHeaderDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 24 else { return nil }
        let b = data.startIndex
        guard data[b] == 0x89, data[b + 1] == 0x50, data[b + 2] == 0x4E, data[b + 3] == 0x47,
              data[b + 4] == 0x0D, data[b + 5] == 0x0A, data[b + 6] == 0x1A, data[b + 7] == 0x0A,
              data[b + 12] == 0x49, data[b + 13] == 0x48, data[b + 14] == 0x44, data[b + 15] == 0x52 else {
            return nil
        }
        let w = (Int(data[b + 16]) << 24) | (Int(data[b + 17]) << 16) | (Int(data[b + 18]) << 8) | Int(data[b + 19])
        let h = (Int(data[b + 20]) << 24) | (Int(data[b + 21]) << 16) | (Int(data[b + 22]) << 8) | Int(data[b + 23])
        return (w > 0 && h > 0) ? (w, h) : nil
    }

    /// Estimates decoded RGBA8 byte footprint (`width * height * 4`) for budget admission BEFORE decoding.
    static func estimatedDecodedBytes(for resource: TerminalImageResource) -> Int? {
        switch resource.payload {
        case .rgba(_, let w, let h, _):
            return decodedRGBA8ByteCount(width: w, height: h)
        case .png(let data):
            if let d = parsePNGHeaderDimensions(from: data), let bytes = decodedRGBA8ByteCount(width: d.width, height: d.height) {
                return bytes
            }
            if let bytes = decodedRGBA8ByteCount(width: resource.pixelWidth, height: resource.pixelHeight) {
                return bytes
            }
            return probeEncodedHeaderDecodedBytes(data)
        case .encoded(let data, let w, let h):
            if let bytes = decodedRGBA8ByteCount(width: w, height: h) { return bytes }
            if let d = parsePNGHeaderDimensions(from: data), let bytes = decodedRGBA8ByteCount(width: d.width, height: d.height) {
                return bytes
            }
            if let bytes = decodedRGBA8ByteCount(width: resource.pixelWidth, height: resource.pixelHeight) {
                return bytes
            }
            return probeEncodedHeaderDecodedBytes(data)
        }
    }

    private static func probeEncodedHeaderDecodedBytes(_ data: Data) -> Int? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return decodedRGBA8ByteCount(width: w, height: h)
    }

    static func decodeToBottomLeftRGBA(_ payload: TerminalImagePayload) -> DecodedBitmap? {
        switch payload {
        case .rgba(let bytes, let width, let height, let isPremultiplied):
            guard let required = decodedRGBA8ByteCount(width: width, height: height),
                  bytes.count >= required else { return nil }
            let rowBytes = width * 4
            var flipped = Data(count: required)
            bytes.withUnsafeBytes { srcRaw in
                flipped.withUnsafeMutableBytes { dstRaw in
                    guard let src = srcRaw.baseAddress, let dst = dstRaw.baseAddress else { return }
                    for row in 0..<height {
                        memcpy(dst.advanced(by: row * rowBytes), src.advanced(by: (height - 1 - row) * rowBytes), rowBytes)
                    }
                }
            }
            return DecodedBitmap(pixels: flipped, width: width, height: height, isPremultiplied: isPremultiplied)

        case .png(let data), .encoded(let data, _, _):
            guard !data.isEmpty,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let required = decodedRGBA8ByteCount(width: cgImage.width, height: cgImage.height) else {
                return nil
            }
            let width = cgImage.width
            let height = cgImage.height
            let rowBytes = width * 4
            var pixels = Data(count: required)
            let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: rowBytes, space: sRGB, bitmapInfo: bitmapInfo
                      ) else { return false }
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return drew ? DecodedBitmap(pixels: pixels, width: width, height: height, isPremultiplied: true) : nil
        }
    }
}

/// Lock-protected internal state store for `TerminalImageTextureCache`, isolating all entries,
/// one-shot handoffs, in-flight pins, tombstones, and async decode tickets by full `ImageTextureCacheKey`.
struct TerminalImageCacheStorage: @unchecked Sendable {
    struct ResourceSlot: Hashable, Sendable {
        let sourceID: UInt64
        let sourceGeneration: UInt64
        let resourceID: UInt64
    }

    struct CacheEntry: @unchecked Sendable {
        let cached: TerminalCachedImageTexture
        var inFlightPinCount: Int
        var lastUsedTick: UInt64
    }

    struct OneShotEntry: @unchecked Sendable {
        let cached: TerminalCachedImageTexture
        var lastUsedTick: UInt64
    }

    struct RetiredInFlightEntry: @unchecked Sendable {
        let cached: TerminalCachedImageTexture
        let isOneShot: Bool
        var isReusableOneShot: Bool
        var pinCount: Int
    }

    struct InFlightAsyncDecode: Sendable {
        let ticket: UInt64
        let cacheKey: ImageTextureCacheKey
        let sessionEpoch: UInt64
        let pruneEpoch: UInt64
        let reservedDecodedBytes: Int
    }

    var device: MTLDevice
    var deviceGeneration: UInt64
    var entries: [ImageTextureCacheKey: CacheEntry] = [:]
    var oneShotHandoffs: [ImageTextureCacheKey: OneShotEntry] = [:]
    var retiredInFlight: [ImageTextureCacheKey: RetiredInFlightEntry] = [:]
    var activeKeyBySlot: [ResourceSlot: ImageTextureCacheKey] = [:]
    var retiredMaxRevisionBySlot: [ResourceSlot: UInt64] = [:]
    var latestSourceGenerationBySession: [UInt64: UInt64] = [:]
    var sessionEpochBySource: [UInt64: UInt64] = [:]
    var pruneEpochBySource: [UInt64: UInt64] = [:]
    var activeAsyncTicketByKey: [ImageTextureCacheKey: UInt64] = [:]
    var inFlightDecodesByTicket: [UInt64: InFlightAsyncDecode] = [:]
    var inFlightAsyncDecodeBytes: Int = 0
    var activeBytes: Int = 0
    var oneShotBytes: Int = 0
    var accessClock: UInt64 = 0
    var nextDecodeTicket: UInt64 = 0

    func slot(for cacheKey: ImageTextureCacheKey) -> ResourceSlot {
        ResourceSlot(
            sourceID: cacheKey.sourceID,
            sourceGeneration: cacheKey.resourceKey.sourceGeneration,
            resourceID: cacheKey.resourceKey.resourceID
        )
    }

    func isKeyRevisionCurrent(_ cacheKey: ImageTextureCacheKey) -> Bool {
        let key = cacheKey.resourceKey
        if let latestGen = latestSourceGenerationBySession[cacheKey.sourceID], key.sourceGeneration < latestGen {
            return false
        }
        let s = slot(for: cacheKey)
        if let retiredRev = retiredMaxRevisionBySlot[s], key.revision <= retiredRev { return false }
        if let activeKey = activeKeyBySlot[s], activeKey.resourceKey.revision > key.revision { return false }
        return true
    }

    func isAsyncTicketValid(
        ticket: UInt64, cacheKey: ImageTextureCacheKey, expectedSessionEpoch: UInt64, expectedPruneEpoch: UInt64
    ) -> Bool {
        guard activeAsyncTicketByKey[cacheKey] == ticket,
              deviceGeneration == cacheKey.deviceGeneration,
              (sessionEpochBySource[cacheKey.sourceID] ?? 0) == expectedSessionEpoch,
              (pruneEpochBySource[cacheKey.sourceID] ?? 0) == expectedPruneEpoch else {
            return false
        }
        return isKeyRevisionCurrent(cacheKey)
    }

    func isSyncInsertValid(cacheKey: ImageTextureCacheKey, expectedSessionEpoch: UInt64) -> Bool {
        deviceGeneration == cacheKey.deviceGeneration
            && (sessionEpochBySource[cacheKey.sourceID] ?? 0) == expectedSessionEpoch
            && isKeyRevisionCurrent(cacheKey)
    }

    mutating func lookupExisting(_ cacheKey: ImageTextureCacheKey, pinForInFlight: Bool) -> TerminalCachedImageTexture? {
        if var existing = entries[cacheKey] {
            accessClock &+= 1
            existing.lastUsedTick = accessClock
            if pinForInFlight { existing.inFlightPinCount += 1 }
            entries[cacheKey] = existing
            return existing.cached
        }
        if var oneShot = oneShotHandoffs[cacheKey] {
            if pinForInFlight {
                oneShotHandoffs.removeValue(forKey: cacheKey)
                pinOneShotIntoRetired(cacheKey: cacheKey, cached: oneShot.cached)
            } else {
                accessClock &+= 1
                oneShot.lastUsedTick = accessClock
                oneShotHandoffs[cacheKey] = oneShot
            }
            return oneShot.cached
        }
        if var retired = retiredInFlight[cacheKey], retired.isReusableOneShot, isKeyRevisionCurrent(cacheKey) {
            if pinForInFlight {
                retired.pinCount += 1
                retiredInFlight[cacheKey] = retired
            }
            return retired.cached
        }
        return nil
    }

    mutating func releaseAsyncTicket(_ ticket: UInt64, cacheKey: ImageTextureCacheKey) {
        if let inFlight = inFlightDecodesByTicket.removeValue(forKey: ticket) {
            inFlightAsyncDecodeBytes = max(0, inFlightAsyncDecodeBytes - inFlight.reservedDecodedBytes)
        }
        if activeAsyncTicketByKey[cacheKey] == ticket {
            activeAsyncTicketByKey.removeValue(forKey: cacheKey)
        }
    }

    mutating func pinOneShotIntoRetired(cacheKey: ImageTextureCacheKey, cached: TerminalCachedImageTexture) {
        if var existing = retiredInFlight[cacheKey] {
            existing.pinCount += 1
            retiredInFlight[cacheKey] = existing
        } else {
            retiredInFlight[cacheKey] = RetiredInFlightEntry(
                cached: cached, isOneShot: true, isReusableOneShot: true, pinCount: 1
            )
        }
    }

    mutating func invalidateMatching(
        predicate: (ImageTextureCacheKey) -> Bool,
        dropped: inout [MTLTexture]
    ) {
        for key in entries.keys.filter(predicate) { retireEntry(key, dropped: &dropped) }
        for key in oneShotHandoffs.keys.filter(predicate) { removeOneShotHandoff(key, dropped: &dropped) }
        for key in activeAsyncTicketByKey.keys.filter(predicate) { activeAsyncTicketByKey.removeValue(forKey: key) }
        for key in Array(retiredInFlight.keys) where predicate(key) {
            if var entry = retiredInFlight[key], entry.isReusableOneShot {
                entry.isReusableOneShot = false
                retiredInFlight[key] = entry
            }
        }
    }

    mutating func enforceSessionGeneration(
        sessionID: UInt64, sourceGeneration: UInt64, dropped: inout [MTLTexture]
    ) {
        let prev = latestSourceGenerationBySession[sessionID] ?? 0
        guard sourceGeneration > prev else { return }
        latestSourceGenerationBySession[sessionID] = sourceGeneration
        invalidateMatching(
            predicate: { $0.sourceID == sessionID && $0.resourceKey.sourceGeneration < sourceGeneration },
            dropped: &dropped
        )
    }

    mutating func enforceSameIDReplacement(
        sessionID: UInt64, key: ImageResourceKey, dropped: inout [MTLTexture]
    ) {
        let s = ResourceSlot(sourceID: sessionID, sourceGeneration: key.sourceGeneration, resourceID: key.resourceID)
        if let existingKey = activeKeyBySlot[s], existingKey.resourceKey != key {
            retiredMaxRevisionBySlot[s] = max(retiredMaxRevisionBySlot[s] ?? 0, existingKey.resourceKey.revision)
            invalidateMatching(predicate: { $0 == existingKey }, dropped: &dropped)
        }
        let isOlderSameSlot: (ImageTextureCacheKey) -> Bool = {
            $0.sourceID == sessionID
                && $0.resourceKey.sourceGeneration == key.sourceGeneration
                && $0.resourceKey.resourceID == key.resourceID
                && $0.resourceKey.revision < key.revision
        }
        for stale in activeAsyncTicketByKey.keys.filter(isOlderSameSlot) {
            retiredMaxRevisionBySlot[s] = max(retiredMaxRevisionBySlot[s] ?? 0, stale.resourceKey.revision)
        }
        for stale in oneShotHandoffs.keys.filter(isOlderSameSlot) {
            retiredMaxRevisionBySlot[s] = max(retiredMaxRevisionBySlot[s] ?? 0, stale.resourceKey.revision)
        }
        invalidateMatching(predicate: isOlderSameSlot, dropped: &dropped)
    }

    mutating func retireEntry(_ cacheKey: ImageTextureCacheKey, dropped: inout [MTLTexture]) {
        guard let removed = entries.removeValue(forKey: cacheKey) else { return }
        activeBytes = max(0, activeBytes - removed.cached.byteSize)
        let s = slot(for: cacheKey)
        if activeKeyBySlot[s] == cacheKey { activeKeyBySlot.removeValue(forKey: s) }
        if removed.inFlightPinCount > 0 {
            if var existing = retiredInFlight[cacheKey] {
                existing.pinCount += removed.inFlightPinCount
                retiredInFlight[cacheKey] = existing
            } else {
                retiredInFlight[cacheKey] = RetiredInFlightEntry(
                    cached: removed.cached, isOneShot: false, isReusableOneShot: false, pinCount: removed.inFlightPinCount
                )
            }
        } else {
            dropped.append(removed.cached.texture)
        }
    }

    mutating func removeOneShotHandoff(_ cacheKey: ImageTextureCacheKey, dropped: inout [MTLTexture]) {
        guard let removed = oneShotHandoffs.removeValue(forKey: cacheKey) else { return }
        oneShotBytes = max(0, oneShotBytes - removed.cached.byteSize)
        dropped.append(removed.cached.texture)
    }

    mutating func evictUnpinnedLRU(targetAdditionalBytes: Int, maxBytes: Int, dropped: inout [MTLTexture]) {
        guard activeBytes + targetAdditionalBytes > maxBytes else { return }
        let candidates = entries.filter { $0.value.inFlightPinCount == 0 }.sorted { $0.value.lastUsedTick < $1.value.lastUsedTick }
        for (cacheKey, _) in candidates {
            if activeBytes + targetAdditionalBytes <= maxBytes { break }
            retireEntry(cacheKey, dropped: &dropped)
        }
    }

    mutating func evictOneShotHandoffs(targetAdditionalBytes: Int, maxOneShotBytes: Int, dropped: inout [MTLTexture]) {
        guard oneShotBytes + targetAdditionalBytes > maxOneShotBytes else { return }
        let candidates = oneShotHandoffs.sorted { $0.value.lastUsedTick < $1.value.lastUsedTick }
        for (cacheKey, _) in candidates {
            if oneShotBytes + targetAdditionalBytes <= maxOneShotBytes { break }
            removeOneShotHandoff(cacheKey, dropped: &dropped)
        }
    }

    mutating func unpin(keys: [ImageTextureCacheKey], maxBytes: Int, dropped: inout [MTLTexture]) {
        for cacheKey in keys {
            if var entry = entries[cacheKey] {
                entry.inFlightPinCount = max(0, entry.inFlightPinCount - 1)
                entries[cacheKey] = entry
            } else if var retired = retiredInFlight[cacheKey] {
                retired.pinCount = max(0, retired.pinCount - 1)
                if retired.pinCount == 0 {
                    retiredInFlight.removeValue(forKey: cacheKey)
                    if retired.isOneShot { oneShotBytes = max(0, oneShotBytes - retired.cached.byteSize) }
                    dropped.append(retired.cached.texture)
                } else {
                    retiredInFlight[cacheKey] = retired
                }
            }
        }
        evictUnpinnedLRU(targetAdditionalBytes: 0, maxBytes: maxBytes, dropped: &dropped)
    }
}
#endif
