import XCTest
import os
#if canImport(Metal)
import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
#endif
@testable import SwiftTerm

final class TerminalImageTextureCacheTests: XCTestCase {
    #if canImport(Metal)
    private func requireDevice() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        return device
    }

    private func readTopLeftRGBA(of texture: MTLTexture) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&pixel, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    func testByteBudgetLRUEvictionPinSafeBackpressureAndInFlightPinRetention() throws {
        let device = try requireDevice()
        // Each 64x64 RGBA8 texture is 16,384 bytes. Budget 32,768 bytes = exactly 2 textures.
        let cache = TerminalImageTextureCache(device: device, maxBytes: 32_768, maxOneShotBytes: 32_768)

        let res1 = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 1, revision: 1, width: 64, height: 64)
        let res2 = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 2, revision: 1, width: 64, height: 64)
        let res3 = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 3, revision: 1, width: 64, height: 64)

        // Pin res1 in-flight; leave res2 unpinned.
        guard case .ready(let t1) = cache.prepareTexture(for: res1, sessionID: 1, pinForInFlight: true) else {
            return XCTFail("Expected res1 texture ready")
        }
        XCTAssertFalse(t1.isPremultiplied)
        guard case .ready(let t2) = cache.prepareTexture(for: res2, sessionID: 1, pinForInFlight: false) else {
            return XCTFail("Expected res2 texture ready")
        }
        XCTAssertEqual(cache.cachedByteCount, 32_768)

        // Insert res3: res1 is oldest BUT pinned in-flight, so LRU MUST evict unpinned res2 instead.
        guard case .ready(let t3) = cache.prepareTexture(for: res3, sessionID: 1, pinForInFlight: true) else {
            return XCTFail("Expected res3 texture ready")
        }
        XCTAssertTrue(cache.containsCachedTexture(for: res1.key, sessionID: 1), "In-flight pinned texture must NOT be evicted")
        XCTAssertFalse(cache.containsCachedTexture(for: res2.key, sessionID: 1), "Oldest unpinned texture must be evicted")
        XCTAssertTrue(cache.containsCachedTexture(for: res3.key, sessionID: 1))
        XCTAssertEqual(cache.cachedByteCount, 32_768)

        // Pin-safe eviction (B5-c): BOTH res1 and res3 are now pinned -> inserting res2 MUST return .budgetBackpressure
        // and MUST NEVER silently grow activeBytes past maxBytes!
        let backpressureOutcome = cache.prepareTexture(for: res2, sessionID: 1, pinForInFlight: false)
        if case .budgetBackpressure = backpressureOutcome {} else {
            XCTFail("Expected .budgetBackpressure when all candidates are pinned, got \(backpressureOutcome)")
        }
        XCTAssertLessThanOrEqual(cache.cachedByteCount, 32_768, "activeBytes must NEVER exceed maxBytes")
        XCTAssertFalse(cache.containsCachedTexture(for: res2.key, sessionID: 1))

        // Unpin res1 and res3 -> now res1 is oldest unpinned and gets evicted cleanly on res2 insert.
        cache.unpin(keys: [t1.cacheKey, t3.cacheKey])
        guard case .ready = cache.prepareTexture(for: res2, sessionID: 1, pinForInFlight: false) else {
            return XCTFail("Expected res2 re-upload after unpin")
        }
        XCTAssertFalse(cache.containsCachedTexture(for: res1.key, sessionID: 1))
        XCTAssertTrue(cache.containsCachedTexture(for: res2.key, sessionID: 1))
        XCTAssertTrue(cache.containsCachedTexture(for: res3.key, sessionID: 1))
        XCTAssertEqual(cache.cachedByteCount, 32_768)
        _ = t2
    }

    func testCrossSessionIdenticalLocalKeyIsolationAndDeviceGenerationUnpinIsolation() throws {
        let device = try requireDevice()
        let cache = TerminalImageTextureCache(device: device, maxBytes: 1024 * 1024)

        // Exact same local ImageResourceKey(1, 1, 1) in two independent sessions with distinct colors (red vs blue)!
        let redA = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 1, revision: 1, width: 16, height: 16, rgba: (250, 10, 10, 255)
        )
        let blueB = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 1, revision: 1, width: 16, height: 16, rgba: (10, 10, 250, 255)
        )
        XCTAssertEqual(redA.key, blueB.key)

        guard case .ready(let texA) = cache.prepareTexture(for: redA, sessionID: 101, pinForInFlight: true),
              case .ready(let texB) = cache.prepareTexture(for: blueB, sessionID: 202, pinForInFlight: true) else {
            return XCTFail("Expected both sessions to upload identical local key independently")
        }
        XCTAssertNotEqual(texA.cacheKey, texB.cacheKey)
        XCTAssertEqual(cache.cachedTextureCount, 2)

        // Verify actual GPU texture contents per session (ZERO cross-session collision!).
        let pinnedA = try XCTUnwrap(cache.pinCachedTexture(for: redA.key, sessionID: 101))
        let pinnedB = try XCTUnwrap(cache.pinCachedTexture(for: blueB.key, sessionID: 202))
        let pxA = readTopLeftRGBA(of: pinnedA.texture)
        let pxB = readTopLeftRGBA(of: pinnedB.texture)
        XCTAssertGreaterThan(pxA.r, 200)
        XCTAssertLessThan(pxA.b, 30)
        XCTAssertGreaterThan(pxB.b, 200)
        XCTAssertLessThan(pxB.r, 30)
        cache.unpin(keys: [pinnedA.cacheKey, pinnedB.cacheKey])

        // Invalidating Session 101 MUST leave Session 202 intact!
        cache.invalidate(key: redA.key, sessionID: 101)
        XCTAssertFalse(cache.containsCachedTexture(for: redA.key, sessionID: 101))
        XCTAssertTrue(cache.containsCachedTexture(for: blueB.key, sessionID: 202))

        // Device rebuild advances deviceGeneration 1 -> 2; uploading same key in gen 2 must NOT be unpinned by old gen-1 key!
        cache.invalidateForDeviceRebuild(newDevice: device, deviceGeneration: 2)
        XCTAssertEqual(cache.retiredInFlightCount, 2, "Both pinned gen-1 textures remain retained until GPU finishes")
        guard case .ready(let gen2B) = cache.prepareTexture(for: blueB, sessionID: 202, pinForInFlight: true) else {
            return XCTFail("Expected gen-2 upload")
        }
        XCTAssertEqual(gen2B.deviceGeneration, 2)
        // Unpin gen-1 keys -> releases ONLY retired gen-1 textures; gen-2 entry stays intact & pinned!
        cache.unpin(keys: [texA.cacheKey, texB.cacheKey])
        XCTAssertEqual(cache.retiredInFlightCount, 0)
        XCTAssertTrue(cache.containsCachedTexture(for: gen2B.cacheKey))
        cache.unpin(keys: [gen2B.cacheKey])
    }

    func testImmediateInvalidationOnReplacementDeleteRestoreDeviceRebuildAndTeardown() throws {
        let device = try requireDevice()
        let cache = TerminalImageTextureCache(device: device, maxBytes: 1024 * 1024)

        let v1 = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 7, revision: 1, width: 32, height: 32, rgba: (255, 0, 0, 255)
        )
        let v2 = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 7, revision: 2, width: 32, height: 32, rgba: (0, 255, 0, 255)
        )

        guard case .ready(let t1) = cache.prepareTexture(for: v1, sessionID: 10, pinForInFlight: true) else {
            return XCTFail("Expected v1 ready")
        }
        guard case .ready = cache.prepareTexture(for: v2, sessionID: 10, pinForInFlight: false) else {
            return XCTFail("Expected v2 ready")
        }
        XCTAssertFalse(cache.containsCachedTexture(for: v1.key, sessionID: 10))
        XCTAssertTrue(cache.containsCachedTexture(for: v2.key, sessionID: 10))
        XCTAssertEqual(cache.retiredInFlightCount, 1)
        cache.unpin(keys: [t1.cacheKey])
        XCTAssertEqual(cache.retiredInFlightCount, 0)

        let otherSessionRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 99, revision: 1, width: 32, height: 32
        )
        _ = cache.prepareTexture(for: otherSessionRes, sessionID: 20, pinForInFlight: false)
        let restoredRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 2, resourceID: 1, revision: 1, width: 32, height: 32
        )
        _ = cache.prepareTexture(for: restoredRes, sessionID: 10, pinForInFlight: false)
        XCTAssertFalse(cache.containsCachedTexture(for: v2.key, sessionID: 10))
        XCTAssertTrue(cache.containsCachedTexture(for: restoredRes.key, sessionID: 10))
        XCTAssertTrue(cache.containsCachedTexture(for: otherSessionRes.key, sessionID: 20))

        cache.prune(retainingKeys: [], forSession: 10)
        XCTAssertFalse(cache.containsCachedTexture(for: restoredRes.key, sessionID: 10))
        XCTAssertTrue(cache.containsCachedTexture(for: otherSessionRes.key, sessionID: 20))

        cache.invalidateSession(sessionID: 20)
        XCTAssertFalse(cache.containsCachedTexture(for: otherSessionRes.key, sessionID: 20))
        XCTAssertEqual(cache.cachedByteCount, 0)

        _ = cache.prepareTexture(for: otherSessionRes, sessionID: 20, pinForInFlight: false)
        XCTAssertEqual(cache.cachedTextureCount, 1)
        cache.invalidateForDeviceRebuild(newDevice: device, deviceGeneration: 2)
        XCTAssertEqual(cache.currentDeviceGeneration, 2)
        XCTAssertEqual(cache.cachedTextureCount, 0)
        XCTAssertEqual(cache.cachedByteCount, 0)
    }

    func testOversizedOneShotHandoffNoDecodeDropLoopAndDecodedByteBudgetBackpressure() throws {
        let device = try requireDevice()
        // Resident cache = 16 KiB, bounded one-shot cap = 64 KiB.
        // Oversized 128x64 PNG = 32,768 decoded RGBA bytes (> maxBytes, <= maxOneShotBytes).
        let png32K = try makeSolidPNG(width: 128, height: 64, r: 40, g: 220, b: 80, a: 255)
        let key32K = ImageResourceKey(sourceGeneration: 1, resourceID: 10, revision: 1)
        let res32K = TerminalImageResource(key: key32K, payload: .png(png32K), pixelWidth: 128, pixelHeight: 64)

        let cache = TerminalImageTextureCache(
            device: device, maxBytes: 16_384, maxOneShotBytes: 65_536,
            asyncDecodeThresholdBytes: 1, maxInFlightDecodeBytes: 65_536
        )
        let readyExp = expectation(description: "oversized one-shot async decode ready")
        cache.setOnAsyncImageReadyKeyed { readyKey in
            if readyKey.sourceID == 5 && readyKey.resourceKey == key32K { readyExp.fulfill() }
        }
        let outcome = cache.prepareTexture(for: res32K, sessionID: 5, pinForInFlight: false, allowAsyncDecode: true)
        if case .pendingAsyncDecode = outcome {} else {
            return XCTFail("Expected .pendingAsyncDecode, got \(outcome)")
        }
        wait(for: [readyExp], timeout: 3.0)

        // MUST retain texture in bounded one-shot handoff (NO decode-drop loop!) while activeBytes stays <= maxBytes!
        XCTAssertEqual(cache.cachedByteCount, 0)
        XCTAssertEqual(cache.oneShotByteCount, 32_768)
        XCTAssertEqual(cache.oneShotHandoffCount, 1)
        XCTAssertTrue(cache.containsCachedTexture(for: key32K, sessionID: 5))

        // Consuming via pinCachedTexture hits immediately AND second placement in same frame reuses same texture!
        let pinned1 = try XCTUnwrap(cache.pinCachedTexture(for: key32K, sessionID: 5))
        let pinned2 = try XCTUnwrap(cache.pinCachedTexture(for: key32K, sessionID: 5))
        XCTAssertTrue(pinned1.isOneShot)
        XCTAssertEqual(pinned1.byteSize, 32_768)
        XCTAssertTrue(pinned1.texture === pinned2.texture)
        XCTAssertEqual(cache.oneShotHandoffCount, 0)
        XCTAssertEqual(cache.oneShotByteCount, 32_768)

        // Unpin both placements -> releases one-shot texture & reclaims oneShotBytes completely.
        cache.unpin(keys: [pinned1.cacheKey, pinned2.cacheKey])
        XCTAssertEqual(cache.oneShotByteCount, 0)
        XCTAssertEqual(cache.retiredInFlightCount, 0)

        // Resource exceeding maxOneShotBytes (256x128 = 131,072 decoded bytes > 65,536) -> explicit .budgetBackpressure!
        let png128K = try makeSolidPNG(width: 256, height: 128, r: 200, g: 50, b: 50, a: 255)
        let res128K = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 11, revision: 1),
            payload: .png(png128K), pixelWidth: 256, pixelHeight: 128
        )
        let tooBigOutcome = cache.prepareTexture(for: res128K, sessionID: 5, pinForInFlight: false, allowAsyncDecode: true)
        if case .budgetBackpressure = tooBigOutcome {} else {
            XCTFail("Expected .budgetBackpressure for oversized resource > maxOneShotBytes, got \(tooBigOutcome)")
        }

        // In-flight async decode budget saturation MUST return .budgetBackpressure — NEVER sync-decode on caller thread!
        let gateSem = DispatchSemaphore(value: 0)
        let enteredHook = expectation(description: "first async decode entered hook")
        let tightAsyncCache = TerminalImageTextureCache(
            device: device, maxBytes: 1024 * 1024, maxOneShotBytes: 1024 * 1024,
            asyncDecodeThresholdBytes: 1, maxInFlightDecodeBytes: 32_768
        )
        tightAsyncCache.setAsyncDecodePreInsertHook { _ in
            enteredHook.fulfill()
            gateSem.wait()
        }
        let firstAsync = tightAsyncCache.prepareTexture(for: res32K, sessionID: 5, allowAsyncDecode: true)
        if case .pendingAsyncDecode = firstAsync {} else { return XCTFail("Expected pendingAsyncDecode") }
        wait(for: [enteredHook], timeout: 3.0)

        let res32KSecond = TerminalImageResource(
            key: ImageResourceKey(sourceGeneration: 1, resourceID: 12, revision: 1),
            payload: .png(png32K), pixelWidth: 128, pixelHeight: 64
        )
        let secondAsync = tightAsyncCache.prepareTexture(for: res32KSecond, sessionID: 5, allowAsyncDecode: true)
        if case .budgetBackpressure = secondAsync {} else {
            XCTFail("Saturated async decode budget MUST return .budgetBackpressure, never sync-decode; got \(secondAsync)")
        }
        XCTAssertFalse(tightAsyncCache.containsCachedTexture(for: res32KSecond.key, sessionID: 5))
        gateSem.signal()
    }

    func testAsyncDecodeAtomicReverificationPreventsZombieResurrectionOnDeletePruneUnbindAndReplace() throws {
        let device = try requireDevice()
        let pngData = try makeSolidPNG(width: 16, height: 16, r: 200, g: 100, b: 50, a: 255)

        func verifyNoZombie(actionName: String, mutateWhileInFlight: (TerminalImageTextureCache, ImageResourceKey) -> Void) {
            let cache = TerminalImageTextureCache(device: device, maxBytes: 1024 * 1024, asyncDecodeThresholdBytes: 1)
            let key = ImageResourceKey(sourceGeneration: 1, resourceID: 42, revision: 1)
            let resource = TerminalImageResource(key: key, payload: .png(pngData), pixelWidth: 16, pixelHeight: 16)

            let hookEntered = expectation(description: "\(actionName) entered pre-insert hook")
            let releaseHook = DispatchSemaphore(value: 0)
            let spuriousReady = OSAllocatedUnfairLock(initialState: 0)

            cache.setOnAsyncImageReadyKeyed { _ in spuriousReady.withLock { $0 += 1 } }
            cache.setAsyncDecodePreInsertHook { _ in
                hookEntered.fulfill()
                releaseHook.wait()
            }

            let out = cache.prepareTexture(for: resource, sessionID: 7, allowAsyncDecode: true)
            if case .pendingAsyncDecode = out {} else { XCTFail("\(actionName): expected pendingAsyncDecode"); return }
            wait(for: [hookEntered], timeout: 3.0)

            // Mutate (delete / prune / invalidateSession / replace / deviceRebuild) while async decode is paused!
            mutateWhileInFlight(cache, key)
            releaseHook.signal()

            // Synchronize cleanly by scheduling a trivial barrier probe on another key and verifying no zombie exists.
            let sentinelKey = ImageResourceKey(sourceGeneration: 99, resourceID: 999, revision: 1)
            let sentinelRes = TerminalImageResource(key: sentinelKey, payload: .png(pngData), pixelWidth: 16, pixelHeight: 16)
            let sentinelDone = expectation(description: "\(actionName) decode queue drained")
            cache.setAsyncDecodePreInsertHook(nil)
            cache.setOnAsyncImageReadyKeyed { readyKey in
                if readyKey.sourceID == 999 && readyKey.resourceKey == sentinelKey { sentinelDone.fulfill() }
                else if readyKey.sourceID == 7 && readyKey.resourceKey == key { spuriousReady.withLock { $0 += 1 } }
            }
            _ = cache.prepareTexture(for: sentinelRes, sessionID: 999, allowAsyncDecode: true)
            wait(for: [sentinelDone], timeout: 3.0)

            XCTAssertFalse(cache.containsCachedTexture(for: key, sessionID: 7), "\(actionName): zombie texture MUST NOT resurrect")
            XCTAssertEqual(spuriousReady.withLock { $0 }, 0, "\(actionName): stale async decode MUST NOT fire ready callback")
            XCTAssertEqual(cache.inFlightDecodeByteCount, 0, "\(actionName): decode byte reservation must be reclaimed")
        }

        verifyNoZombie(actionName: "invalidate(key:sessionID:)") { cache, key in
            cache.invalidate(key: key, sessionID: 7)
        }
        verifyNoZombie(actionName: "prune(retainingKeys:[])") { cache, _ in
            cache.prune(retainingKeys: [], forSession: 7)
        }
        verifyNoZombie(actionName: "invalidateSession") { cache, _ in
            cache.invalidateSession(sessionID: 7)
        }
        verifyNoZombie(actionName: "same-ID replace rev2") { cache, _ in
            let rev2 = TerminalRenderFixtureBuilder.makeRGBAImageResource(
                sourceGeneration: 1, resourceID: 42, revision: 2, width: 16, height: 16, rgba: (0, 255, 0, 255)
            )
            _ = cache.prepareTexture(for: rev2, sessionID: 7, allowAsyncDecode: false)
        }
        verifyNoZombie(actionName: "invalidateForDeviceRebuild") { cache, _ in
            cache.invalidateForDeviceRebuild(newDevice: device, deviceGeneration: 2)
        }
    }

    private func makeSolidPNG(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = a
        }
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cgImage: CGImage = try bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: sRGB, bitmapInfo: bitmapInfo
                  ),
                  let image = ctx.makeImage() else {
                throw XCTSkip("Unable to create CGImage for PNG fixture")
            }
            return image
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw XCTSkip("Unable to create PNG destination")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
    #endif
}
