import Foundation
import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
import os
@testable import SwiftTerm

// MARK: - Non-Blocking Async One-Shot Timer & Event Signal (Zero sleep / Zero polling / Live Main RunLoop)

/// Event-driven one-shot timer that suspends async tasks without busy-waiting or blocking the main RunLoop.
enum RenderTestOneShotTimer {
    private final class TimerBox: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)
    }

    static func wait(duration: Duration) async {
        let ns = TerminalTimingRingBuffer.nanoseconds(from: duration)
        guard ns > 0 else { return }
        let box = TimerBox()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue.global(qos: .userInteractive))
            box.lock.withLock { $0 = timer }
            let clamped = Int(min(UInt64(Int.max), ns))
            timer.schedule(deadline: .now() + .nanoseconds(clamped), leeway: .microseconds(100))
            timer.setEventHandler {
                let active = box.lock.withLock { t -> DispatchSourceTimer? in
                    let cur = t; t = nil; return cur
                }
                active?.setEventHandler(handler: nil)
                active?.cancel()
                if active != nil { continuation.resume() }
            }
            timer.resume()
        }
    }
}

/// Async event-driven condition signal (zero polling, zero `sleep`, never blocks `@MainActor` RunLoop).
final class RenderTestAsyncSignal: @unchecked Sendable {
    private struct Waiter: Sendable {
        let id: UInt64
        let predicate: @Sendable () -> Bool
        let continuation: CheckedContinuation<Bool, Never>
        let timer: DispatchSourceTimer
    }

    private struct State: @unchecked Sendable {
        var nextID: UInt64 = 0
        var waiters: [Waiter] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let ready: [(CheckedContinuation<Bool, Never>, DispatchSourceTimer)] = state.withLock { s in
            var matched: [(CheckedContinuation<Bool, Never>, DispatchSourceTimer)] = []
            var remaining: [Waiter] = []
            remaining.reserveCapacity(s.waiters.count)
            for w in s.waiters {
                if w.predicate() {
                    matched.append((w.continuation, w.timer))
                } else {
                    remaining.append(w)
                }
            }
            s.waiters = remaining
            return matched
        }
        for (cont, timer) in ready {
            timer.setEventHandler(handler: nil)
            timer.cancel()
            cont.resume(returning: true)
        }
    }

    @discardableResult
    func wait(timeout: TimeInterval, until predicate: @escaping @Sendable () -> Bool) async -> Bool {
        if predicate() { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
            let waiterID: UInt64? = state.withLock { s in
                if predicate() { return nil }
                s.nextID &+= 1
                let id = s.nextID
                s.waiters.append(Waiter(id: id, predicate: predicate, continuation: continuation, timer: timer))
                return id
            }
            guard let id = waiterID else {
                timer.cancel()
                continuation.resume(returning: true)
                return
            }
            let timeoutNs = Int(min(Double(Int.max), max(1_000_000.0, timeout * 1_000_000_000.0)))
            timer.schedule(deadline: .now() + .nanoseconds(timeoutNs), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let expired: Waiter? = self.state.withLock { s in
                    guard let idx = s.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return s.waiters.remove(at: idx)
                }
                if let w = expired {
                    w.timer.setEventHandler(handler: nil)
                    w.timer.cancel()
                    w.continuation.resume(returning: w.predicate())
                }
            }
            timer.resume()
        }
    }
}

/// Thread-safe event latch for non-MainActor background synchronization only (zero polling, zero sleep).
/// NEVER call `wait` on `@MainActor` when WindowServer/AppKit events must remain live — use `RenderTestAsyncSignal`.
final class RenderTestConditionLatch: @unchecked Sendable {
    private let condition = NSCondition()
    private var signalCount: UInt64 = 0

    func signal() {
        condition.lock()
        signalCount &+= 1
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    func wait(timeout: TimeInterval, until predicate: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !predicate() {
            if !condition.wait(until: deadline) { return predicate() }
        }
        return true
    }
}

// MARK: - Real Serial Parser Queue Driver (Guard + Slices + Drain + One-Shot DEC 2026 Timer)

/// Drives a real `TerminalStateGuard` on a dedicated serial parser queue exactly as P2-03 & §1 specify:
/// bounded slices (`TerminalParseBudget`), `drainEvents()` after each slice, and a one-shot
/// DEC 2026 `DispatchSourceTimer` armed strictly from `guard.synchronizedOutputDeadline`.
final class RealTerminalParserDriver: @unchecked Sendable {
    let guardState: TerminalStateGuard
    let source: TerminalRenderSource
    let queue: DispatchQueue

    private struct MetricsState: Sendable {
        var parserThreadIDs: Set<UInt64> = []
        var sawMainThread = false
        var sliceCount: UInt64 = 0
        var totalConsumedBytes: UInt64 = 0
        var events: [TerminalParseEvent] = []
        var sliceLockDurationsNs: [UInt64] = []
        var decTimerExpirations: UInt64 = 0
        var onSliceCompleted: (@Sendable (UInt64) -> Void)?
    }

    private let metrics = OSAllocatedUnfairLock(initialState: MetricsState())
    private var armedDeadline: ContinuousClock.Instant?
    private var decTimer: DispatchSourceTimer?
    private var isClosed = false

    init(
        options: TerminalOptions = TerminalOptions(cols: 80, rows: 24, scrollback: 10_000),
        label: String = "com.airtty.test.parser"
    ) {
        self.guardState = TerminalStateGuard(options: options)
        self.source = TerminalRenderSource(state: guardState)
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    deinit { close() }

    static func currentThreadID() -> UInt64 {
        var tid: UInt64 = 0
        pthread_threadid_np(nil, &tid)
        return tid
    }

    /// Queries process physical memory footprint via Darwin `task_vm_info` (used for S8 peak temp memory).
    static func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func setOnSliceCompleted(_ handler: (@Sendable (UInt64) -> Void)?) {
        metrics.withLock { $0.onSliceCompleted = handler }
    }

    func enqueue(text: String, budget: TerminalParseBudget = .init(), completion: (@Sendable () -> Void)? = nil) {
        enqueue(bytes: Array(text.utf8), budget: budget, completion: completion)
    }

    func enqueue(bytes: [UInt8], budget: TerminalParseBudget = .init(), completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { completion?(); return }
            self.feedSlicesOnParserQueue(bytes[...], budget: budget, completion: completion)
        }
    }

    func feedAsync(_ text: String, budget: TerminalParseBudget = .init()) async {
        await feedAsync(bytes: Array(text.utf8), budget: budget)
    }

    func feedAsync(bytes: [UInt8], budget: TerminalParseBudget = .init()) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enqueue(bytes: bytes, budget: budget) { continuation.resume() }
        }
    }

    func feedSync(_ text: String, budget: TerminalParseBudget = .init()) {
        feedSync(bytes: Array(text.utf8), budget: budget)
    }

    func feedSync(bytes: [UInt8], budget: TerminalParseBudget = .init()) {
        let done = DispatchSemaphore(value: 0)
        enqueue(bytes: bytes, budget: budget) { done.signal() }
        done.wait()
    }

    func resizeSync(cols: Int, rows: Int) {
        queue.sync {
            recordThreadOnParserQueue()
            guardState.resize(cols: cols, rows: rows)
            drainAndSyncTimerOnParserQueue()
        }
    }

    func resizeAsync(cols: Int, rows: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else { continuation.resume(); return }
                self.recordThreadOnParserQueue()
                self.guardState.resize(cols: cols, rows: rows)
                self.drainAndSyncTimerOnParserQueue()
                continuation.resume()
            }
        }
    }

    /// Measures true 3-timestamp lock-acquire wait, single lock hold, and off-lock reflow for `resize`.
    func measureResizeAsync(cols: Int, rows: Int) async -> TerminalLockTimingMeasurement {
        await withCheckedContinuation { (continuation: CheckedContinuation<TerminalLockTimingMeasurement, Never>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else {
                    continuation.resume(returning: TerminalLockTimingMeasurement(totalWaitNs: 0, totalHoldNs: 0, maxSingleHoldNs: 0, offLockNs: 0, lockAcquisitions: 0))
                    return
                }
                self.recordThreadOnParserQueue()
                let m = self.guardState.resizeMeasured(cols: cols, rows: rows)
                self.drainAndSyncTimerOnParserQueue()
                continuation.resume(returning: m)
            }
        }
    }

    /// Measures true 3-timestamp lock-acquire wait, in-lock hold, and off-lock post work for `scroll`.
    @MainActor
    static func measureScroll(
        guardState: TerminalStateGuard,
        request: TerminalScrollRequest
    ) -> (state: TerminalScrollState, waitNs: UInt64, holdNs: UInt64, offLockNs: UInt64) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var tLock = t0
        var tUnlock = t0
        let res = guardState.scroll(
            request,
            onLock: { tLock = DispatchTime.now().uptimeNanoseconds },
            onUnlock: { tUnlock = DispatchTime.now().uptimeNanoseconds }
        )
        let tEnd = DispatchTime.now().uptimeNanoseconds
        return (
            res,
            tLock >= t0 ? tLock - t0 : 0,
            tUnlock >= tLock ? tUnlock - tLock : 0,
            tEnd >= tUnlock ? tEnd - tUnlock : 0
        )
    }

    func setCellMetricsSync(_ cellMetrics: TerminalCellMetrics) {
        queue.sync {
            recordThreadOnParserQueue()
            guardState.setCellMetrics(cellMetrics)
        }
    }

    func setCellMetricsAsync(_ cellMetrics: TerminalCellMetrics) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                guard let self, !self.isClosed else { continuation.resume(); return }
                self.recordThreadOnParserQueue()
                self.guardState.setCellMetrics(cellMetrics)
                continuation.resume()
            }
        }
    }

    func serializeStateSync() throws -> Data {
        try queue.sync {
            recordThreadOnParserQueue()
            return try guardState.serializeState()
        }
    }

    func restoreStateSync(_ data: Data) throws {
        try queue.sync {
            recordThreadOnParserQueue()
            try guardState.restoreState(data)
            drainAndSyncTimerOnParserQueue()
        }
    }

    func installPaletteSync(_ colors: [Color]) {
        queue.sync {
            recordThreadOnParserQueue()
            guardState.withLock { $0.installPalette(colors: colors) }
            drainAndSyncTimerOnParserQueue()
        }
    }

    func withParserLockSync<R: Sendable>(_ body: @Sendable (Terminal) throws -> R) rethrows -> R {
        try queue.sync {
            recordThreadOnParserQueue()
            let res = try guardState.withLock(body)
            drainAndSyncTimerOnParserQueue()
            return res
        }
    }

    func close() {
        queue.sync {
            isClosed = true
            decTimer?.cancel()
            decTimer = nil
            armedDeadline = nil
        }
    }

    var parserThreadIDs: Set<UInt64> { metrics.withLock { $0.parserThreadIDs } }
    var parserSawMainThread: Bool { metrics.withLock { $0.sawMainThread } }
    var sliceCount: UInt64 { metrics.withLock { $0.sliceCount } }
    var totalConsumedBytes: UInt64 { metrics.withLock { $0.totalConsumedBytes } }
    var decTimerExpirations: UInt64 { metrics.withLock { $0.decTimerExpirations } }
    var recordedEvents: [TerminalParseEvent] { metrics.withLock { $0.events } }
    var sliceLockDurationsNs: [UInt64] { metrics.withLock { $0.sliceLockDurationsNs } }

    func clearRecordedEvents() { metrics.withLock { $0.events.removeAll() } }

    private func recordThreadOnParserQueue() {
        let tid = Self.currentThreadID()
        let isMain = Thread.isMainThread
        metrics.withLock { $0.parserThreadIDs.insert(tid); if isMain { $0.sawMainThread = true } }
    }

    private func feedSlicesOnParserQueue(
        _ remaining: ArraySlice<UInt8>, budget: TerminalParseBudget, completion: (@Sendable () -> Void)?
    ) {
        guard !isClosed else { completion?(); return }
        recordThreadOnParserQueue()
        guard !remaining.isEmpty else {
            drainAndSyncTimerOnParserQueue(); completion?(); return
        }
        let t0 = ContinuousClock.now
        let consumed = guardState.feed(remaining, budget: budget)
        let elapsed = TerminalTimingRingBuffer.nanoseconds(from: t0.duration(to: .now))
        let (countNow, hook) = metrics.withLock { s -> (UInt64, (@Sendable (UInt64) -> Void)?) in
            s.sliceCount &+= 1
            s.totalConsumedBytes &+= UInt64(max(0, consumed))
            s.sliceLockDurationsNs.append(elapsed)
            return (s.sliceCount, s.onSliceCompleted)
        }
        drainAndSyncTimerOnParserQueue()
        hook?(countNow)
        let next = remaining.dropFirst(consumed)
        if next.isEmpty || consumed == 0 {
            completion?()
        } else {
            queue.async { [weak self] in
                self?.feedSlicesOnParserQueue(next, budget: budget, completion: completion)
            }
        }
    }

    private func drainAndSyncTimerOnParserQueue() {
        let drained = guardState.drainEvents()
        if !drained.isEmpty { metrics.withLock { $0.events.append(contentsOf: drained) } }
        syncDECTimerOnParserQueue()
    }

    private func syncDECTimerOnParserQueue() {
        let deadline = guardState.synchronizedOutputDeadline
        if deadline == armedDeadline { return }
        decTimer?.cancel(); decTimer = nil; armedDeadline = deadline
        guard let target = deadline else { return }

        let now = ContinuousClock.now
        let remaining = now < target ? now.duration(to: target) : .zero
        let remainingNs = TerminalTimingRingBuffer.nanoseconds(from: remaining)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(UInt64(Int.max), remainingNs))), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isClosed, self.armedDeadline == target else { return }
            if self.guardState.expireSynchronizedOutput(at: .now) {
                self.metrics.withLock { $0.decTimerExpirations &+= 1 }
            }
            self.armedDeadline = nil; self.decTimer?.cancel(); self.decTimer = nil
            self.drainAndSyncTimerOnParserQueue()
        }
        decTimer = timer
        timer.resume()
    }
}

// MARK: - PNG Export & Pixel Utilities

enum RenderTestImageIO {
    static func makeCGImage(from result: TerminalOffscreenCaptureResult) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(data: result.bgraPixels as CFData),
              let cgImage = CGImage(
                  width: result.width, height: result.height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: result.bytesPerRow, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw MetalError.pipelineCreationFailed("Failed to create CGImage for PNG export")
        }
        return cgImage
    }

    static func writeCGImageAsPNG(_ cgImage: CGImage, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MetalError.pipelineCreationFailed("Failed to create PNG destination at \(url.path)")
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw MetalError.pipelineCreationFailed("Failed to finalize PNG at \(url.path)")
        }
    }

    static func writeBGRAAsPNG(_ result: TerminalOffscreenCaptureResult, to url: URL) throws {
        try writeCGImageAsPNG(try makeCGImage(from: result), to: url)
    }

    static func pixelBGRA(in capture: TerminalOffscreenCaptureResult, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let o = max(0, min(capture.height - 1, y)) * capture.bytesPerRow + max(0, min(capture.width - 1, x)) * 4
        return (capture.bgraPixels[o], capture.bgraPixels[o + 1], capture.bgraPixels[o + 2], capture.bgraPixels[o + 3])
    }

    static func countPixelsMatching(
        in capture: TerminalOffscreenCaptureResult, rect: (x0: Int, y0: Int, x1: Int, y1: Int)? = nil,
        predicate: (_ b: UInt8, _ g: UInt8, _ r: UInt8, _ a: UInt8) -> Bool
    ) -> Int {
        let x0 = max(0, rect?.x0 ?? 0), y0 = max(0, rect?.y0 ?? 0)
        let x1 = min(capture.width, rect?.x1 ?? capture.width), y1 = min(capture.height, rect?.y1 ?? capture.height)
        var count = 0
        for y in y0..<y1 {
            let rowBase = y * capture.bytesPerRow
            for x in x0..<x1 {
                let o = rowBase + x * 4
                if predicate(capture.bgraPixels[o], capture.bgraPixels[o + 1], capture.bgraPixels[o + 2], capture.bgraPixels[o + 3]) { count += 1 }
            }
        }
        return count
    }

    static func makeSolidPNGData(width: Int, height: Int, rgba: (UInt8, UInt8, UInt8, UInt8)) throws -> Data {
        var bytes = Data(capacity: width * height * 4)
        for _ in 0..<(width * height) { bytes.append(contentsOf: [rgba.0, rgba.1, rgba.2, rgba.3]) }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw MetalError.pipelineCreationFailed("Failed to build test PNG CGImage")
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw MetalError.pipelineCreationFailed("Failed to create test PNG encoder")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { throw MetalError.pipelineCreationFailed("Failed to encode test PNG") }
        return data as Data
    }
}
