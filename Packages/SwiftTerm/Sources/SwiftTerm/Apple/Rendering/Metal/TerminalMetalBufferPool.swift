#if canImport(Metal)
import Foundation
import Metal
import os

/// Cross-platform, device-generation-tagged Metal buffer pool for per-frame vertex/cell uploads.
///
/// Guarantees:
/// - Thread-safe recycling from asynchronous `MTLCommandBuffer.addCompletedHandler` closures.
/// - Buffers completed after `invalidate(newDevice:)` are dropped instead of contaminating the new device.
/// - Bounded per-bucket and total cached byte capacity.
public final class TerminalMetalBufferPool: @unchecked Sendable {
    public typealias BufferAllocator = @Sendable (MTLDevice, Int) -> MTLBuffer?

    private struct State {
        var device: MTLDevice
        var deviceGeneration: UInt64
        var available: [Int: [MTLBuffer]] = [:]
        var cachedBytes: Int = 0
    }

    private let alignment: Int = 256
    private let maxBuffersPerBucket: Int
    private let maxTotalCachedBytes: Int
    private let bufferAllocator: BufferAllocator
    private let lock = OSAllocatedUnfairLock()
    private var storage: State

    public init(
        device: MTLDevice,
        deviceGeneration: UInt64 = 1,
        maxBuffersPerBucket: Int = 8,
        maxTotalCachedBytes: Int = 16 * 1024 * 1024,
        bufferAllocator: @escaping BufferAllocator = { dev, length in
            dev.makeBuffer(length: length, options: .storageModeShared)
        }
    ) {
        self.maxBuffersPerBucket = max(1, maxBuffersPerBucket)
        self.maxTotalCachedBytes = max(4096, maxTotalCachedBytes)
        self.bufferAllocator = bufferAllocator
        self.storage = State(device: device, deviceGeneration: deviceGeneration)
    }

    public var cachedByteCount: Int {
        lock.withLockUnchecked { storage.cachedBytes }
    }

    public var currentDeviceGeneration: UInt64 {
        lock.withLockUnchecked { storage.deviceGeneration }
    }

    /// Acquires a pooled or freshly allocated `MTLBuffer`, copies `elements` into it, and returns
    /// both the buffer and the owning `deviceGeneration` for later completion recycling.
    public func makeBuffer<T>(_ elements: [T]) -> (buffer: MTLBuffer, deviceGeneration: UInt64)? {
        let byteCount = elements.count * MemoryLayout<T>.stride
        guard byteCount > 0 else { return nil }
        let alignedLength = ((byteCount + alignment - 1) / alignment) * alignment

        let (cached, device, generation): (MTLBuffer?, MTLDevice, UInt64) = lock.withLockUnchecked {
            if var bucket = storage.available[alignedLength], let reused = bucket.popLast() {
                if bucket.isEmpty {
                    storage.available.removeValue(forKey: alignedLength)
                } else {
                    storage.available[alignedLength] = bucket
                }
                storage.cachedBytes -= alignedLength
                return (reused, storage.device, storage.deviceGeneration)
            }
            return (nil, storage.device, storage.deviceGeneration)
        }

        guard let buffer = cached ?? bufferAllocator(device, alignedLength) else {
            return nil
        }
        elements.withUnsafeBytes { raw in
            guard let src = raw.baseAddress else { return }
            memcpy(buffer.contents(), src, byteCount)
        }
        return (buffer, generation)
    }

    /// Recycles `buffers` upon GPU command buffer completion, ignoring stale device generations.
    public func recycle(_ buffers: [MTLBuffer], deviceGeneration: UInt64) {
        guard !buffers.isEmpty else { return }
        let lengths = buffers.map(\.length)
        lock.withLockUnchecked {
            guard storage.deviceGeneration == deviceGeneration else { return }
            for (buffer, length) in zip(buffers, lengths) {
                guard storage.cachedBytes + length <= maxTotalCachedBytes else { continue }
                var bucket = storage.available[length, default: []]
                guard bucket.count < maxBuffersPerBucket else { continue }
                bucket.append(buffer)
                storage.available[length] = bucket
                storage.cachedBytes += length
            }
        }
    }

    /// Invalidates all pooled buffers and switches to `newDevice` on device rebuild.
    public func invalidate(newDevice: MTLDevice, deviceGeneration: UInt64) {
        let retired = lock.withLockUnchecked {
            let previous = storage
            storage = State(device: newDevice, deviceGeneration: deviceGeneration)
            return previous
        }
        withExtendedLifetime(retired) {}
    }
}
#endif
