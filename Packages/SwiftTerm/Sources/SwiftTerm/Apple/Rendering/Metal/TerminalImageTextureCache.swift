#if canImport(Metal)
import Foundation
import Metal
import os

/// Full internal GPU image cache identity isolating concurrent sessions and Metal device generations
/// without altering the frozen public `ImageResourceKey` contract (§5.2.1 B5).
public struct ImageTextureCacheKey: Hashable, Sendable {
    public let sourceID: UInt64
    public let resourceKey: ImageResourceKey
    public let deviceGeneration: UInt64

    public init(sourceID: UInt64, resourceKey: ImageResourceKey, deviceGeneration: UInt64) {
        self.sourceID = sourceID
        self.resourceKey = resourceKey
        self.deviceGeneration = deviceGeneration
    }
}

/// Immutable GPU texture handle prepared for Metal image draw encoding.
public struct TerminalCachedImageTexture: @unchecked Sendable {
    public let cacheKey: ImageTextureCacheKey
    public let key: ImageResourceKey
    public let sourceID: UInt64
    public let deviceGeneration: UInt64
    public let texture: MTLTexture
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteSize: Int
    /// Matches `Shaders.metal` `styleParams.y`: `true` -> `1.0` (premultiplied sRGB), `false` -> `0.0` (straight sRGB).
    public let isPremultiplied: Bool
    /// `true` when admitted via bounded single-frame one-shot handoff (resource exceeds resident `maxBytes`).
    public let isOneShot: Bool
}

public enum TerminalImageTextureLookupOutcome: Sendable {
    case ready(TerminalCachedImageTexture)
    case pendingAsyncDecode
    case budgetBackpressure
    case allocationFailed
    case decodeFailed
}

/// Strictly decoded-byte-budgeted, session-isolated LRU GPU texture cache for M2 terminal images (§5.2.1 B5).
public final class TerminalImageTextureCache: @unchecked Sendable {
    public typealias TextureAllocator = @Sendable (MTLDevice, Int, Int) -> MTLTexture?

    private struct SendableDeviceBox: @unchecked Sendable {
        let device: MTLDevice
    }

    private struct DroppedTexturesBox: @unchecked Sendable {
        var textures: [MTLTexture] = []
    }

    private struct CallbackBox: Sendable {
        var keyed: (@Sendable (ImageTextureCacheKey) -> Void)?
        var asyncPreInsertHook: (@Sendable (ImageTextureCacheKey) -> Void)?
    }

    public let maxBytes: Int
    public let maxOneShotBytes: Int
    public let asyncDecodeThresholdBytes: Int
    public let maxInFlightDecodeBytes: Int

    private let textureAllocator: TextureAllocator
    private let decodeQueue: DispatchQueue
    private let state: OSAllocatedUnfairLock<TerminalImageCacheStorage>
    private let callbacks = OSAllocatedUnfairLock(initialState: CallbackBox())

    public init(
        device: MTLDevice,
        deviceGeneration: UInt64 = 1,
        maxBytes: Int = 64 * 1024 * 1024,
        maxOneShotBytes: Int? = nil,
        asyncDecodeThresholdBytes: Int = 256 * 1024,
        maxInFlightDecodeBytes: Int = 16 * 1024 * 1024,
        textureAllocator: @escaping TextureAllocator = { TerminalImageTextureCache.makeRGBA8Texture(device: $0, width: $1, height: $2) }
    ) {
        let clampedMax = max(4096, maxBytes)
        let doubled = clampedMax.multipliedReportingOverflow(by: 2)
        let defaultOneShot = max(clampedMax, min(doubled.overflow ? clampedMax : doubled.partialValue, 128 * 1024 * 1024))
        self.maxBytes = clampedMax
        self.maxOneShotBytes = max(clampedMax, maxOneShotBytes ?? defaultOneShot)
        self.asyncDecodeThresholdBytes = max(0, asyncDecodeThresholdBytes)
        self.maxInFlightDecodeBytes = max(4096, maxInFlightDecodeBytes)
        self.textureAllocator = textureAllocator
        self.decodeQueue = DispatchQueue(label: "com.airtty.swiftterm.image-decode", qos: .userInitiated)
        self.state = OSAllocatedUnfairLock(
            initialState: TerminalImageCacheStorage(device: device, deviceGeneration: deviceGeneration)
        )
    }

    /// Registers a completion callback carrying full `(sourceID, resourceKey, deviceGeneration)` identity.
    public func setOnAsyncImageReadyKeyed(_ handler: (@Sendable (ImageTextureCacheKey) -> Void)?) {
        callbacks.withLock { $0.keyed = handler }
    }

    /// Deterministic race-injection hook for unit tests (zero sleep).
    func setAsyncDecodePreInsertHook(_ hook: (@Sendable (ImageTextureCacheKey) -> Void)?) {
        callbacks.withLock { $0.asyncPreInsertHook = hook }
    }

    public var cachedByteCount: Int { state.withLock { $0.activeBytes } }
    public var oneShotByteCount: Int { state.withLock { $0.oneShotBytes } }
    public var inFlightDecodeByteCount: Int { state.withLock { $0.inFlightAsyncDecodeBytes } }
    public var cachedTextureCount: Int { state.withLock { $0.entries.count } }
    public var oneShotHandoffCount: Int { state.withLock { $0.oneShotHandoffs.count } }
    public var retiredInFlightCount: Int { state.withLock { $0.retiredInFlight.count } }
    public var currentDeviceGeneration: UInt64 { state.withLock { $0.deviceGeneration } }

    /// Ensures a GPU texture exists for `(sessionID, resource.key, deviceGeneration)` under strict decoded-byte budgets.
    public func prepareTexture(
        for resource: TerminalImageResource,
        sessionID: UInt64,
        pinForInFlight: Bool = false,
        allowAsyncDecode: Bool = false
    ) -> TerminalImageTextureLookupOutcome {
        let key = resource.key
        enum FastPath {
            case hit(TerminalCachedImageTexture)
            case alreadyDecoding
            case staleRejected
            case miss(cacheKey: ImageTextureCacheKey, deviceBox: SendableDeviceBox, sessionEpoch: UInt64, pruneEpoch: UInt64)
        }

        let (fastPath, droppedBox): (FastPath, DroppedTexturesBox) = state.withLock { s in
            var dropped = DroppedTexturesBox()
            let cacheKey = ImageTextureCacheKey(sourceID: sessionID, resourceKey: key, deviceGeneration: s.deviceGeneration)
            guard s.isKeyRevisionCurrent(cacheKey) else { return (.staleRejected, dropped) }
            s.enforceSessionGeneration(sessionID: sessionID, sourceGeneration: key.sourceGeneration, dropped: &dropped.textures)
            s.enforceSameIDReplacement(sessionID: sessionID, key: key, dropped: &dropped.textures)

            if let hit = s.lookupExisting(cacheKey, pinForInFlight: pinForInFlight) {
                return (.hit(hit), dropped)
            }
            if s.activeAsyncTicketByKey[cacheKey] != nil {
                return (.alreadyDecoding, dropped)
            }
            return (.miss(
                cacheKey: cacheKey,
                deviceBox: SendableDeviceBox(device: s.device),
                sessionEpoch: s.sessionEpochBySource[sessionID] ?? 0,
                pruneEpoch: s.pruneEpochBySource[sessionID] ?? 0
            ), dropped)
        }
        withExtendedLifetime(droppedBox) {}

        switch fastPath {
        case .hit(let cached): return .ready(cached)
        case .alreadyDecoding: return .pendingAsyncDecode
        case .staleRejected: return .decodeFailed
        case .miss(let cacheKey, let deviceBox, let sessionEpoch, let pruneEpoch):
            let estimatedBytes = TerminalImagePayloadDecoder.estimatedDecodedBytes(for: resource)
            if let estimatedBytes, estimatedBytes > maxOneShotBytes {
                return .budgetBackpressure
            }
            if allowAsyncDecode, shouldDecodeAsynchronously(resource.payload, estimatedDecodedBytes: estimatedBytes) {
                guard let decodeBytes = estimatedBytes else { return .decodeFailed }
                // NEVER fall back to synchronous render-thread decode under backpressure.
                return scheduleAsyncDecode(
                    resource: resource, cacheKey: cacheKey, sessionEpoch: sessionEpoch,
                    pruneEpoch: pruneEpoch, estimatedDecodedBytes: decodeBytes, deviceBox: deviceBox
                )
            }
            if let estimatedBytes, !canAdmitSynchronously(byteSize: estimatedBytes) {
                return .budgetBackpressure
            }
            guard let decoded = TerminalImagePayloadDecoder.decodeToBottomLeftRGBA(resource.payload) else {
                return .decodeFailed
            }
            return uploadAndInsert(
                decoded: decoded, cacheKey: cacheKey, device: deviceBox.device,
                expectedSessionEpoch: sessionEpoch, expectedPruneEpoch: pruneEpoch,
                asyncTicket: nil, pinForInFlight: pinForInFlight
            )
        }
    }

    /// Pins an already-cached (or pending/active one-shot handoff) texture for an in-flight command buffer.
    public func pinCachedTexture(for key: ImageResourceKey, sessionID: UInt64) -> TerminalCachedImageTexture? {
        state.withLock { s in
            let cacheKey = ImageTextureCacheKey(sourceID: sessionID, resourceKey: key, deviceGeneration: s.deviceGeneration)
            return s.lookupExisting(cacheKey, pinForInFlight: true)
        }
    }

    /// Releases in-flight retention pins upon GPU command buffer completion and enforces byte budgets.
    public func unpin(keys: [ImageTextureCacheKey]) {
        guard !keys.isEmpty else { return }
        let dropped: DroppedTexturesBox = state.withLock { s in
            var box = DroppedTexturesBox()
            s.unpin(keys: keys, maxBytes: maxBytes, dropped: &box.textures)
            return box
        }
        withExtendedLifetime(dropped) {}
    }

    /// Immediately invalidates `(sessionID, key)` and tombstones its revision so stale async decodes cannot resurrect it.
    public func invalidate(key: ImageResourceKey, sessionID: UInt64) {
        let dropped: DroppedTexturesBox = state.withLock { s in
            var box = DroppedTexturesBox()
            let slot = TerminalImageCacheStorage.ResourceSlot(
                sourceID: sessionID, sourceGeneration: key.sourceGeneration, resourceID: key.resourceID
            )
            s.retiredMaxRevisionBySlot[slot] = max(s.retiredMaxRevisionBySlot[slot] ?? 0, key.revision)
            let cacheKey = ImageTextureCacheKey(sourceID: sessionID, resourceKey: key, deviceGeneration: s.deviceGeneration)
            s.invalidateMatching(predicate: { $0 == cacheKey }, dropped: &box.textures)
            return box
        }
        withExtendedLifetime(dropped) {}
    }

    /// Retains only `liveKeys` for `sessionID`, immediately invalidating resident entries, one-shot handoffs,
    /// and in-flight async decodes for keys outside `liveKeys`.
    public func prune(retainingKeys liveKeys: Set<ImageResourceKey>, forSession sessionID: UInt64) {
        let dropped: DroppedTexturesBox = state.withLock { s in
            var box = DroppedTexturesBox()
            s.pruneEpochBySource[sessionID] = (s.pruneEpochBySource[sessionID] ?? 0) &+ 1
            s.invalidateMatching(
                predicate: { $0.sourceID == sessionID && !liveKeys.contains($0.resourceKey) },
                dropped: &box.textures
            )
            return box
        }
        withExtendedLifetime(dropped) {}
    }

    /// Immediately invalidates all textures, handoffs, and in-flight async decodes belonging to `sessionID`.
    public func invalidateSession(sessionID: UInt64) {
        let dropped: DroppedTexturesBox = state.withLock { s in
            var box = DroppedTexturesBox()
            s.sessionEpochBySource[sessionID] = (s.sessionEpochBySource[sessionID] ?? 0) &+ 1
            s.pruneEpochBySource[sessionID] = (s.pruneEpochBySource[sessionID] ?? 0) &+ 1
            s.invalidateMatching(predicate: { $0.sourceID == sessionID }, dropped: &box.textures)
            for slot in s.activeKeyBySlot.keys.filter({ $0.sourceID == sessionID }) {
                s.activeKeyBySlot.removeValue(forKey: slot)
            }
            for slot in s.retiredMaxRevisionBySlot.keys.filter({ $0.sourceID == sessionID }) {
                s.retiredMaxRevisionBySlot.removeValue(forKey: slot)
            }
            s.latestSourceGenerationBySession.removeValue(forKey: sessionID)
            return box
        }
        withExtendedLifetime(dropped) {}
    }

    /// Immediately invalidates all active textures across all sessions on Metal device rebuild.
    public func invalidateForDeviceRebuild(newDevice: MTLDevice, deviceGeneration: UInt64) {
        let deviceBox = SendableDeviceBox(device: newDevice)
        let dropped = state.withLock { s in
            var box = DroppedTexturesBox()
            let previous = SendableDeviceBox(device: s.device)
            s.invalidateMatching(predicate: { _ in true }, dropped: &box.textures)
            s.activeKeyBySlot.removeAll(keepingCapacity: false)
            s.retiredMaxRevisionBySlot.removeAll(keepingCapacity: false)
            s.device = deviceBox.device
            s.deviceGeneration = deviceGeneration
            return (box, previous)
        }
        withExtendedLifetime(dropped) {}
    }

    /// Returns whether `(sessionID, key, currentDeviceGeneration)` is resident or held in one-shot handoff.
    public func containsCachedTexture(for key: ImageResourceKey, sessionID: UInt64) -> Bool {
        state.withLock { s in
            let cacheKey = ImageTextureCacheKey(sourceID: sessionID, resourceKey: key, deviceGeneration: s.deviceGeneration)
            return s.entries[cacheKey] != nil || s.oneShotHandoffs[cacheKey] != nil
        }
    }

    /// Returns whether the exact `(sourceID, resourceKey, deviceGeneration)` key is resident or held in one-shot handoff.
    public func containsCachedTexture(for cacheKey: ImageTextureCacheKey) -> Bool {
        state.withLock { $0.entries[cacheKey] != nil || $0.oneShotHandoffs[cacheKey] != nil }
    }

    // MARK: - Private Decoding & Upload

    private func shouldDecodeAsynchronously(_ payload: TerminalImagePayload, estimatedDecodedBytes: Int?) -> Bool {
        switch payload {
        case .rgba:
            return false
        case .png(let data), .encoded(let data, _, _):
            let decodedBytes = estimatedDecodedBytes ?? data.count
            return data.count >= asyncDecodeThresholdBytes || decodedBytes >= asyncDecodeThresholdBytes
        }
    }

    private func canAdmitSynchronously(byteSize: Int) -> Bool {
        state.withLock { s in
            if byteSize > maxBytes {
                guard byteSize <= maxOneShotBytes else { return false }
                let pinnedOneShot = s.retiredInFlight.values.reduce(0) { $0 + ($1.isOneShot ? $1.cached.byteSize : 0) }
                return pinnedOneShot + byteSize <= maxOneShotBytes
            }
            let pinnedActive = s.entries.values.reduce(0) { $0 + ($1.inFlightPinCount > 0 ? $1.cached.byteSize : 0) }
            return pinnedActive + byteSize <= maxBytes
        }
    }

    private func scheduleAsyncDecode(
        resource: TerminalImageResource,
        cacheKey: ImageTextureCacheKey,
        sessionEpoch: UInt64,
        pruneEpoch: UInt64,
        estimatedDecodedBytes: Int,
        deviceBox: SendableDeviceBox
    ) -> TerminalImageTextureLookupOutcome {
        enum ScheduleOutcome { case scheduled(UInt64), alreadyDecoding, backpressure, stale }

        let outcome: ScheduleOutcome = state.withLock { s in
            guard s.deviceGeneration == cacheKey.deviceGeneration,
                  (s.sessionEpochBySource[cacheKey.sourceID] ?? 0) == sessionEpoch,
                  (s.pruneEpochBySource[cacheKey.sourceID] ?? 0) == pruneEpoch else {
                return .stale
            }
            if s.activeAsyncTicketByKey[cacheKey] != nil { return .alreadyDecoding }
            guard estimatedDecodedBytes <= maxOneShotBytes,
                  s.inFlightAsyncDecodeBytes + estimatedDecodedBytes <= maxInFlightDecodeBytes else {
                return .backpressure
            }
            s.nextDecodeTicket &+= 1
            let ticket = s.nextDecodeTicket
            s.activeAsyncTicketByKey[cacheKey] = ticket
            s.inFlightDecodesByTicket[ticket] = TerminalImageCacheStorage.InFlightAsyncDecode(
                ticket: ticket, cacheKey: cacheKey, sessionEpoch: sessionEpoch,
                pruneEpoch: pruneEpoch, reservedDecodedBytes: estimatedDecodedBytes
            )
            s.inFlightAsyncDecodeBytes += estimatedDecodedBytes
            return .scheduled(ticket)
        }

        switch outcome {
        case .alreadyDecoding: return .pendingAsyncDecode
        case .backpressure: return .budgetBackpressure
        case .stale: return .decodeFailed
        case .scheduled(let ticket):
            decodeQueue.async { [weak self] in
                guard let self else { return }
                let decoded = TerminalImagePayloadDecoder.decodeToBottomLeftRGBA(resource.payload)
                let hook = self.callbacks.withLock { $0.asyncPreInsertHook }
                hook?(cacheKey)

                guard let decoded else {
                    self.state.withLock { $0.releaseAsyncTicket(ticket, cacheKey: cacheKey) }
                    return
                }
                let preUploadValid = self.state.withLock { s in
                    s.isAsyncTicketValid(
                        ticket: ticket, cacheKey: cacheKey,
                        expectedSessionEpoch: sessionEpoch, expectedPruneEpoch: pruneEpoch
                    ) && decoded.byteSize <= self.maxOneShotBytes
                }
                guard preUploadValid else {
                    self.state.withLock { $0.releaseAsyncTicket(ticket, cacheKey: cacheKey) }
                    return
                }
                let insertOutcome = self.uploadAndInsert(
                    decoded: decoded, cacheKey: cacheKey, device: deviceBox.device,
                    expectedSessionEpoch: sessionEpoch, expectedPruneEpoch: pruneEpoch,
                    asyncTicket: ticket, pinForInFlight: false
                )
                if case .ready = insertOutcome {
                    let keyed = self.callbacks.withLock { $0.keyed }
                    keyed?(cacheKey)
                }
            }
            return .pendingAsyncDecode
        }
    }

    private func uploadAndInsert(
        decoded: TerminalImagePayloadDecoder.DecodedBitmap,
        cacheKey: ImageTextureCacheKey,
        device: MTLDevice,
        expectedSessionEpoch: UInt64,
        expectedPruneEpoch: UInt64,
        asyncTicket: UInt64?,
        pinForInFlight: Bool
    ) -> TerminalImageTextureLookupOutcome {
        guard let byteSize = TerminalImagePayloadDecoder.decodedRGBA8ByteCount(width: decoded.width, height: decoded.height) else {
            if let asyncTicket { state.withLock { $0.releaseAsyncTicket(asyncTicket, cacheKey: cacheKey) } }
            return .decodeFailed
        }
        guard byteSize <= maxOneShotBytes else {
            if let asyncTicket { state.withLock { $0.releaseAsyncTicket(asyncTicket, cacheKey: cacheKey) } }
            return .budgetBackpressure
        }
        guard let texture = textureAllocator(device, decoded.width, decoded.height) else {
            if let asyncTicket { state.withLock { $0.releaseAsyncTicket(asyncTicket, cacheKey: cacheKey) } }
            return .allocationFailed
        }
        let bytesPerRow = decoded.width * 4
        decoded.pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, decoded.width, decoded.height),
                mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow
            )
        }

        let isOneShot = byteSize > maxBytes
        let cached = TerminalCachedImageTexture(
            cacheKey: cacheKey, key: cacheKey.resourceKey, sourceID: cacheKey.sourceID,
            deviceGeneration: cacheKey.deviceGeneration, texture: texture,
            pixelWidth: decoded.width, pixelHeight: decoded.height, byteSize: byteSize,
            isPremultiplied: decoded.isPremultiplied, isOneShot: isOneShot
        )

        let (outcome, droppedBox): (TerminalImageTextureLookupOutcome, DroppedTexturesBox) = state.withLock { s in
            var dropped = DroppedTexturesBox()
            if let ticket = asyncTicket {
                let valid = s.isAsyncTicketValid(
                    ticket: ticket, cacheKey: cacheKey,
                    expectedSessionEpoch: expectedSessionEpoch, expectedPruneEpoch: expectedPruneEpoch
                )
                s.releaseAsyncTicket(ticket, cacheKey: cacheKey)
                guard valid else { dropped.textures.append(cached.texture); return (.decodeFailed, dropped) }
            } else {
                guard s.isSyncInsertValid(cacheKey: cacheKey, expectedSessionEpoch: expectedSessionEpoch) else {
                    dropped.textures.append(cached.texture)
                    return (.allocationFailed, dropped)
                }
            }

            s.enforceSessionGeneration(
                sessionID: cacheKey.sourceID, sourceGeneration: cacheKey.resourceKey.sourceGeneration, dropped: &dropped.textures
            )
            s.enforceSameIDReplacement(sessionID: cacheKey.sourceID, key: cacheKey.resourceKey, dropped: &dropped.textures)

            if let existing = s.lookupExisting(cacheKey, pinForInFlight: pinForInFlight) {
                dropped.textures.append(cached.texture)
                return (.ready(existing), dropped)
            }

            if isOneShot {
                s.evictOneShotHandoffs(targetAdditionalBytes: byteSize, maxOneShotBytes: maxOneShotBytes, dropped: &dropped.textures)
                guard s.oneShotBytes + byteSize <= maxOneShotBytes else {
                    dropped.textures.append(cached.texture)
                    return (.budgetBackpressure, dropped)
                }
                s.oneShotBytes += byteSize
                if pinForInFlight {
                    s.pinOneShotIntoRetired(cacheKey: cacheKey, cached: cached)
                } else {
                    s.accessClock &+= 1
                    s.oneShotHandoffs[cacheKey] = TerminalImageCacheStorage.OneShotEntry(cached: cached, lastUsedTick: s.accessClock)
                }
                return (.ready(cached), dropped)
            }

            s.evictUnpinnedLRU(targetAdditionalBytes: byteSize, maxBytes: maxBytes, dropped: &dropped.textures)
            guard s.activeBytes + byteSize <= maxBytes else {
                dropped.textures.append(cached.texture)
                return (.budgetBackpressure, dropped)
            }

            s.accessClock &+= 1
            s.activeKeyBySlot[s.slot(for: cacheKey)] = cacheKey
            s.entries[cacheKey] = TerminalImageCacheStorage.CacheEntry(
                cached: cached, inFlightPinCount: pinForInFlight ? 1 : 0, lastUsedTick: s.accessClock
            )
            s.activeBytes += byteSize
            return (.ready(cached), dropped)
        }
        withExtendedLifetime(droppedBox) {}
        return outcome
    }

    public static func makeRGBA8Texture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }
}
#endif
