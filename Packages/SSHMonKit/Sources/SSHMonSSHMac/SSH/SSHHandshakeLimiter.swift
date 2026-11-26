#if os(macOS)
import Darwin
import Foundation

/// Prevents SSH handshake storms against jump hosts and enterprise bastions (OpenSSH MaxStartups / Fail2Ban)
/// when waking from sleep or reconnecting multiple servers simultaneously.
public actor SSHHandshakeLimiter {
    public static let shared = SSHHandshakeLimiter()

    private let maxGlobal: Int
    private let maxPerScope: Int
    private let minimumSpacing: TimeInterval
    private var activeGlobal = 0
    private var activeByScope: [String: Int] = [:]
    private var lastStartByScope: [String: ContinuousClock.Instant] = [:]
    private var waiters: [(id: UUID, scope: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init(maxGlobal: Int = 3, maxPerScope: Int = 2, minimumSpacing: TimeInterval = 0.25) {
        self.maxGlobal = max(1, maxGlobal)
        self.maxPerScope = max(1, maxPerScope)
        self.minimumSpacing = max(0, minimumSpacing)
    }

    public func acquire(scope: String) async throws -> @Sendable () -> Void {
        try Task.checkCancellation()
        let waiterID = UUID()
        if !canEnterImmediately(scope: scope) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waiters.append((id: waiterID, scope: scope, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        } else {
            enter(scope: scope)
        }
        try Task.checkCancellation()

        // Enforce spacing between back-to-back handshakes in the same scope (e.g. same jump bastion).
        if minimumSpacing > 0, let previous = lastStartByScope[scope] {
            let elapsed = previous.duration(to: .now)
            let required = Duration.milliseconds(Int(minimumSpacing * 1000))
            if elapsed < required {
                do {
                    try await Task.sleep(for: required - elapsed)
                } catch {
                    release(scope: scope)
                    throw error
                }
            }
        }
        lastStartByScope[scope] = .now

        let released = OSAllocatedFlag()
        return {
            guard released.trySet() else { return }
            Task { await self.release(scope: scope) }
        }
    }

    private func canEnterImmediately(scope: String) -> Bool {
        waiters.isEmpty && activeGlobal < maxGlobal && (activeByScope[scope] ?? 0) < maxPerScope
    }

    private func enter(scope: String) {
        activeGlobal += 1
        activeByScope[scope, default: 0] += 1
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: index)
            removed.continuation.resume()
        }
    }

    private func release(scope: String) {
        activeGlobal = max(0, activeGlobal - 1)
        if let current = activeByScope[scope] {
            if current <= 1 { activeByScope.removeValue(forKey: scope) }
            else { activeByScope[scope] = current - 1 }
        }
        pumpWaiters()
    }

    private func pumpWaiters() {
        var index = 0
        while index < waiters.count && activeGlobal < maxGlobal {
            let candidate = waiters[index]
            if (activeByScope[candidate.scope] ?? 0) < maxPerScope {
                waiters.remove(at: index)
                enter(scope: candidate.scope)
                candidate.continuation.resume()
            } else {
                index += 1
            }
        }
    }
}

private final class OSAllocatedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func trySet() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}

// MARK: - Unbuffered POSIX Pipe Reader

/// Reads a single available chunk from a pipe without waiting to fill a multi-kilobyte
/// Foundation `FileHandle.read(upToCount:)` buffer and without Objective-C NSExceptions.
enum SSHStreamPipe {
    static func readChunk(from handle: FileHandle, maxBytes: Int = 16_384) -> Data? {
        let capacity = max(256, maxBytes)
        return withExtendedLifetime(handle) {
            let fd = handle.fileDescriptor
            guard fd >= 0 else { return nil }
            var buffer = Data(count: capacity)
            let readCount: Int = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let count = Darwin.read(fd, base, raw.count)
                    if count < 0 && errno == EINTR { continue }
                    return count
                }
            }
            guard readCount > 0 else { return nil }
            buffer.count = readCount
            return buffer
        }
    }
}
#endif
