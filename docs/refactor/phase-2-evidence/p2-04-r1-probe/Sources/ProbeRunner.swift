import AppKit
import Foundation
import Metal
import OSLog
import QuartzCore
import os

final class UncheckedMetalLayerBox: @unchecked Sendable {
    let layer: CAMetalLayer
    init(_ layer: CAMetalLayer) { self.layer = layer }
}

final class ProbeDataStore: @unchecked Sendable {
    struct WindowStatusSnapshot: Sendable {
        var screenLocked: Bool = false
        var windowOccluded: Bool = false
        var appActive: Bool = true
        var keyWindow: Bool = true
    }

    private struct State {
        var frames: [FrameRecord] = []
        var inputs: [InputEventRecord] = []
        var inFlightCompleted: Int = 0
        var inFlightPresented: Int = 0
        var windowStatus = WindowStatusSnapshot()
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func updateWindowStatus(_ status: WindowStatusSnapshot) {
        lock.withLock { $0.windowStatus = status }
    }

    func currentWindowStatus() -> WindowStatusSnapshot {
        lock.withLock { $0.windowStatus }
    }

    func appendFrame(_ record: FrameRecord) -> Int {
        lock.withLock { state in
            let idx = state.frames.count
            state.frames.append(record)
            state.inFlightCompleted += 1
            state.inFlightPresented += 1
            return idx
        }
    }

    func markCompleted(index: Int, cbTime: Double, gpuStart: Double, gpuEnd: Double, status: String) {
        lock.withLock { state in
            guard index < state.frames.count else { return }
            state.frames[index].completedCbS = cbTime
            state.frames[index].gpuStartS = gpuStart
            state.frames[index].gpuEndS = gpuEnd
            state.frames[index].cmdStatus = status
            state.inFlightCompleted = max(0, state.inFlightCompleted - 1)
        }
    }

    func markPresented(index: Int, cbTime: Double, presentedTime: Double) -> FrameRecord? {
        lock.withLock { state in
            guard index < state.frames.count else { return nil }
            guard state.frames[index].presentedTimeS == nil else { return state.frames[index] }
            state.frames[index].presentedCbS = cbTime
            state.frames[index].presentedTimeS = presentedTime
            state.inFlightPresented = max(0, state.inFlightPresented - 1)
            return state.frames[index]
        }
    }

    func markWatchdogTimeout(index: Int, cbTime: Double) -> Bool {
        lock.withLock { state in
            guard index >= 0 && index < state.frames.count else { return false }
            guard state.frames[index].presentedTimeS == nil else { return false }
            state.frames[index].presentedCbS = cbTime
            state.frames[index].presentedTimeS = 0.0
            state.frames[index].cmdStatus = "watchdog_missing_presented"
            state.inFlightPresented = max(0, state.inFlightPresented - 1)
            return true
        }
    }

    func appendInput(_ record: InputEventRecord) -> Int {
        lock.withLock { state in
            let idx = state.inputs.count
            state.inputs.append(record)
            return idx
        }
    }

    func updateInput(index: Int, _ body: (inout InputEventRecord) -> Void) {
        lock.withLock { state in
            guard index < state.inputs.count else { return }
            body(&state.inputs[index])
        }
    }

    func inFlightCounts() -> (completed: Int, presented: Int) {
        lock.withLock { ($0.inFlightCompleted, $0.inFlightPresented) }
    }

    func resetInFlightCounts() {
        lock.withLock {
            $0.inFlightCompleted = 0
            $0.inFlightPresented = 0
        }
    }

    func drainAndClassify() -> (frames: [FrameRecord], inputs: [InputEventRecord]) {
        lock.withLock { state in
            var frames = state.frames
            let inputs = state.inputs
            state.frames.removeAll(keepingCapacity: true)
            state.inputs.removeAll(keepingCapacity: true)
            state.inFlightCompleted = 0
            state.inFlightPresented = 0
            ZeroClassifier.classify(records: &frames)
            return (frames, inputs)
        }
    }
}

final class ProbeBackgroundRunLoop: @unchecked Sendable {
    private struct CommandState {
        var cfRunLoop: CFRunLoop?
        var source: CFRunLoopSource?
        var commands: [@Sendable (RunLoop) -> Void] = []
        var shouldStop: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<CommandState>(initialState: CommandState())
    private let started = DispatchSemaphore(value: 0)
    private let stopped = DispatchSemaphore(value: 0)
    private var thread: Thread?

    func start() {
        let t = Thread { [weak self] in
            guard let self else { return }
            Thread.current.name = "probe.bg.render.runloop"
            Thread.current.qualityOfService = .userInteractive
            let rl = RunLoop.current
            let cfRL = rl.getCFRunLoop()
            let unmanaged = Unmanaged.passUnretained(self).toOpaque()
            var ctx = CFRunLoopSourceContext(
                version: 0,
                info: unmanaged,
                retain: nil,
                release: nil,
                copyDescription: nil,
                equal: nil,
                hash: nil,
                schedule: nil,
                cancel: nil,
                perform: { info in
                    guard let info else { return }
                    let host = Unmanaged<ProbeBackgroundRunLoop>.fromOpaque(info).takeUnretainedValue()
                    host.drainCommands(on: RunLoop.current)
                }
            )
            let src = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx)!
            CFRunLoopAddSource(cfRL, src, .commonModes)

            self.lock.withLock {
                $0.cfRunLoop = cfRL
                $0.source = src
            }
            self.started.signal()

            while true {
                let stopping = self.lock.withLock { $0.shouldStop }
                if stopping { break }
                autoreleasepool {
                    _ = CFRunLoopRunInMode(.defaultMode, 0.25, true)
                }
            }

            self.drainCommands(on: rl)
            CFRunLoopSourceInvalidate(src)
            self.lock.withLock {
                $0.cfRunLoop = nil
                $0.source = nil
            }
            self.stopped.signal()
        }
        t.qualityOfService = .userInteractive
        self.thread = t
        t.start()
        started.wait()
    }

    func enqueue(_ command: @escaping @Sendable (RunLoop) -> Void) {
        let target: (CFRunLoop, CFRunLoopSource)? = lock.withLock { state in
            state.commands.append(command)
            if let rl = state.cfRunLoop, let src = state.source {
                return (rl, src)
            }
            return nil
        }
        if let (rl, src) = target {
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
        }
    }

    private func drainCommands(on runLoop: RunLoop) {
        while true {
            let batch: [@Sendable (RunLoop) -> Void] = lock.withLock { state in
                let b = state.commands
                state.commands.removeAll(keepingCapacity: true)
                return b
            }
            if batch.isEmpty { break }
            for cmd in batch {
                cmd(runLoop)
            }
        }
    }

    func stop() {
        let target: (CFRunLoop, CFRunLoopSource)? = lock.withLock { state in
            state.shouldStop = true
            if let rl = state.cfRunLoop, let src = state.source {
                return (rl, src)
            }
            return nil
        }
        if let (rl, src) = target {
            CFRunLoopSourceSignal(src)
            CFRunLoopWakeUp(rl)
            CFRunLoopStop(rl)
        }
        stopped.wait()
        thread = nil
    }
}

final class ProbeDisplayLinkBridge: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    typealias TickHandler = @Sendable (
        _ callbackS: Double,
        _ targetTimestampS: Double,
        _ targetPresentationS: Double,
        _ drawable: CAMetalDrawable
    ) -> Void

    private struct HandlerState {
        var handler: TickHandler? = nil
    }

    let displayLink: CAMetalDisplayLink
    private var attachedRunLoop: RunLoop?
    private let lock = OSAllocatedUnfairLock<HandlerState>(initialState: HandlerState())

    init(metalLayer: CAMetalLayer, preferredFrameLatency: Float, maxHz: Int) {
        self.displayLink = CAMetalDisplayLink(metalLayer: metalLayer)
        super.init()
        self.displayLink.delegate = self
        self.displayLink.isPaused = true
        self.displayLink.preferredFrameLatency = preferredFrameLatency
        let hz = Float(max(30, maxHz))
        self.displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
    }

    func setTickHandler(_ handler: TickHandler?) {
        lock.withLock { $0.handler = handler }
    }

    func attach(to runLoop: RunLoop) {
        displayLink.add(to: runLoop, forMode: .common)
        attachedRunLoop = runLoop
    }

    func setPaused(_ paused: Bool) {
        if displayLink.isPaused != paused {
            displayLink.isPaused = paused
        }
    }

    func invalidate() {
        setTickHandler(nil)
        displayLink.isPaused = true
        if let rl = attachedRunLoop {
            displayLink.remove(from: rl, forMode: .common)
            attachedRunLoop = nil
        }
        displayLink.invalidate()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        _ = link
        let cbS = CACurrentMediaTime()
        guard let handler = lock.withLock({ $0.handler }) else { return }
        handler(cbS, update.targetTimestamp, update.targetPresentationTimestamp, update.drawable)
    }
}

@objc final class CADisplayLinkTrampoline: NSObject, @unchecked Sendable {
    typealias TickHandler = @Sendable (_ cbS: Double, _ timestampS: Double, _ targetTimestampS: Double) -> Void
    private struct HandlerState {
        var handler: TickHandler? = nil
    }
    private let lock = OSAllocatedUnfairLock<HandlerState>(initialState: HandlerState())

    func setHandler(_ handler: TickHandler?) {
        lock.withLock { $0.handler = handler }
    }

    @objc func onDisplayLinkTick(_ link: CADisplayLink) {
        let cbS = CACurrentMediaTime()
        guard let handler = lock.withLock({ $0.handler }) else { return }
        handler(cbS, link.timestamp, link.targetTimestamp)
    }
}

final class ProbeCADisplayLinkBridge: @unchecked Sendable {
    let displayLink: CADisplayLink
    private let trampoline: CADisplayLinkTrampoline
    private var attachedRunLoop: RunLoop?

    @MainActor
    init(view: NSView, maxHz: Int) {
        let tramp = CADisplayLinkTrampoline()
        let link = view.displayLink(target: tramp, selector: #selector(CADisplayLinkTrampoline.onDisplayLinkTick(_:)))
        link.isPaused = true
        let hz = Float(max(30, maxHz))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        self.trampoline = tramp
        self.displayLink = link
    }

    func setTickHandler(_ handler: CADisplayLinkTrampoline.TickHandler?) {
        trampoline.setHandler(handler)
    }

    func attach(to runLoop: RunLoop) {
        displayLink.add(to: runLoop, forMode: .common)
        attachedRunLoop = runLoop
    }

    func setPaused(_ paused: Bool) {
        if displayLink.isPaused != paused {
            displayLink.isPaused = paused
        }
    }

    func invalidate() {
        trampoline.setHandler(nil)
        displayLink.isPaused = true
        if let rl = attachedRunLoop {
            displayLink.remove(from: rl, forMode: .common)
            attachedRunLoop = nil
        }
        displayLink.invalidate()
    }
}

/// Non-blocking in-flight drawable budget tracker matching contract §5.2.1 ("取缓冲方式改定"):
/// Allows acquiring a drawable only when `inFlight < maxDrawableCount`, recycling a slot
/// once both GPU completion and presentation (or error/nil) have finished.
final class DirectDrawableBudget: @unchecked Sendable {
    private struct SlotFlags {
        var completed = false
        var presented = false
    }
    private struct State {
        var inFlight: Int = 0
        var nextID: UInt64 = 1
        var slots: [UInt64: SlotFlags] = [:]
        var onSlotFreed: (@Sendable () -> Void)? = nil
    }

    let maxDrawables: Int
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    init(maxDrawables: Int) {
        self.maxDrawables = max(1, maxDrawables)
    }

    func setOnSlotFreed(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { $0.onSlotFreed = handler }
    }

    func tryReserve() -> UInt64? {
        lock.withLock { s in
            guard s.inFlight < maxDrawables else { return nil }
            let id = s.nextID
            s.nextID &+= 1
            s.inFlight += 1
            s.slots[id] = SlotFlags()
            return id
        }
    }

    func releaseImmediately(_ id: UInt64) {
        let cb: (@Sendable () -> Void)? = lock.withLock { s in
            guard s.slots.removeValue(forKey: id) != nil else { return nil }
            s.inFlight = max(0, s.inFlight - 1)
            return s.onSlotFreed
        }
        cb?()
    }

    func markCompleted(_ id: UInt64, succeeded: Bool) {
        let cb: (@Sendable () -> Void)? = lock.withLock { s in
            guard var f = s.slots[id] else { return nil }
            f.completed = true
            if !succeeded || f.presented {
                s.slots.removeValue(forKey: id)
                s.inFlight = max(0, s.inFlight - 1)
                return s.onSlotFreed
            }
            s.slots[id] = f
            return nil
        }
        cb?()
    }

    func markPresented(_ id: UInt64) {
        let cb: (@Sendable () -> Void)? = lock.withLock { s in
            guard var f = s.slots[id] else { return nil }
            f.presented = true
            if f.completed {
                s.slots.removeValue(forKey: id)
                s.inFlight = max(0, s.inFlight - 1)
                return s.onSlotFreed
            }
            s.slots[id] = f
            return nil
        }
        cb?()
    }
}

struct ProbeRunOptions {
    enum Mode: String {
        case smoke
        case matrix
        case extended
        case bgthread
        case direct
        case directOptimal = "direct-optimal"
        case directColdNewWindow = "direct-cold-window"
        case trace
        case traceDirect = "trace-direct"
    }

    var mode: Mode = .smoke
    var outputDir: String = "."
    var layerMode: LayerMode = .backing
    var maxDrawables: Int = 2
    var preferredLatency: Float = 1.0
    var configFilter: String? = nil
    var traceDurationS: Double = 5.5
    var screenTarget: String = "builtin"
    var coldWindowSamples: Int = 1000
    var coldRetryMode: String = "timer"
}

@MainActor
final class ProbeExperimentController {
    let window: NSWindow
    let renderer: ProbeMetalRenderer
    let options: ProbeRunOptions
    let store = ProbeDataStore()
    let signposter = OSSignposter(subsystem: "com.airtty.p204.probe", category: "Probe")
    let poiLog = OSLog(subsystem: "com.airtty.p204.probe", category: .pointsOfInterest)

    var envReport: ProbeEnvironmentReport
    var measuredPeriodS: Double
    var maxHz: Int
    private var globalTokenCounter: UInt64 = 1

    private var activeBridge: ProbeDisplayLinkBridge?
    private var activeCADisplayLink: ProbeCADisplayLinkBridge?
    var activeBgLoop: ProbeBackgroundRunLoop?
    private var activeMetalLayer: CAMetalLayer?
    private var activeContentView: NSView?

    private var activeTimers: [DispatchSourceTimer] = []
    private var statusRefreshTimer: DispatchSourceTimer?
    private var onFinished: (() -> Void)?

    init(window: NSWindow, renderer: ProbeMetalRenderer, options: ProbeRunOptions) {
        self.window = window
        self.renderer = renderer
        self.options = options

        let disp = ProbeEnvironmentInspector.inspectDisplay(for: window)
        self.maxHz = max(30, disp.maximumFramesPerSecond)
        self.measuredPeriodS = 1.0 / Double(self.maxHz)

        let winSnap = ProbeEnvironmentInspector.inspectWindow(window)
        let iso = ISO8601DateFormatter().string(from: Date())
        var hostBuf = [CChar](repeating: 0, count: 256)
        let localHostName: String = gethostname(&hostBuf, hostBuf.count) == 0
            ? String(decoding: hostBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            : "localhost"
        self.envReport = ProbeEnvironmentReport(
            capturedAtISO8601: iso,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            hostName: localHostName,
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
            executablePath: CommandLine.arguments.first ?? "unknown",
            metalDeviceName: renderer.device.name,
            metalHasUnifiedMemory: renderer.device.hasUnifiedMemory,
            metalRecommendedMaxWorkingSetMiB: Double(renderer.device.recommendedMaxWorkingSetSize) / (1024.0 * 1024.0),
            display: disp,
            initialWindowVerification: winSnap
        )

        self.store.updateWindowStatus(
            ProbeDataStore.WindowStatusSnapshot(
                screenLocked: winSnap.screenIsLocked,
                windowOccluded: !winSnap.occlusionStateVisible,
                appActive: winSnap.appIsActive,
                keyWindow: winSnap.windowIsKey
            )
        )
    }

    func start(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished
        if options.mode != .directColdNewWindow {
            startWindowStatusRefreshTimer()
        }

        let initCheck = envReport.initialWindowVerification
        print(String(
            format: "[probe] mode=%@ display=%@ %dHz (T=%.3fms) scale=%.1f policy=%@ active=%@ key=%@ main=%@ visible=%@ unobstructed=%@ overlaps=%d locked=%@",
            options.mode.rawValue,
            envReport.display.localizedName,
            maxHz,
            measuredPeriodS * 1000.0,
            envReport.display.backingScaleFactor,
            initCheck.activationPolicyName,
            initCheck.appIsActive ? "true" : "false",
            initCheck.windowIsKey ? "true" : "false",
            initCheck.windowIsMain ? "true" : "false",
            initCheck.windowIsVisible ? "true" : "false",
            initCheck.isUnobstructed ? "true" : "false",
            initCheck.overlappingNormalWindows.count,
            initCheck.screenIsLocked ? "true" : "false"
        ))
        fflush(stdout)

        switch options.mode {
        case .smoke:
            let cfg = ProbeConfiguration(
                id: "smoke_backing_d2_l1",
                layerMode: .backing,
                maxDrawableCount: 2,
                preferredFrameLatency: 1.0,
                submitMode: .displayLink,
                runLoopMode: .main
            )
            runDisplayLinkSuite(
                configs: [cfg],
                continuousFrames: 60,
                idleSingleTrials: 3,
                idleBurstTrials: 3,
                randomInputSamples: 25,
                filePrefix: "raw-smoke"
            )

        case .matrix:
            var configs = ProbeConfiguration.matrixConfigs()
            if let f = options.configFilter, !f.isEmpty {
                configs = configs.filter { $0.id == f }
            }
            runDisplayLinkSuite(
                configs: configs,
                continuousFrames: 330,
                idleSingleTrials: 10,
                idleBurstTrials: 10,
                randomInputSamples: 220,
                filePrefix: "raw-matrix"
            )

        case .extended:
            let latTag = Int(options.preferredLatency)
            let cfg = ProbeConfiguration(
                id: "ext_\(options.layerMode.rawValue)_d\(options.maxDrawables)_l\(latTag)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: options.preferredLatency,
                submitMode: .displayLink,
                runLoopMode: .main
            )
            runDisplayLinkSuite(
                configs: [cfg],
                continuousFrames: 360,
                idleSingleTrials: 20,
                idleBurstTrials: 15,
                randomInputSamples: 360,
                filePrefix: "raw-optimal-extended"
            )

        case .bgthread:
            let latTag = Int(options.preferredLatency)
            let cfg = ProbeConfiguration(
                id: "bgthread_\(options.layerMode.rawValue)_d\(options.maxDrawables)_l\(latTag)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: options.preferredLatency,
                submitMode: .displayLink,
                runLoopMode: .bgThread
            )
            runDisplayLinkSuite(
                configs: [cfg],
                continuousFrames: 330,
                idleSingleTrials: 12,
                idleBurstTrials: 10,
                randomInputSamples: 260,
                filePrefix: "raw-bgthread-control"
            )

        case .direct:
            var configs = ProbeConfiguration.directRefConfigs()
            if let f = options.configFilter, !f.isEmpty {
                configs = configs.filter { $0.id == f }
            }
            runDirectNextDrawableSuite(
                configs: configs,
                continuousFrames: 330,
                idleSingleTrials: 15,
                idleBurstTrials: 10,
                randomInputSamples: 260,
                randomInputContinuousSamples: 220,
                filePrefix: "raw-nextdrawable-matrix"
            )

        case .directOptimal:
            let cfg = ProbeConfiguration(
                id: "direct_opt_\(options.layerMode.rawValue)_d\(options.maxDrawables)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: 0,
                submitMode: .directNextDrawable,
                runLoopMode: .bgThread
            )
            runDirectNextDrawableSuite(
                configs: [cfg],
                continuousFrames: 360,
                idleSingleTrials: 30,
                idleBurstTrials: 15,
                randomInputSamples: 1050,
                randomInputContinuousSamples: 1050,
                filePrefix: "raw-nextdrawable-optimal-1000"
            )

        case .directColdNewWindow:
            let cfg = ProbeConfiguration(
                id: "direct_cold_\(options.layerMode.rawValue)_d\(options.maxDrawables)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: 0,
                submitMode: .directNextDrawable,
                runLoopMode: .bgThread
            )
            runDirectColdNewWindowSuite(
                config: cfg,
                samples: options.coldWindowSamples,
                filePrefix: "raw-nextdrawable-cold-window"
            )

        case .trace:
            let latTag = Int(options.preferredLatency)
            let cfg = ProbeConfiguration(
                id: "trace_\(options.layerMode.rawValue)_d\(options.maxDrawables)_l\(latTag)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: options.preferredLatency,
                submitMode: .displayLink,
                runLoopMode: .main
            )
            runTraceScenario(config: cfg)

        case .traceDirect:
            let cfg = ProbeConfiguration(
                id: "trace_direct_\(options.layerMode.rawValue)_d\(options.maxDrawables)",
                layerMode: options.layerMode,
                maxDrawableCount: options.maxDrawables,
                preferredFrameLatency: 0,
                submitMode: .directNextDrawable,
                runLoopMode: .bgThread
            )
            runTraceDirectScenario(config: cfg)
        }
    }

    // MARK: - Helpers

    func nextToken() -> UInt64 {
        globalTokenCounter &+= 1
        return globalTokenCounter
    }

    private func startWindowStatusRefreshTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let locked = ProbeEnvironmentInspector.isScreenLocked()
            let occluded = !self.window.occlusionState.contains(.visible)
            let active = NSApplication.shared.isActive
            let key = self.window.isKeyWindow
            self.store.updateWindowStatus(
                ProbeDataStore.WindowStatusSnapshot(
                    screenLocked: locked,
                    windowOccluded: occluded,
                    appActive: active,
                    keyWindow: key
                )
            )
            // Keep probe window foreground/key if an unrelated background process momentarily steals focus.
            if !active || !key {
                NSApplication.shared.activate(ignoringOtherApps: true)
                self.window.makeKeyAndOrderFront(nil)
            }
        }
        timer.resume()
        statusRefreshTimer = timer
    }

    func scheduleAfter(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        let ns = max(100_000, Int(seconds * 1_000_000_000.0))
        timer.schedule(deadline: .now() + .nanoseconds(ns), leeway: .microseconds(100))
        timer.setEventHandler { [weak self, weak timer] in
            if let timer {
                timer.cancel()
                self?.activeTimers.removeAll { $0 === timer }
            }
            action()
        }
        activeTimers.append(timer)
        timer.resume()
    }

    func waitInFlightDrain(maxWaitS: Double = 1.2, completion: @escaping @MainActor () -> Void) {
        let deadline = CACurrentMediaTime() + maxWaitS
        func poll() {
            let counts = store.inFlightCounts()
            if (counts.completed == 0 && counts.presented == 0) || CACurrentMediaTime() >= deadline {
                if counts.completed > 0 || counts.presented > 0 {
                    print("[probe] warning: drain timeout with completed=\(counts.completed) presented=\(counts.presented)")
                    fflush(stdout)
                }
                completion()
                return
            }
            scheduleAfter(0.015) { poll() }
        }
        poll()
    }

    private func teardownActiveSurface(completion: @escaping @MainActor () -> Void) {
        let dl = activeBridge
        let cadl = activeCADisplayLink
        if let bg = activeBgLoop {
            if dl != nil || cadl != nil {
                bg.enqueue { _ in
                    dl?.invalidate()
                    cadl?.invalidate()
                }
                scheduleAfter(0.04) {
                    bg.stop()
                    self.activeBgLoop = nil
                    self.activeBridge = nil
                    self.activeCADisplayLink = nil
                    self.activeMetalLayer = nil
                    self.activeContentView = nil
                    completion()
                }
                return
            }
            bg.stop()
            activeBgLoop = nil
        } else {
            dl?.invalidate()
            cadl?.invalidate()
        }
        activeBridge = nil
        activeCADisplayLink = nil
        activeMetalLayer = nil
        activeContentView = nil
        completion()
    }

    private func setupSurface(
        for config: ProbeConfiguration,
        completion: @escaping @MainActor (_ metalLayer: CAMetalLayer, _ bridge: ProbeDisplayLinkBridge?) -> Void
    ) {
        teardownActiveSurface {
            // Re-assert foreground active key window before every config.
            NSApplication.shared.activate(ignoringOtherApps: true)
            self.window.makeKeyAndOrderFront(nil)

            let (view, metalLayer) = self.renderer.installLayer(
                mode: config.layerMode,
                in: self.window,
                maxDrawableCount: config.maxDrawableCount
            )
            self.activeContentView = view
            self.activeMetalLayer = metalLayer

            let bridge: ProbeDisplayLinkBridge?
            if config.submitMode == .displayLink {
                let b = ProbeDisplayLinkBridge(
                    metalLayer: metalLayer,
                    preferredFrameLatency: config.preferredFrameLatency,
                    maxHz: self.maxHz
                )
                if config.runLoopMode == .bgThread {
                    let bg = ProbeBackgroundRunLoop()
                    bg.start()
                    self.activeBgLoop = bg
                    bg.enqueue { rl in
                        b.attach(to: rl)
                    }
                } else {
                    b.attach(to: RunLoop.main)
                }
                self.activeBridge = b
                bridge = b
            } else {
                let bg = ProbeBackgroundRunLoop()
                bg.start()
                self.activeBgLoop = bg
                let cadl = ProbeCADisplayLinkBridge(view: view, maxHz: self.maxHz)
                self.activeCADisplayLink = cadl
                bg.enqueue { rl in
                    cadl.attach(to: rl)
                }
                bridge = nil
            }

            self.scheduleAfter(0.20) {
                let winSnap = ProbeEnvironmentInspector.inspectWindow(self.window)
                self.envReport.perConfigWindowChecks[config.id] = winSnap
                let layerSnap = ProbeEnvironmentInspector.inspectLayer(
                    config: config,
                    contentView: view,
                    metalLayer: metalLayer,
                    displayLink: bridge?.displayLink
                )
                self.envReport.configLayerSettings.append(layerSnap)
                print(String(
                    format: "[probe] config=%@ viewLayerIsMetal=%@ chain=%@ maxDraw=%d lat=%.1f fbOnly=%@ sync=%@ tx=%@ timeout=%@ opaque=%@ edr=%@ fmt=%@ key=%@ unobstructed=%@",
                    config.id,
                    layerSnap.viewLayerIsMetalLayer ? "true" : "false",
                    layerSnap.layerChain.joined(separator: "->"),
                    layerSnap.maximumDrawableCount,
                    layerSnap.preferredFrameLatency,
                    layerSnap.framebufferOnly ? "true" : "false",
                    layerSnap.displaySyncEnabled ? "true" : "false",
                    layerSnap.presentsWithTransaction ? "true" : "false",
                    layerSnap.allowsNextDrawableTimeout ? "true" : "false",
                    layerSnap.isOpaque ? "true" : "false",
                    layerSnap.wantsExtendedDynamicRangeContent ? "true" : "false",
                    layerSnap.pixelFormat,
                    winSnap.windowIsKey ? "true" : "false",
                    winSnap.isUnobstructed ? "true" : "false"
                ))
                fflush(stdout)
                completion(metalLayer, bridge)
            }
        }
    }

    private func setDisplayLinkPaused(_ paused: Bool, config: ProbeConfiguration, bridge: ProbeDisplayLinkBridge) {
        if config.runLoopMode == .bgThread, let bg = activeBgLoop {
            bg.enqueue { _ in
                bridge.setPaused(paused)
            }
        } else {
            bridge.setPaused(paused)
        }
    }

    func writeOutputs(frames: [FrameRecord], inputs: [InputEventRecord], filePrefix: String) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: options.outputDir, withIntermediateDirectories: true)

        let framesPath = (options.outputDir as NSString).appendingPathComponent("\(filePrefix)-frames.csv")
        var frameLines = [FrameRecord.csvHeader]
        frameLines.reserveCapacity(frames.count + 1)
        for r in frames { frameLines.append(r.toCSVRow()) }
        let frameCSV = frameLines.joined(separator: "\n") + "\n"
        do {
            try frameCSV.write(toFile: framesPath, atomically: true, encoding: .utf8)
            print("[probe] wrote \(frames.count) frame rows -> \(framesPath)")
        } catch {
            print("[probe] ERROR writing \(framesPath): \(error)")
        }

        let inputsPath = (options.outputDir as NSString).appendingPathComponent("\(filePrefix)-inputs.csv")
        var inputLines = [InputEventRecord.csvHeader]
        inputLines.reserveCapacity(inputs.count + 1)
        for r in inputs { inputLines.append(r.toCSVRow()) }
        let inputCSV = inputLines.joined(separator: "\n") + "\n"
        do {
            try inputCSV.write(toFile: inputsPath, atomically: true, encoding: .utf8)
            print("[probe] wrote \(inputs.count) input rows -> \(inputsPath)")
        } catch {
            print("[probe] ERROR writing \(inputsPath): \(error)")
        }

        let envPath = (options.outputDir as NSString).appendingPathComponent("\(filePrefix)-environment.json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(envReport) {
            try? data.write(to: URL(fileURLWithPath: envPath), options: .atomic)
            print("[probe] wrote environment -> \(envPath)")
        }
        fflush(stdout)
    }

    func finishAll() {
        statusRefreshTimer?.cancel()
        statusRefreshTimer = nil
        for t in activeTimers { t.cancel() }
        activeTimers.removeAll()
        teardownActiveSurface {
            self.onFinished?()
        }
    }

    // MARK: - DisplayLink Suite

    private func runDisplayLinkSuite(
        configs: [ProbeConfiguration],
        continuousFrames: Int,
        idleSingleTrials: Int,
        idleBurstTrials: Int,
        randomInputSamples: Int,
        filePrefix: String
    ) {
        var allFrames: [FrameRecord] = []
        var allInputs: [InputEventRecord] = []

        func nextConfig(_ index: Int) {
            guard index < configs.count else {
                writeOutputs(frames: allFrames, inputs: allInputs, filePrefix: filePrefix)
                finishAll()
                return
            }
            let cfg = configs[index]
            setupSurface(for: cfg) { _, bridge in
                guard let bridge else { nextConfig(index + 1); return }
                self.runWarmup(config: cfg, bridge: bridge, frames: 20) {
                    self.runContinuous(config: cfg, bridge: bridge, frames: continuousFrames) {
                        self.runIdleSingle(config: cfg, bridge: bridge, trials: idleSingleTrials, pauseImmediatelyAfterSubmit: false) {
                            self.runIdleSingle(config: cfg, bridge: bridge, trials: idleSingleTrials, pauseImmediatelyAfterSubmit: true) {
                                self.runIdleBurst(config: cfg, bridge: bridge, trials: idleBurstTrials, burstFrames: 16) {
                                    self.runRandomInputContinuous(config: cfg, bridge: bridge, samples: randomInputSamples) {
                                        self.runRandomInputOnDemand(config: cfg, bridge: bridge, samples: randomInputSamples) {
                                            let batch = self.store.drainAndClassify()
                                            allFrames.append(contentsOf: batch.frames)
                                            allInputs.append(contentsOf: batch.inputs)
                                            print("[probe] completed config \(cfg.id): frames=\(batch.frames.count) inputs=\(batch.inputs.count)")
                                            fflush(stdout)
                                            nextConfig(index + 1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        nextConfig(0)
    }

    private func runWarmup(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        frames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let renderer = self.renderer
        bridge.setTickHandler { [weak self] _, _, _, drawable in
            let current = countLock.withLock { c -> Int in
                let cur = c
                c += 1
                return cur
            }
            if current >= frames {
                bridge.setPaused(true)
                return
            }
            _ = renderer.encodeAndSubmit(
                drawable: drawable,
                tokenID: UInt64(current + 1),
                frameIndex: current,
                onCompleted: { _, _, _, _ in },
                onPresented: { _, _ in }
            )
            if current + 1 >= frames {
                bridge.setPaused(true)
                DispatchQueue.main.async {
                    self?.scheduleAfter(0.20) {
                        bridge.setTickHandler(nil)
                        completion()
                    }
                }
            }
        }
        setDisplayLinkPaused(false, config: config, bridge: bridge)
    }

    private func runContinuous(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        frames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        // Pause >= 600 ms before continuous run so startup vs steady-state is clearly delineated.
        setDisplayLinkPaused(true, config: config, bridge: bridge)
        scheduleAfter(0.60) {
            let store = self.store
            let renderer = self.renderer
            let tUnpause = CACurrentMediaTime()
            let stateLock = OSAllocatedUnfairLock<Int>(initialState: 0)
            let baseToken = self.nextToken()
            let finLock = OSAllocatedUnfairLock<Bool>(initialState: false)

            let spID = self.signposter.makeSignpostID()
            let spState = self.signposter.beginInterval("Continuous", id: spID)

            bridge.setTickHandler { [weak self = self] cbS, targetTS, targetPresS, drawable in
                let frameIdx = stateLock.withLock { c -> Int in
                    let cur = c
                    c += 1
                    return cur
                }
                if frameIdx >= frames {
                    bridge.setPaused(true)
                    return
                }
                let isLast = (frameIdx + 1 >= frames)
                let tok = baseToken &+ UInt64(frameIdx)
                let wStatus = store.currentWindowStatus()
                let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
                let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
                let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

                guard let commitS = renderer.encodeAndSubmit(
                    drawable: drawable,
                    tokenID: tok,
                    frameIndex: frameIdx,
                    onCompleted: { cbT, gS, gE, st in
                        let idx = idxHolder.withLock { $0 }
                        if idx >= 0 {
                            store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                        } else {
                            pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                        }
                    },
                    onPresented: { cbT, pT in
                        let idx = idxHolder.withLock { $0 }
                        if idx >= 0 {
                            _ = store.markPresented(index: idx, cbTime: cbT, presentedTime: pT)
                        } else {
                            pendingPres.withLock { $0 = (cbT, pT) }
                        }
                    }
                ) else {
                    return
                }

                if isLast {
                    bridge.setPaused(true)
                }

                let rec = FrameRecord(
                    configID: config.id,
                    workload: .continuous,
                    layerMode: config.layerMode,
                    maxDrawables: config.maxDrawableCount,
                    preferredLatency: config.preferredFrameLatency,
                    submitMode: config.submitMode,
                    runLoopMode: config.runLoopMode,
                    trial: 0,
                    frameIndex: frameIdx,
                    attemptIndex: 0,
                    tokenID: tok,
                    isInputCarry: false,
                    pausedImmediatelyAfterSubmit: isLast,
                    eventTimeS: frameIdx == 0 ? tUnpause : nil,
                    callbackS: cbS,
                    afterAcquireS: cbS,
                    targetTimestampS: targetTS,
                    targetPresentationS: targetPresS,
                    commitS: commitS,
                    screenLockedAtSubmit: wStatus.screenLocked,
                    windowOccludedAtSubmit: wStatus.windowOccluded,
                    appActiveAtSubmit: wStatus.appActive,
                    keyWindowAtSubmit: wStatus.keyWindow
                )
                let assignedIdx = store.appendFrame(rec)
                idxHolder.withLock { $0 = assignedIdx }
                if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                    store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
                }
                if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                    _ = store.markPresented(index: assignedIdx, cbTime: p.0, presentedTime: p.1)
                }

                if isLast {
                    let shouldSignal = finLock.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldSignal {
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.signposter.endInterval("Continuous", spState)
                            bridge.setTickHandler(nil)
                            self.waitInFlightDrain {
                                completion()
                            }
                        }
                    }
                }
            }

            self.setDisplayLinkPaused(false, config: config, bridge: bridge)
        }
    }

    private func runIdleSingle(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        trials: Int,
        pauseImmediatelyAfterSubmit: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        let workload: WorkloadKind = pauseImmediatelyAfterSubmit ? .idleSinglePauseAfter : .idleSingleKeepAlive
        let maxAttempts = 8

        func runTrial(_ trial: Int) {
            guard trial < trials else {
                bridge.setTickHandler(nil)
                completion()
                return
            }
            setDisplayLinkPaused(true, config: config, bridge: bridge)
            scheduleAfter(0.58) {
                let store = self.store
                let renderer = self.renderer
                let tok = self.nextToken()
                let tUnpause = CACurrentMediaTime()
                let inputIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: workload, trial: trial, tokenID: tok, eventTimeS: tUnpause)
                )

                struct TrialState {
                    var pendingSubmit: Bool = true
                    var attempt: Int = 0
                    var finished: Bool = false
                }
                let tLock = OSAllocatedUnfairLock<TrialState>(initialState: TrialState())

                let spID = self.signposter.makeSignpostID()
                let spState = self.signposter.beginInterval("IdleSingle", id: spID)

                let concludeTrial: @Sendable (Bool) -> Void = { timedOut in
                    let shouldAdvance = tLock.withLock { s -> Bool in
                        if s.finished { return false }
                        s.finished = true
                        s.pendingSubmit = false
                        return true
                    }
                    guard shouldAdvance else { return }
                    if timedOut {
                        store.updateInput(index: inputIdx) { $0.timedOut = true }
                    }
                    DispatchQueue.main.async {
                        self.signposter.endInterval("IdleSingle", spState)
                        self.setDisplayLinkPaused(true, config: config, bridge: bridge)
                        bridge.setTickHandler(nil)
                        self.waitInFlightDrain(maxWaitS: 0.6) {
                            runTrial(trial + 1)
                        }
                    }
                }

                // Per-trial safety timeout (1.5s)
                self.scheduleAfter(1.5) {
                    concludeTrial(true)
                }

                bridge.setTickHandler { [weak self = self] cbS, targetTS, targetPresS, drawable in
                    let attemptOpt: Int? = tLock.withLock { s in
                        guard !s.finished, s.pendingSubmit else { return nil }
                        s.pendingSubmit = false
                        return s.attempt
                    }
                    guard let attempt = attemptOpt else { return }

                    let wStatus = store.currentWindowStatus()
                    let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
                    let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
                    let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

                    let handlePresented: @Sendable (Int, Double, Double) -> Void = { assignedIdx, cbT, pT in
                        _ = store.markPresented(index: assignedIdx, cbTime: cbT, presentedTime: pT)
                        if pT > 0.0 {
                            store.updateInput(index: inputIdx) { rec in
                                if rec.firstNonZeroPresentedS == nil {
                                    rec.firstNonZeroFrameIndex = attempt
                                    rec.firstNonZeroPresentedS = pT
                                    rec.firstNonZeroPresentedCbS = cbT
                                }
                            }
                            concludeTrial(false)
                        } else {
                            store.updateInput(index: inputIdx) { rec in
                                rec.droppedCarryingFrames += 1
                            }
                            let shouldRetry = tLock.withLock { s -> Bool in
                                guard !s.finished else { return false }
                                s.attempt += 1
                                if s.attempt < maxAttempts {
                                    s.pendingSubmit = true
                                    return true
                                }
                                return false
                            }
                            if shouldRetry {
                                if pauseImmediatelyAfterSubmit {
                                    DispatchQueue.main.async {
                                        guard let self else { return }
                                        self.setDisplayLinkPaused(false, config: config, bridge: bridge)
                                    }
                                }
                            } else {
                                concludeTrial(true)
                            }
                        }
                    }

                    guard let commitS = renderer.encodeAndSubmit(
                        drawable: drawable,
                        tokenID: tok,
                        frameIndex: attempt,
                        onCompleted: { cbT, gS, gE, st in
                            let idx = idxHolder.withLock { $0 }
                            if idx >= 0 {
                                store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                            } else {
                                pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                            }
                        },
                        onPresented: { cbT, pT in
                            let idx = idxHolder.withLock { $0 }
                            if idx >= 0 {
                                handlePresented(idx, cbT, pT)
                            } else {
                                pendingPres.withLock { $0 = (cbT, pT) }
                            }
                        }
                    ) else {
                        concludeTrial(true)
                        return
                    }

                    if pauseImmediatelyAfterSubmit {
                        bridge.setPaused(true)
                    }

                    if attempt == 0 {
                        store.updateInput(index: inputIdx) { rec in
                            rec.firstEncodedFrameIndex = 0
                            rec.firstEncodedCallbackS = cbS
                        }
                    }

                    let rec = FrameRecord(
                        configID: config.id,
                        workload: workload,
                        layerMode: config.layerMode,
                        maxDrawables: config.maxDrawableCount,
                        preferredLatency: config.preferredFrameLatency,
                        submitMode: config.submitMode,
                        runLoopMode: config.runLoopMode,
                        trial: trial,
                        frameIndex: attempt,
                        attemptIndex: attempt,
                        tokenID: tok,
                        isInputCarry: true,
                        pausedImmediatelyAfterSubmit: pauseImmediatelyAfterSubmit,
                        eventTimeS: tUnpause,
                        callbackS: cbS,
                        afterAcquireS: cbS,
                        targetTimestampS: targetTS,
                        targetPresentationS: targetPresS,
                        commitS: commitS,
                        screenLockedAtSubmit: wStatus.screenLocked,
                        windowOccludedAtSubmit: wStatus.windowOccluded,
                        appActiveAtSubmit: wStatus.appActive,
                        keyWindowAtSubmit: wStatus.keyWindow
                    )
                    let assignedIdx = store.appendFrame(rec)
                    idxHolder.withLock { $0 = assignedIdx }
                    if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                        store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
                    }
                    if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                        handlePresented(assignedIdx, p.0, p.1)
                    }
                }

                self.setDisplayLinkPaused(false, config: config, bridge: bridge)
            }
        }
        runTrial(0)
    }

    private func runIdleBurst(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        trials: Int,
        burstFrames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        func runTrial(_ trial: Int) {
            guard trial < trials else {
                bridge.setTickHandler(nil)
                completion()
                return
            }
            setDisplayLinkPaused(true, config: config, bridge: bridge)
            scheduleAfter(0.58) {
                let store = self.store
                let renderer = self.renderer
                let tok = self.nextToken()
                let tUnpause = CACurrentMediaTime()
                let inputIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .idleBurst, trial: trial, tokenID: tok, eventTimeS: tUnpause)
                )

                let counterLock = OSAllocatedUnfairLock<Int>(initialState: 0)
                let doneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
                let spID = self.signposter.makeSignpostID()
                let spState = self.signposter.beginInterval("IdleBurst", id: spID)

                bridge.setTickHandler { [weak self = self] cbS, targetTS, targetPresS, drawable in
                    let frameIdx = counterLock.withLock { c -> Int in
                        let cur = c
                        c += 1
                        return cur
                    }
                    if frameIdx >= burstFrames {
                        bridge.setPaused(true)
                        return
                    }
                    let isLast = (frameIdx + 1 >= burstFrames)
                    let wStatus = store.currentWindowStatus()
                    let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
                    let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
                    let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

                    let handlePresented: @Sendable (Int, Double, Double) -> Void = { assignedIdx, cbT, pT in
                        _ = store.markPresented(index: assignedIdx, cbTime: cbT, presentedTime: pT)
                        store.updateInput(index: inputIdx) { rec in
                            if pT > 0.0 {
                                if rec.firstNonZeroPresentedS == nil || pT < rec.firstNonZeroPresentedS! {
                                    rec.firstNonZeroFrameIndex = frameIdx
                                    rec.firstNonZeroPresentedS = pT
                                    rec.firstNonZeroPresentedCbS = cbT
                                }
                            } else if rec.firstNonZeroPresentedS == nil {
                                rec.droppedCarryingFrames += 1
                            }
                        }
                    }

                    guard let commitS = renderer.encodeAndSubmit(
                        drawable: drawable,
                        tokenID: tok,
                        frameIndex: frameIdx,
                        onCompleted: { cbT, gS, gE, st in
                            let idx = idxHolder.withLock { $0 }
                            if idx >= 0 {
                                store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                            } else {
                                pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                            }
                        },
                        onPresented: { cbT, pT in
                            let idx = idxHolder.withLock { $0 }
                            if idx >= 0 {
                                handlePresented(idx, cbT, pT)
                            } else {
                                pendingPres.withLock { $0 = (cbT, pT) }
                            }
                        }
                    ) else { return }

                    if isLast {
                        bridge.setPaused(true)
                    }
                    if frameIdx == 0 {
                        store.updateInput(index: inputIdx) { rec in
                            rec.firstEncodedFrameIndex = 0
                            rec.firstEncodedCallbackS = cbS
                        }
                    }

                    let rec = FrameRecord(
                        configID: config.id,
                        workload: .idleBurst,
                        layerMode: config.layerMode,
                        maxDrawables: config.maxDrawableCount,
                        preferredLatency: config.preferredFrameLatency,
                        submitMode: config.submitMode,
                        runLoopMode: config.runLoopMode,
                        trial: trial,
                        frameIndex: frameIdx,
                        attemptIndex: frameIdx,
                        tokenID: tok,
                        isInputCarry: true,
                        pausedImmediatelyAfterSubmit: isLast,
                        eventTimeS: tUnpause,
                        callbackS: cbS,
                        afterAcquireS: cbS,
                        targetTimestampS: targetTS,
                        targetPresentationS: targetPresS,
                        commitS: commitS,
                        screenLockedAtSubmit: wStatus.screenLocked,
                        windowOccludedAtSubmit: wStatus.windowOccluded,
                        appActiveAtSubmit: wStatus.appActive,
                        keyWindowAtSubmit: wStatus.keyWindow
                    )
                    let assignedIdx = store.appendFrame(rec)
                    idxHolder.withLock { $0 = assignedIdx }
                    if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                        store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
                    }
                    if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                        handlePresented(assignedIdx, p.0, p.1)
                    }

                    if isLast {
                        let shouldSignal = doneLock.withLock { d -> Bool in
                            if d { return false }
                            d = true
                            return true
                        }
                        if shouldSignal {
                            DispatchQueue.main.async {
                                guard let self else { return }
                                self.signposter.endInterval("IdleBurst", spState)
                                bridge.setTickHandler(nil)
                                self.waitInFlightDrain {
                                    store.updateInput(index: inputIdx) { rec in
                                        if rec.firstNonZeroPresentedS == nil {
                                            rec.timedOut = true
                                        }
                                    }
                                    runTrial(trial + 1)
                                }
                            }
                        }
                    }
                }

                self.setDisplayLinkPaused(false, config: config, bridge: bridge)
            }
        }
        runTrial(0)
    }

    private func runRandomInputContinuous(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        samples: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer
        let T = self.measuredPeriodS

        struct SharedState {
            var frameIndex: Int = 0
            var currentTokenID: UInt64 = 0
            var currentTokenEventTimeS: Double? = nil
            var tokenFirstCarryPending: Bool = false
            var openInputs: [(tokenID: UInt64, inputIdx: Int)] = []
            var stopAfterFrameIndex: Int? = nil
            var stopped: Bool = false
        }
        let sLock = OSAllocatedUnfairLock<SharedState>(initialState: SharedState())
        let spID = self.signposter.makeSignpostID()
        let spState = self.signposter.beginInterval("RandomInputContinuous", id: spID)

        bridge.setTickHandler { [weak self] cbS, targetTS, targetPresS, drawable in
            let snap: (frameIdx: Int, tok: UInt64, isCarry: Bool, evTime: Double?, isLast: Bool, openCheck: [(UInt64, Int)])? = sLock.withLock { s in
                if s.stopped { return nil }
                let idx = s.frameIndex
                s.frameIndex += 1
                let isLast = s.stopAfterFrameIndex.map { idx >= $0 } ?? false
                if isLast { s.stopped = true }
                let carry = s.tokenFirstCarryPending
                let ev = carry ? s.currentTokenEventTimeS : nil
                let tok = s.currentTokenID
                s.tokenFirstCarryPending = false
                return (idx, tok, carry, ev, isLast, s.openInputs)
            }
            guard let snap else {
                bridge.setPaused(true)
                return
            }

            if snap.isCarry {
                for (tokID, inIdx) in snap.openCheck where tokID <= snap.tok {
                    store.updateInput(index: inIdx) { rec in
                        if rec.firstEncodedFrameIndex == nil {
                            rec.firstEncodedFrameIndex = snap.frameIdx
                            rec.firstEncodedCallbackS = cbS
                        }
                    }
                }
            }

            let wStatus = store.currentWindowStatus()
            let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
            let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
            let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

            let handlePresented: @Sendable (Int, Double, Double) -> Void = { assignedIdx, cbT, pT in
                _ = store.markPresented(index: assignedIdx, cbTime: cbT, presentedTime: pT)
                let activeOpen: [(UInt64, Int)] = sLock.withLock { s in
                    if pT > 0.0 {
                        let matched = s.openInputs.filter { $0.tokenID <= snap.tok }
                        s.openInputs.removeAll { $0.tokenID <= snap.tok }
                        return matched
                    } else {
                        return s.openInputs.filter { $0.tokenID == snap.tok }
                    }
                }
                for (_, inIdx) in activeOpen {
                    store.updateInput(index: inIdx) { rec in
                        if pT > 0.0 {
                            if rec.firstNonZeroPresentedS == nil || pT < rec.firstNonZeroPresentedS! {
                                rec.firstNonZeroFrameIndex = snap.frameIdx
                                rec.firstNonZeroPresentedS = pT
                                rec.firstNonZeroPresentedCbS = cbT
                            }
                        } else {
                            rec.droppedCarryingFrames += 1
                        }
                    }
                }
            }

            guard let commitS = renderer.encodeAndSubmit(
                drawable: drawable,
                tokenID: snap.tok,
                frameIndex: snap.frameIdx,
                onCompleted: { cbT, gS, gE, st in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                    } else {
                        pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                    }
                },
                onPresented: { cbT, pT in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        handlePresented(idx, cbT, pT)
                    } else {
                        pendingPres.withLock { $0 = (cbT, pT) }
                    }
                }
            ) else { return }

            if snap.isLast {
                bridge.setPaused(true)
            }

            let rec = FrameRecord(
                configID: config.id,
                workload: .randomInputContinuous,
                layerMode: config.layerMode,
                maxDrawables: config.maxDrawableCount,
                preferredLatency: config.preferredFrameLatency,
                submitMode: config.submitMode,
                runLoopMode: config.runLoopMode,
                trial: 0,
                frameIndex: snap.frameIdx,
                attemptIndex: 0,
                tokenID: snap.tok,
                isInputCarry: snap.isCarry,
                pausedImmediatelyAfterSubmit: snap.isLast,
                eventTimeS: snap.evTime,
                callbackS: cbS,
                afterAcquireS: cbS,
                targetTimestampS: targetTS,
                targetPresentationS: targetPresS,
                commitS: commitS,
                screenLockedAtSubmit: wStatus.screenLocked,
                windowOccludedAtSubmit: wStatus.windowOccluded,
                appActiveAtSubmit: wStatus.appActive,
                keyWindowAtSubmit: wStatus.keyWindow
            )
            let assignedIdx = store.appendFrame(rec)
            idxHolder.withLock { $0 = assignedIdx }
            if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
            }
            if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                handlePresented(assignedIdx, p.0, p.1)
            }

            if snap.isLast {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.signposter.endInterval("RandomInputContinuous", spState)
                    bridge.setTickHandler(nil)
                    self.waitInFlightDrain {
                        let remaining = sLock.withLock { $0.openInputs }
                        for (_, inIdx) in remaining {
                            store.updateInput(index: inIdx) { rec in
                                if rec.firstNonZeroPresentedS == nil { rec.timedOut = true }
                            }
                        }
                        completion()
                    }
                }
            }
        }

        setDisplayLinkPaused(false, config: config, bridge: bridge)

        // Wait 0.25s (~15 frames) for continuous steady state before injecting random-phase inputs.
        func injectSample(_ idx: Int) {
            guard idx < samples else {
                // Keep running 15 more frames (~250ms) so final tokens present cleanly without pause-boundary effects.
                sLock.withLock { s in
                    s.stopAfterFrameIndex = s.frameIndex + 15
                }
                return
            }
            // Exact 2T width > 1.1T ensures mathematically uniform phase modulo T and no two inputs share a frame.
            let minGap = max(1.15 * T, 0.019)
            let delay = Double.random(in: minGap...(minGap + 2.0 * T))
            scheduleAfter(delay) {
                let tok = self.nextToken()
                let tInput = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .randomInputContinuous, trial: idx, tokenID: tok, eventTimeS: tInput)
                )
                sLock.withLock { s in
                    s.currentTokenID = tok
                    s.currentTokenEventTimeS = tInput
                    s.tokenFirstCarryPending = true
                    s.openInputs.append((tok, inIdx))
                }
                injectSample(idx + 1)
            }
        }
        scheduleAfter(0.25) {
            injectSample(0)
        }
    }

    private func runRandomInputOnDemand(
        config: ProbeConfiguration,
        bridge: ProbeDisplayLinkBridge,
        samples: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer
        let T = self.measuredPeriodS
        let maxAttempts = 8

        struct ActiveSample {
            var trial: Int
            var tokenID: UInt64
            var eventTimeS: Double
            var inputIdx: Int
            var attempt: Int
            var pendingSubmit: Bool
            var finished: Bool
        }
        let stateLock = OSAllocatedUnfairLock<ActiveSample?>(initialState: nil)
        let frameCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let spID = self.signposter.makeSignpostID()
        let spState = self.signposter.beginInterval("RandomInputOnDemand", id: spID)

        var advanceSampleRef: (@MainActor (Int) -> Void)?

        bridge.setTickHandler { cbS, targetTS, targetPresS, drawable in
            let work: (trial: Int, tok: UInt64, evTime: Double, inputIdx: Int, attempt: Int)? = stateLock.withLock { box in
                guard var cur = box, !cur.finished, cur.pendingSubmit else { return nil }
                cur.pendingSubmit = false
                box = cur
                return (cur.trial, cur.tokenID, cur.eventTimeS, cur.inputIdx, cur.attempt)
            }
            guard let work else {
                // Active window with no pending work: ZERO GPU commits (mirrors contract §5.2.1).
                return
            }

            let fIdx = frameCounter.withLock { c -> Int in
                let cur = c
                c += 1
                return cur
            }
            let wStatus = store.currentWindowStatus()
            let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
            let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
            let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

            let handlePresented: @Sendable (Int, Double, Double) -> Void = { assignedIdx, cbT, pT in
                _ = store.markPresented(index: assignedIdx, cbTime: cbT, presentedTime: pT)
                if pT > 0.0 {
                    store.updateInput(index: work.inputIdx) { rec in
                        if rec.firstNonZeroPresentedS == nil {
                            rec.firstNonZeroFrameIndex = fIdx
                            rec.firstNonZeroPresentedS = pT
                            rec.firstNonZeroPresentedCbS = cbT
                        }
                    }
                    let shouldAdvance = stateLock.withLock { box -> Bool in
                        guard var cur = box, cur.tokenID == work.tok, !cur.finished else { return false }
                        cur.finished = true
                        box = cur
                        return true
                    }
                    if shouldAdvance {
                        DispatchQueue.main.async {
                            advanceSampleRef?(work.trial + 1)
                        }
                    }
                } else {
                    store.updateInput(index: work.inputIdx) { rec in
                        rec.droppedCarryingFrames += 1
                    }
                    let exhausted = stateLock.withLock { box -> Bool in
                        guard var cur = box, cur.tokenID == work.tok, !cur.finished else { return false }
                        cur.attempt += 1
                        if cur.attempt < maxAttempts {
                            cur.pendingSubmit = true
                            box = cur
                            return false
                        } else {
                            cur.finished = true
                            box = cur
                            return true
                        }
                    }
                    if exhausted {
                        store.updateInput(index: work.inputIdx) { $0.timedOut = true }
                        DispatchQueue.main.async {
                            advanceSampleRef?(work.trial + 1)
                        }
                    }
                }
            }

            guard let commitS = renderer.encodeAndSubmit(
                drawable: drawable,
                tokenID: work.tok,
                frameIndex: fIdx,
                onCompleted: { cbT, gS, gE, st in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                    } else {
                        pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                    }
                },
                onPresented: { cbT, pT in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        handlePresented(idx, cbT, pT)
                    } else {
                        pendingPres.withLock { $0 = (cbT, pT) }
                    }
                }
            ) else { return }

            if work.attempt == 0 {
                store.updateInput(index: work.inputIdx) { rec in
                    rec.firstEncodedFrameIndex = fIdx
                    rec.firstEncodedCallbackS = cbS
                }
            }

            let rec = FrameRecord(
                configID: config.id,
                workload: .randomInputOnDemand,
                layerMode: config.layerMode,
                maxDrawables: config.maxDrawableCount,
                preferredLatency: config.preferredFrameLatency,
                submitMode: config.submitMode,
                runLoopMode: config.runLoopMode,
                trial: work.trial,
                frameIndex: fIdx,
                attemptIndex: work.attempt,
                tokenID: work.tok,
                isInputCarry: true,
                pausedImmediatelyAfterSubmit: false,
                eventTimeS: work.evTime,
                callbackS: cbS,
                afterAcquireS: cbS,
                targetTimestampS: targetTS,
                targetPresentationS: targetPresS,
                commitS: commitS,
                screenLockedAtSubmit: wStatus.screenLocked,
                windowOccludedAtSubmit: wStatus.windowOccluded,
                appActiveAtSubmit: wStatus.appActive,
                keyWindowAtSubmit: wStatus.keyWindow
            )
            let assignedIdx = store.appendFrame(rec)
            idxHolder.withLock { $0 = assignedIdx }
            if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
            }
            if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                handlePresented(assignedIdx, p.0, p.1)
            }
        }

        // Keep link running continuously (active window) throughout the on-demand input test.
        setDisplayLinkPaused(false, config: config, bridge: bridge)

        let advanceSample: @MainActor (Int) -> Void = { sampleIdx in
            guard sampleIdx < samples else {
                self.signposter.endInterval("RandomInputOnDemand", spState)
                self.setDisplayLinkPaused(true, config: config, bridge: bridge)
                bridge.setTickHandler(nil)
                self.waitInFlightDrain {
                    completion()
                }
                return
            }
            // Exact 2T uniform jitter so arrival phase mod T is strictly uniform on [0, T).
            let jitter = Double.random(in: 0.002...(0.002 + 2.0 * T))
            self.scheduleAfter(jitter) {
                let tok = self.nextToken()
                let tInput = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .randomInputOnDemand, trial: sampleIdx, tokenID: tok, eventTimeS: tInput)
                )
                stateLock.withLock { box in
                    box = ActiveSample(
                        trial: sampleIdx,
                        tokenID: tok,
                        eventTimeS: tInput,
                        inputIdx: inIdx,
                        attempt: 0,
                        pendingSubmit: true,
                        finished: false
                    )
                }
                // Per-sample safety timeout (1.5s)
                self.scheduleAfter(1.5) {
                    let timedOut = stateLock.withLock { box -> Bool in
                        guard var cur = box, cur.tokenID == tok, !cur.finished else { return false }
                        cur.finished = true
                        cur.pendingSubmit = false
                        box = cur
                        return true
                    }
                    if timedOut {
                        store.updateInput(index: inIdx) { $0.timedOut = true }
                        advanceSampleRef?(sampleIdx + 1)
                    }
                }
            }
        }
        advanceSampleRef = advanceSample

        // Give link 120ms to be actively running before first sample.
        scheduleAfter(0.12) {
            advanceSample(0)
        }
    }

    // MARK: - On-Demand nextDrawable() + CADisplayLink Cadence Suite (§5.2.1 取缓冲方式改定)

    private enum DirectSubmitAttemptOutcome {
        case submitted(Int)
        case budgetFull
        case nilDrawable
        case encodeFailed
    }

    private nonisolated static func submitDirectOnRenderThread(
        store: ProbeDataStore,
        renderer: ProbeMetalRenderer,
        config: ProbeConfiguration,
        workload: WorkloadKind,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        trial: Int,
        frameIndex: Int,
        attemptIndex: Int,
        tokenID: UInt64,
        isInputCarry: Bool,
        pausedAfterSubmit: Bool,
        eventTimeS: Double?,
        callbackS: Double,
        targetTimestampS: Double?,
        onPresentedCallback: @escaping @Sendable (_ assignedIdx: Int, _ cbTime: Double, _ presentedTime: Double) -> Void
    ) -> DirectSubmitAttemptOutcome {
        guard let slotID = budget.tryReserve() else {
            return .budgetFull
        }
        return autoreleasepool {
            guard let drawable = layerBox.layer.nextDrawable() else {
                let nowS = CACurrentMediaTime()
                let wStatus = store.currentWindowStatus()
                let rec = FrameRecord(
                    configID: config.id,
                    workload: workload,
                    layerMode: config.layerMode,
                    maxDrawables: config.maxDrawableCount,
                    preferredLatency: 0,
                    submitMode: .directNextDrawable,
                    runLoopMode: config.runLoopMode,
                    trial: trial,
                    frameIndex: frameIndex,
                    attemptIndex: attemptIndex,
                    tokenID: tokenID,
                    isInputCarry: isInputCarry,
                    pausedImmediatelyAfterSubmit: pausedAfterSubmit,
                    eventTimeS: eventTimeS,
                    callbackS: callbackS,
                    afterAcquireS: nowS,
                    targetTimestampS: targetTimestampS,
                    targetPresentationS: nil,
                    commitS: nowS,
                    screenLockedAtSubmit: wStatus.screenLocked,
                    windowOccludedAtSubmit: wStatus.windowOccluded,
                    appActiveAtSubmit: wStatus.appActive,
                    keyWindowAtSubmit: wStatus.keyWindow
                )
                let idx = store.appendFrame(rec)
                store.markCompleted(index: idx, cbTime: nowS, gpuStart: 0, gpuEnd: 0, status: "nil_drawable")
                _ = store.markPresented(index: idx, cbTime: nowS, presentedTime: 0.0)
                budget.releaseImmediately(slotID)
                onPresentedCallback(idx, nowS, 0.0)
                return .nilDrawable
            }

            let afterAcquireS = CACurrentMediaTime()
            let wStatus = store.currentWindowStatus()
            let idxHolder = OSAllocatedUnfairLock<Int>(initialState: -1)
            let pendingComp = OSAllocatedUnfairLock<(Double, Double, Double, String)?>(initialState: nil)
            let pendingPres = OSAllocatedUnfairLock<(Double, Double)?>(initialState: nil)

            guard let commitS = renderer.encodeAndSubmit(
                drawable: drawable,
                tokenID: tokenID,
                frameIndex: frameIndex,
                onCompleted: { cbT, gS, gE, st in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        store.markCompleted(index: idx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                    } else {
                        pendingComp.withLock { $0 = (cbT, gS, gE, st) }
                    }
                    budget.markCompleted(slotID, succeeded: st != "error")
                },
                onPresented: { cbT, pT in
                    let idx = idxHolder.withLock { $0 }
                    if idx >= 0 {
                        _ = store.markPresented(index: idx, cbTime: cbT, presentedTime: pT)
                        budget.markPresented(slotID)
                        onPresentedCallback(idx, cbT, pT)
                    } else {
                        pendingPres.withLock { $0 = (cbT, pT) }
                    }
                }
            ) else {
                budget.releaseImmediately(slotID)
                onPresentedCallback(-1, CACurrentMediaTime(), 0.0)
                return .encodeFailed
            }

            let rec = FrameRecord(
                configID: config.id,
                workload: workload,
                layerMode: config.layerMode,
                maxDrawables: config.maxDrawableCount,
                preferredLatency: 0,
                submitMode: .directNextDrawable,
                runLoopMode: config.runLoopMode,
                trial: trial,
                frameIndex: frameIndex,
                attemptIndex: attemptIndex,
                tokenID: tokenID,
                isInputCarry: isInputCarry,
                pausedImmediatelyAfterSubmit: pausedAfterSubmit,
                eventTimeS: eventTimeS,
                callbackS: callbackS,
                afterAcquireS: afterAcquireS,
                targetTimestampS: targetTimestampS,
                targetPresentationS: nil,
                commitS: commitS,
                screenLockedAtSubmit: wStatus.screenLocked,
                windowOccludedAtSubmit: wStatus.windowOccluded,
                appActiveAtSubmit: wStatus.appActive,
                keyWindowAtSubmit: wStatus.keyWindow
            )
            let assignedIdx = store.appendFrame(rec)
            idxHolder.withLock { $0 = assignedIdx }
            if let c = pendingComp.withLock({ let v = $0; $0 = nil; return v }) {
                store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
            }
            if let p = pendingPres.withLock({ let v = $0; $0 = nil; return v }) {
                _ = store.markPresented(index: assignedIdx, cbTime: p.0, presentedTime: p.1)
                budget.markPresented(slotID)
                onPresentedCallback(assignedIdx, p.0, p.1)
            }
            return .submitted(assignedIdx)
        }
    }

    private func runDirectNextDrawableSuite(
        configs: [ProbeConfiguration],
        continuousFrames: Int,
        idleSingleTrials: Int,
        idleBurstTrials: Int,
        randomInputSamples: Int,
        randomInputContinuousSamples: Int,
        filePrefix: String
    ) {
        var allFrames: [FrameRecord] = []
        var allInputs: [InputEventRecord] = []

        func nextConfig(_ index: Int) {
            guard index < configs.count else {
                writeOutputs(frames: allFrames, inputs: allInputs, filePrefix: filePrefix)
                finishAll()
                return
            }
            let cfg = configs[index]
            setupSurface(for: cfg) { metalLayer, _ in
                guard let bgLoop = self.activeBgLoop, let cadl = self.activeCADisplayLink else {
                    nextConfig(index + 1)
                    return
                }
                let layerBox = UncheckedMetalLayerBox(metalLayer)
                let budget = DirectDrawableBudget(maxDrawables: cfg.maxDrawableCount)

                self.runDirectWarmup(bgLoop: bgLoop, cadl: cadl, layerBox: layerBox, budget: budget, frames: 15) {
                    self.runDirectContinuous(
                        config: cfg,
                        bgLoop: bgLoop,
                        cadl: cadl,
                        layerBox: layerBox,
                        budget: budget,
                        frames: continuousFrames
                    ) {
                        self.runDirectIdleSingle(
                            config: cfg,
                            bgLoop: bgLoop,
                            layerBox: layerBox,
                            budget: budget,
                            trials: idleSingleTrials
                        ) {
                            self.runDirectIdleBurst(
                                config: cfg,
                                bgLoop: bgLoop,
                                cadl: cadl,
                                layerBox: layerBox,
                                budget: budget,
                                trials: idleBurstTrials,
                                burstFrames: 16
                            ) {
                                self.runDirectRandomInput(
                                    config: cfg,
                                    bgLoop: bgLoop,
                                    layerBox: layerBox,
                                    budget: budget,
                                    samples: randomInputSamples
                                ) {
                                    self.runDirectRandomInputContinuous(
                                        config: cfg,
                                        bgLoop: bgLoop,
                                        cadl: cadl,
                                        layerBox: layerBox,
                                        budget: budget,
                                        samples: randomInputContinuousSamples
                                    ) {
                                        let batch = self.store.drainAndClassify()
                                        allFrames.append(contentsOf: batch.frames)
                                        allInputs.append(contentsOf: batch.inputs)
                                        print("[probe] completed direct config \(cfg.id): frames=\(batch.frames.count) inputs=\(batch.inputs.count)")
                                        fflush(stdout)
                                        nextConfig(index + 1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        nextConfig(0)
    }

    private func runDirectWarmup(
        bgLoop: ProbeBackgroundRunLoop,
        cadl: ProbeCADisplayLinkBridge,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        frames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        let renderer = self.renderer
        cadl.setTickHandler { [weak self = self] _, _, _ in
            let current = countLock.withLock { c -> Int in
                if c >= frames { return c }
                let cur = c
                c += 1
                return cur
            }
            if current >= frames {
                cadl.setPaused(true)
                return
            }
            guard let slotID = budget.tryReserve() else { return }
            autoreleasepool {
                guard let drawable = layerBox.layer.nextDrawable() else {
                    budget.releaseImmediately(slotID)
                    return
                }
                let ok = renderer.encodeAndSubmit(
                    drawable: drawable,
                    tokenID: UInt64(current + 1),
                    frameIndex: current,
                    onCompleted: { _, _, _, st in budget.markCompleted(slotID, succeeded: st != "error") },
                    onPresented: { _, _ in budget.markPresented(slotID) }
                ) != nil
                if !ok { budget.releaseImmediately(slotID) }
            }
            if current + 1 >= frames {
                cadl.setPaused(true)
                DispatchQueue.main.async {
                    self?.scheduleAfter(0.20) {
                        cadl.setTickHandler(nil)
                        completion()
                    }
                }
            }
        }
        bgLoop.enqueue { _ in cadl.setPaused(false) }
    }

    private func runDirectContinuous(
        config: ProbeConfiguration,
        bgLoop: ProbeBackgroundRunLoop,
        cadl: ProbeCADisplayLinkBridge,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        frames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        bgLoop.enqueue { _ in cadl.setPaused(true) }
        scheduleAfter(0.60) {
            let store = self.store
            let renderer = self.renderer
            let tUnpause = CACurrentMediaTime()
            let baseToken = self.nextToken()
            let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)
            let doneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let spID = self.signposter.makeSignpostID()
            let spState = self.signposter.beginInterval("DirectContinuous", id: spID)

            cadl.setTickHandler { [weak self = self] cbS, _, targetTS in
                let frameIdxOpt: Int? = countLock.withLock { c in
                    guard c < frames else { return nil }
                    return c
                }
                guard let frameIdx = frameIdxOpt else {
                    cadl.setPaused(true)
                    return
                }
                let isLast = (frameIdx + 1 >= frames)
                let tok = baseToken &+ UInt64(frameIdx)
                let outcome = Self.submitDirectOnRenderThread(
                    store: store,
                    renderer: renderer,
                    config: config,
                    workload: .directContinuous,
                    layerBox: layerBox,
                    budget: budget,
                    trial: 0,
                    frameIndex: frameIdx,
                    attemptIndex: 0,
                    tokenID: tok,
                    isInputCarry: false,
                    pausedAfterSubmit: isLast,
                    eventTimeS: frameIdx == 0 ? tUnpause : nil,
                    callbackS: cbS,
                    targetTimestampS: targetTS,
                    onPresentedCallback: { _, _, _ in }
                )
                switch outcome {
                case .budgetFull:
                    // Layer in-flight == maxDrawableCount; skip without blocking and try next cadence tick.
                    return
                case .submitted, .nilDrawable, .encodeFailed:
                    countLock.withLock { $0 += 1 }
                }

                if isLast {
                    cadl.setPaused(true)
                    let shouldSignal = doneLock.withLock { d -> Bool in
                        if d { return false }
                        d = true
                        return true
                    }
                    if shouldSignal {
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.signposter.endInterval("DirectContinuous", spState)
                            cadl.setTickHandler(nil)
                            self.waitInFlightDrain { completion() }
                        }
                    }
                }
            }
            bgLoop.enqueue { _ in cadl.setPaused(false) }
        }
    }

    private func runDirectIdleSingle(
        config: ProbeConfiguration,
        bgLoop: ProbeBackgroundRunLoop,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        trials: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer

        func runTrial(_ trial: Int) {
            guard trial < trials else {
                budget.setOnSlotFreed(nil)
                completion()
                return
            }
            scheduleAfter(0.58) {
                let tok = self.nextToken()
                let tEvent = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .directIdleSingle, trial: trial, tokenID: tok, eventTimeS: tEvent)
                )
                let doneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
                let spID = self.signposter.makeSignpostID()
                let spState = self.signposter.beginInterval("DirectIdleSingle", id: spID)

                let finish: @Sendable (Bool) -> Void = { timedOut in
                    let ok = doneLock.withLock { d -> Bool in
                        if d { return false }
                        d = true
                        return true
                    }
                    guard ok else { return }
                    if timedOut { store.updateInput(index: inIdx) { $0.timedOut = true } }
                    DispatchQueue.main.async {
                        self.signposter.endInterval("DirectIdleSingle", spState)
                        self.waitInFlightDrain(maxWaitS: 0.5) {
                            runTrial(trial + 1)
                        }
                    }
                }

                self.scheduleAfter(1.5) { finish(true) }

                let attemptOnRenderThread: @Sendable (Int) -> Void = { attempt in
                    bgLoop.enqueue { _ in
                        let cbS = CACurrentMediaTime()
                        if attempt == 0 {
                            store.updateInput(index: inIdx) { rec in
                                rec.firstEncodedFrameIndex = 0
                                rec.firstEncodedCallbackS = cbS
                            }
                        }
                        let outcome = Self.submitDirectOnRenderThread(
                            store: store,
                            renderer: renderer,
                            config: config,
                            workload: .directIdleSingle,
                            layerBox: layerBox,
                            budget: budget,
                            trial: trial,
                            frameIndex: attempt,
                            attemptIndex: attempt,
                            tokenID: tok,
                            isInputCarry: true,
                            pausedAfterSubmit: false,
                            eventTimeS: tEvent,
                            callbackS: cbS,
                            targetTimestampS: nil
                        ) { _, cbT, pT in
                            if pT > 0.0 {
                                store.updateInput(index: inIdx) { rec in
                                    if rec.firstNonZeroPresentedS == nil {
                                        rec.firstNonZeroFrameIndex = attempt
                                        rec.firstNonZeroPresentedS = pT
                                        rec.firstNonZeroPresentedCbS = cbT
                                    }
                                }
                                finish(false)
                            } else {
                                store.updateInput(index: inIdx) { $0.droppedCarryingFrames += 1 }
                                if attempt + 1 < 6 {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4)) {
                                        bgLoop.enqueue { _ in
                                            let retryCb = CACurrentMediaTime()
                                            _ = Self.submitDirectOnRenderThread(
                                                store: store, renderer: renderer, config: config,
                                                workload: .directIdleSingle, layerBox: layerBox, budget: budget,
                                                trial: trial, frameIndex: attempt + 1, attemptIndex: attempt + 1,
                                                tokenID: tok, isInputCarry: true, pausedAfterSubmit: false,
                                                eventTimeS: tEvent, callbackS: retryCb, targetTimestampS: nil
                                            ) { _, rCb, rPt in
                                                if rPt > 0.0 {
                                                    store.updateInput(index: inIdx) { rec in
                                                        if rec.firstNonZeroPresentedS == nil {
                                                            rec.firstNonZeroFrameIndex = attempt + 1
                                                            rec.firstNonZeroPresentedS = rPt
                                                            rec.firstNonZeroPresentedCbS = rCb
                                                        }
                                                    }
                                                    finish(false)
                                                } else {
                                                    finish(true)
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    finish(true)
                                }
                            }
                        }
                        if case .budgetFull = outcome {
                            finish(true)
                        }
                    }
                }
                attemptOnRenderThread(0)
            }
        }
        runTrial(0)
    }

    private func runDirectIdleBurst(
        config: ProbeConfiguration,
        bgLoop: ProbeBackgroundRunLoop,
        cadl: ProbeCADisplayLinkBridge,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        trials: Int,
        burstFrames: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer

        func runTrial(_ trial: Int) {
            guard trial < trials else {
                cadl.setTickHandler(nil)
                completion()
                return
            }
            bgLoop.enqueue { _ in cadl.setPaused(true) }
            scheduleAfter(0.58) {
                let tok = self.nextToken()
                let tEvent = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .directIdleBurst, trial: trial, tokenID: tok, eventTimeS: tEvent)
                )
                let stepLock = OSAllocatedUnfairLock<Int>(initialState: 0)
                let doneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
                let spID = self.signposter.makeSignpostID()
                let spState = self.signposter.beginInterval("DirectIdleBurst", id: spID)

                let submitStepOnRenderThread: @Sendable (_ cbS: Double, _ targetTS: Double?) -> Void = { cbS, targetTS in
                    let stepOpt: Int? = stepLock.withLock { s in
                        guard s < burstFrames else { return nil }
                        return s
                    }
                    guard let step = stepOpt else {
                        cadl.setPaused(true)
                        return
                    }
                    let isLast = (step + 1 >= burstFrames)
                    if step == 0 {
                        store.updateInput(index: inIdx) { rec in
                            rec.firstEncodedFrameIndex = 0
                            rec.firstEncodedCallbackS = cbS
                        }
                    }
                    let outcome = Self.submitDirectOnRenderThread(
                        store: store,
                        renderer: renderer,
                        config: config,
                        workload: .directIdleBurst,
                        layerBox: layerBox,
                        budget: budget,
                        trial: trial,
                        frameIndex: step,
                        attemptIndex: step,
                        tokenID: tok,
                        isInputCarry: true,
                        pausedAfterSubmit: isLast,
                        eventTimeS: tEvent,
                        callbackS: cbS,
                        targetTimestampS: targetTS
                    ) { _, cbT, pT in
                        store.updateInput(index: inIdx) { rec in
                            if pT > 0.0 {
                                if rec.firstNonZeroPresentedS == nil || pT < rec.firstNonZeroPresentedS! {
                                    rec.firstNonZeroFrameIndex = step
                                    rec.firstNonZeroPresentedS = pT
                                    rec.firstNonZeroPresentedCbS = cbT
                                }
                            } else if rec.firstNonZeroPresentedS == nil {
                                rec.droppedCarryingFrames += 1
                            }
                        }
                    }
                    if case .budgetFull = outcome {
                        return
                    }
                    stepLock.withLock { $0 += 1 }
                    if isLast {
                        cadl.setPaused(true)
                        let shouldSignal = doneLock.withLock { d -> Bool in
                            if d { return false }
                            d = true
                            return true
                        }
                        if shouldSignal {
                            DispatchQueue.main.async {
                                self.signposter.endInterval("DirectIdleBurst", spState)
                                cadl.setTickHandler(nil)
                                self.waitInFlightDrain(maxWaitS: 0.8) {
                                    store.updateInput(index: inIdx) { rec in
                                        if rec.firstNonZeroPresentedS == nil { rec.timedOut = true }
                                    }
                                    runTrial(trial + 1)
                                }
                            }
                        }
                    }
                }

                // Frame 0: immediate submit upon wake; frames 1..<burstFrames: paced by CADisplayLink!
                cadl.setTickHandler { cbS, _, targetTS in
                    submitStepOnRenderThread(cbS, targetTS)
                }
                bgLoop.enqueue { _ in
                    submitStepOnRenderThread(CACurrentMediaTime(), nil)
                    cadl.setPaused(false)
                }
            }
        }
        runTrial(0)
    }

    private func runDirectRandomInput(
        config: ProbeConfiguration,
        bgLoop: ProbeBackgroundRunLoop,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        samples: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer
        let T = self.measuredPeriodS
        let spID = self.signposter.makeSignpostID()
        let spState = self.signposter.beginInterval("DirectRandomInput", id: spID)

        func runSample(_ sampleIdx: Int) {
            guard sampleIdx < samples else {
                budget.setOnSlotFreed(nil)
                self.signposter.endInterval("DirectRandomInput", spState)
                waitInFlightDrain { completion() }
                return
            }
            // Exact 2T uniform jitter so arrival phase mod T is mathematically uniform on [0, T).
            let jitter = Double.random(in: 0.002...(0.002 + 2.0 * T))
            scheduleAfter(jitter) {
                let tok = self.nextToken()
                let tEvent = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .directRandomInput, trial: sampleIdx, tokenID: tok, eventTimeS: tEvent)
                )
                let doneLock = OSAllocatedUnfairLock<Bool>(initialState: false)
                let retryPending = OSAllocatedUnfairLock<Bool>(initialState: false)

                let finish: @Sendable (Bool) -> Void = { timedOut in
                    let ok = doneLock.withLock { d -> Bool in
                        if d { return false }
                        d = true
                        return true
                    }
                    guard ok else { return }
                    budget.setOnSlotFreed(nil)
                    if timedOut { store.updateInput(index: inIdx) { $0.timedOut = true } }
                    DispatchQueue.main.async { runSample(sampleIdx + 1) }
                }

                self.scheduleAfter(1.5) { finish(true) }

                @Sendable func submitAttempt(_ attempt: Int) {
                    bgLoop.enqueue { _ in
                        guard !doneLock.withLock({ $0 }) else { return }
                        let cbS = CACurrentMediaTime()
                        let outcome = Self.submitDirectOnRenderThread(
                            store: store,
                            renderer: renderer,
                            config: config,
                            workload: .directRandomInput,
                            layerBox: layerBox,
                            budget: budget,
                            trial: sampleIdx,
                            frameIndex: sampleIdx,
                            attemptIndex: attempt,
                            tokenID: tok,
                            isInputCarry: true,
                            pausedAfterSubmit: false,
                            eventTimeS: tEvent,
                            callbackS: cbS,
                            targetTimestampS: nil
                        ) { _, cbT, pT in
                            if pT > 0.0 {
                                store.updateInput(index: inIdx) { rec in
                                    if rec.firstNonZeroPresentedS == nil {
                                        rec.firstNonZeroFrameIndex = sampleIdx
                                        rec.firstNonZeroPresentedS = pT
                                        rec.firstNonZeroPresentedCbS = cbT
                                    }
                                }
                                finish(false)
                            } else {
                                store.updateInput(index: inIdx) { $0.droppedCarryingFrames += 1 }
                                if attempt + 1 < 6 {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4)) {
                                        submitAttempt(attempt + 1)
                                    }
                                } else {
                                    finish(true)
                                }
                            }
                        }
                        switch outcome {
                        case .submitted, .nilDrawable:
                            if attempt == 0 {
                                store.updateInput(index: inIdx) { rec in
                                    if rec.firstEncodedCallbackS == nil {
                                        rec.firstEncodedFrameIndex = sampleIdx
                                        rec.firstEncodedCallbackS = cbS
                                    }
                                }
                            }
                        case .budgetFull:
                            // Retry as soon as an in-flight drawable slot recycles (never block render thread).
                            retryPending.withLock { $0 = true }
                            budget.setOnSlotFreed {
                                let shouldRetry = retryPending.withLock { p -> Bool in
                                    guard p else { return false }
                                    p = false
                                    return true
                                }
                                if shouldRetry { submitAttempt(attempt) }
                            }
                        case .encodeFailed:
                            finish(true)
                        }
                    }
                }
                submitAttempt(0)
            }
        }
        runSample(0)
    }

    private func runDirectRandomInputContinuous(
        config: ProbeConfiguration,
        bgLoop: ProbeBackgroundRunLoop,
        cadl: ProbeCADisplayLinkBridge,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        samples: Int,
        completion: @escaping @MainActor () -> Void
    ) {
        let store = self.store
        let renderer = self.renderer
        let T = self.measuredPeriodS

        struct SharedState {
            var frameIndex: Int = 0
            var currentTokenID: UInt64 = 0
            var currentTokenEventTimeS: Double? = nil
            var tokenFirstCarryPending: Bool = false
            var openInputs: [(tokenID: UInt64, inputIdx: Int)] = []
            var stopAfterFrameIndex: Int? = nil
            var stopped: Bool = false
        }
        let sLock = OSAllocatedUnfairLock<SharedState>(initialState: SharedState())
        let spID = self.signposter.makeSignpostID()
        let spState = self.signposter.beginInterval("DirectRandomInputContinuous", id: spID)

        cadl.setTickHandler { [weak self = self] cbS, _, targetTS in
            let snap: (frameIdx: Int, tok: UInt64, isCarry: Bool, evTime: Double?, isLast: Bool, openCheck: [(UInt64, Int)])? = sLock.withLock { s in
                if s.stopped { return nil }
                let idx = s.frameIndex
                let isLast = s.stopAfterFrameIndex.map { idx >= $0 } ?? false
                let carry = s.tokenFirstCarryPending
                let ev = carry ? s.currentTokenEventTimeS : nil
                let tok = s.currentTokenID
                return (idx, tok, carry, ev, isLast, s.openInputs)
            }
            guard let snap else {
                cadl.setPaused(true)
                return
            }

            let outcome = Self.submitDirectOnRenderThread(
                store: store,
                renderer: renderer,
                config: config,
                workload: .directRandomInputContinuous,
                layerBox: layerBox,
                budget: budget,
                trial: 0,
                frameIndex: snap.frameIdx,
                attemptIndex: 0,
                tokenID: snap.tok,
                isInputCarry: snap.isCarry,
                pausedAfterSubmit: snap.isLast,
                eventTimeS: snap.evTime,
                callbackS: cbS,
                targetTimestampS: targetTS
            ) { _, cbT, pT in
                let activeOpen: [(UInt64, Int)] = sLock.withLock { s in
                    if pT > 0.0 {
                        let matched = s.openInputs.filter { $0.tokenID <= snap.tok }
                        s.openInputs.removeAll { $0.tokenID <= snap.tok }
                        return matched
                    } else {
                        return s.openInputs.filter { $0.tokenID == snap.tok }
                    }
                }
                for (_, inIdx) in activeOpen {
                    store.updateInput(index: inIdx) { rec in
                        if pT > 0.0 {
                            if rec.firstNonZeroPresentedS == nil || pT < rec.firstNonZeroPresentedS! {
                                rec.firstNonZeroFrameIndex = snap.frameIdx
                                rec.firstNonZeroPresentedS = pT
                                rec.firstNonZeroPresentedCbS = cbT
                            }
                        } else {
                            rec.droppedCarryingFrames += 1
                        }
                    }
                }
            }

            if case .budgetFull = outcome {
                return
            }

            sLock.withLock { s in
                s.frameIndex += 1
                if snap.isCarry { s.tokenFirstCarryPending = false }
                if snap.isLast { s.stopped = true }
            }

            if snap.isCarry {
                for (tokID, inIdx) in snap.openCheck where tokID <= snap.tok {
                    store.updateInput(index: inIdx) { rec in
                        if rec.firstEncodedFrameIndex == nil {
                            rec.firstEncodedFrameIndex = snap.frameIdx
                            rec.firstEncodedCallbackS = cbS
                        }
                    }
                }
            }

            if snap.isLast {
                cadl.setPaused(true)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.signposter.endInterval("DirectRandomInputContinuous", spState)
                    cadl.setTickHandler(nil)
                    self.waitInFlightDrain {
                        let remaining = sLock.withLock { $0.openInputs }
                        for (_, inIdx) in remaining {
                            store.updateInput(index: inIdx) { rec in
                                if rec.firstNonZeroPresentedS == nil { rec.timedOut = true }
                            }
                        }
                        completion()
                    }
                }
            }
        }

        bgLoop.enqueue { _ in cadl.setPaused(false) }

        func injectSample(_ idx: Int) {
            guard idx < samples else {
                sLock.withLock { s in
                    s.stopAfterFrameIndex = s.frameIndex + 15
                }
                return
            }
            let minGap = max(1.15 * T, 0.019)
            let delay = Double.random(in: minGap...(minGap + 2.0 * T))
            scheduleAfter(delay) {
                let tok = self.nextToken()
                let tInput = CACurrentMediaTime()
                let inIdx = store.appendInput(
                    InputEventRecord(configID: config.id, workload: .directRandomInputContinuous, trial: idx, tokenID: tok, eventTimeS: tInput)
                )
                sLock.withLock { s in
                    s.currentTokenID = tok
                    s.currentTokenEventTimeS = tInput
                    s.tokenFirstCarryPending = true
                    s.openInputs.append((tok, inIdx))
                }
                injectSample(idx + 1)
            }
        }
        scheduleAfter(0.25) { injectSample(0) }
    }

    // MARK: - Focused Trace Scenarios (for xctrace Metal System Trace)

    private func runTraceScenario(config: ProbeConfiguration) {
        setupSurface(for: config) { _, bridge in
            guard let bridge else { self.finishAll(); return }
            self.runWarmup(config: config, bridge: bridge, frames: 15) {
                os_signpost(.event, log: self.poiLog, name: "TracePhase_Continuous")
                self.runContinuous(config: config, bridge: bridge, frames: 120) {
                    os_signpost(.event, log: self.poiLog, name: "TracePhase_IdleSingle")
                    self.runIdleSingle(config: config, bridge: bridge, trials: 3, pauseImmediatelyAfterSubmit: false) {
                        os_signpost(.event, log: self.poiLog, name: "TracePhase_IdleBurst")
                        self.runIdleBurst(config: config, bridge: bridge, trials: 2, burstFrames: 16) {
                            os_signpost(.event, log: self.poiLog, name: "TracePhase_RandomInput")
                            self.runRandomInputOnDemand(config: config, bridge: bridge, samples: 30) {
                                let batch = self.store.drainAndClassify()
                                self.writeOutputs(frames: batch.frames, inputs: batch.inputs, filePrefix: "raw-trace-\(config.id)")
                                self.finishAll()
                            }
                        }
                    }
                }
            }
        }
    }

    private func runTraceDirectScenario(config: ProbeConfiguration) {
        setupSurface(for: config) { metalLayer, _ in
            guard let bgLoop = self.activeBgLoop, let cadl = self.activeCADisplayLink else {
                self.finishAll()
                return
            }
            let layerBox = UncheckedMetalLayerBox(metalLayer)
            let budget = DirectDrawableBudget(maxDrawables: config.maxDrawableCount)
            self.runDirectWarmup(bgLoop: bgLoop, cadl: cadl, layerBox: layerBox, budget: budget, frames: 15) {
                os_signpost(.event, log: self.poiLog, name: "DirectTrace_Continuous")
                self.runDirectContinuous(config: config, bgLoop: bgLoop, cadl: cadl, layerBox: layerBox, budget: budget, frames: 120) {
                    os_signpost(.event, log: self.poiLog, name: "DirectTrace_IdleSingle")
                    self.runDirectIdleSingle(config: config, bgLoop: bgLoop, layerBox: layerBox, budget: budget, trials: 3) {
                        os_signpost(.event, log: self.poiLog, name: "DirectTrace_IdleBurst")
                        self.runDirectIdleBurst(config: config, bgLoop: bgLoop, cadl: cadl, layerBox: layerBox, budget: budget, trials: 2, burstFrames: 16) {
                            os_signpost(.event, log: self.poiLog, name: "DirectTrace_RandomInput")
                            self.runDirectRandomInput(config: config, bgLoop: bgLoop, layerBox: layerBox, budget: budget, samples: 35) {
                                let batch = self.store.drainAndClassify()
                                self.writeOutputs(frames: batch.frames, inputs: batch.inputs, filePrefix: "raw-trace-\(config.id)")
                                self.finishAll()
                            }
                        }
                    }
                }
            }
        }
    }
}
