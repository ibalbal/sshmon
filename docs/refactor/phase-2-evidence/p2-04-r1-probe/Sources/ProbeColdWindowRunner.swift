import AppKit
import CoreGraphics
import Foundation
import Metal
import OSLog
import QuartzCore
import os

private struct ColdPhasePRNG {
    private var state: UInt64

    init(seed: UInt64 = 0xC01D_F125_7001) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform arrival phase mod T over [2 ms, 2 ms + 2T), matching ux2_cold DeterministicPhasePRNG.
    mutating func nextPhaseDelaySeconds(periodS: Double) -> Double {
        let spanUs = max(2_000, UInt64((2.0 * periodS * 1_000_000.0).rounded()))
        let us = 2_000 + (nextUInt64() % spanUs)
        return Double(us) / 1_000_000.0
    }
}

private final class ColdTrialController: @unchecked Sendable {
    private struct State {
        var done: Bool = false
        var attempts: Int = 0
        var droppedFrames: Int = 0
        var nilDrawables: Int = 0
        var watchdogTriggers: Int = 0
        var firstCbS: Double? = nil
        var winningCommitS: Double? = nil
        var firstNonZeroPresentedS: Double? = nil
        var firstNonZeroPresentedCbS: Double? = nil
        var timedOut: Bool = false
        var handledAttempts: Set<Int> = []
        var retryPendingForBudget: Bool = false
        var pendingCadenceAttempt: Int? = nil
        var watchdogTimers: [Int: DispatchSourceTimer] = [:]
        var hardTimeoutTimer: DispatchSourceTimer? = nil
        var retryTimers: [DispatchSourceTimer] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let watchdogQueue = DispatchQueue(label: "com.airtty.p204.probe.cold.watchdog", qos: .userInteractive)

    let config: ProbeConfiguration
    let trial: Int
    let tokenID: UInt64
    let t0S: Double
    let windowCreatedS: Double
    let winStatus: ProbeDataStore.WindowStatusSnapshot
    let inputIdx: Int
    let store: ProbeDataStore
    let renderer: ProbeMetalRenderer
    let bgLoop: ProbeBackgroundRunLoop
    let layerBox: UncheckedMetalLayerBox
    let budget: DirectDrawableBudget
    let cadl: ProbeCADisplayLinkBridge?
    private let onComplete: @Sendable (ColdWindowTrialRecord) -> Void

    init(
        config: ProbeConfiguration,
        trial: Int,
        tokenID: UInt64,
        t0S: Double,
        windowCreatedS: Double,
        winStatus: ProbeDataStore.WindowStatusSnapshot,
        inputIdx: Int,
        store: ProbeDataStore,
        renderer: ProbeMetalRenderer,
        bgLoop: ProbeBackgroundRunLoop,
        layerBox: UncheckedMetalLayerBox,
        budget: DirectDrawableBudget,
        cadl: ProbeCADisplayLinkBridge?,
        onComplete: @escaping @Sendable (ColdWindowTrialRecord) -> Void
    ) {
        self.config = config
        self.trial = trial
        self.tokenID = tokenID
        self.t0S = t0S
        self.windowCreatedS = windowCreatedS
        self.winStatus = winStatus
        self.inputIdx = inputIdx
        self.store = store
        self.renderer = renderer
        self.bgLoop = bgLoop
        self.layerBox = layerBox
        self.budget = budget
        self.cadl = cadl
        self.onComplete = onComplete
    }

    func start() {
        // Hard 5.0 s safety timeout matching ux2_cold wait(timeout: 5.0).
        let hardTimer = DispatchSource.makeTimerSource(flags: .strict, queue: watchdogQueue)
        hardTimer.schedule(deadline: .now() + .seconds(5), leeway: .milliseconds(5))
        hardTimer.setEventHandler { [weak self] in
            self?.finish(timedOut: true, winningCommitS: nil, presentedS: nil, presentedCbS: nil)
        }
        lock.withLock { $0.hardTimeoutTimer = hardTimer }
        hardTimer.resume()

        if let cadl = self.cadl {
            cadl.setTickHandler { [weak self] _, _, _ in
                guard let self else { return }
                let nextAttempt: Int? = self.lock.withLock { s in
                    guard !s.done, let a = s.pendingCadenceAttempt else { return nil }
                    s.pendingCadenceAttempt = nil
                    return a
                }
                cadl.setPaused(true)
                if let nextAttempt {
                    self.submitAttemptOnCurrentRenderThread(nextAttempt)
                }
            }
            bgLoop.enqueue { [weak self] rl in
                cadl.attach(to: rl)
                self?.submitAttemptOnCurrentRenderThread(0)
            }
        } else {
            submitAttempt(0)
        }
    }

    private func backoffDelayMs(for attempt: Int) -> Int {
        if attempt < 3 { return 4 }
        let shift = min(attempt - 3, 3)
        return min(100, 16 << shift)
    }

    private func scheduleRetry(nextAttempt: Int, delayMs: Int) {
        if let cadl = self.cadl, nextAttempt <= 3 {
            let shouldArm: Bool = lock.withLock { s in
                guard !s.done else { return false }
                s.pendingCadenceAttempt = nextAttempt
                return true
            }
            guard shouldArm else { return }
            bgLoop.enqueue { _ in
                cadl.setPaused(false)
            }
            return
        }
        let stillRunning = lock.withLock { !$0.done }
        guard stillRunning else { return }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: watchdogQueue)
        timer.schedule(deadline: .now() + .milliseconds(max(1, delayMs)), leeway: .microseconds(250))
        timer.setEventHandler { [weak self, weak timer] in
            if let timer {
                timer.cancel()
                self?.lock.withLock { s in
                    s.retryTimers.removeAll { $0 === timer }
                }
            }
            self?.submitAttempt(nextAttempt)
        }
        let added: Bool = lock.withLock { s in
            guard !s.done else { return false }
            s.retryTimers.append(timer)
            return true
        }
        if added {
            timer.resume()
        } else {
            timer.cancel()
        }
    }

    private func armMissingPresentationWatchdog(attempt: Int, slotID: UInt64, frameIndexInStore: Int) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: watchdogQueue)
        timer.schedule(deadline: .now() + .milliseconds(100), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let nowS = CACurrentMediaTime()
            let shouldRecover: Bool = self.lock.withLock { s in
                s.watchdogTimers.removeValue(forKey: attempt)?.cancel()
                guard !s.done else { return false }
                guard s.handledAttempts.insert(attempt).inserted else { return false }
                s.droppedFrames += 1
                s.watchdogTriggers += 1
                return true
            }
            guard shouldRecover else { return }
            _ = self.store.markWatchdogTimeout(index: frameIndexInStore, cbTime: nowS)
            self.budget.markPresented(slotID)
            self.store.updateInput(index: self.inputIdx) { $0.droppedCarryingFrames += 1 }
            self.submitAttempt(attempt + 1)
        }
        let armed: Bool = lock.withLock { s in
            guard !s.done, !s.handledAttempts.contains(attempt) else { return false }
            s.watchdogTimers[attempt] = timer
            return true
        }
        if armed {
            timer.resume()
        } else {
            timer.cancel()
        }
    }

    private func submitAttempt(_ attempt: Int) {
        bgLoop.enqueue { [weak self] _ in
            self?.submitAttemptOnCurrentRenderThread(attempt)
        }
    }

    private func submitAttemptOnCurrentRenderThread(_ attempt: Int) {
            guard !self.lock.withLock({ $0.done }) else { return }

            let cbS = CACurrentMediaTime()
            guard let slotID = self.budget.tryReserve() else {
                self.lock.withLock { $0.retryPendingForBudget = true }
                self.budget.setOnSlotFreed { [weak self] in
                    guard let self else { return }
                    let shouldRetry = self.lock.withLock { s -> Bool in
                        guard !s.done, s.retryPendingForBudget else { return false }
                        s.retryPendingForBudget = false
                        return true
                    }
                    if shouldRetry {
                        self.submitAttempt(attempt)
                    }
                }
                return
            }

            autoreleasepool {
                guard let drawable = self.layerBox.layer.nextDrawable() else {
                    let nowS = CACurrentMediaTime()
                    let rec = FrameRecord(
                        configID: self.config.id,
                        workload: .directColdNewWindow,
                        layerMode: self.config.layerMode,
                        maxDrawables: self.config.maxDrawableCount,
                        preferredLatency: 0,
                        submitMode: .directNextDrawable,
                        runLoopMode: self.config.runLoopMode,
                        trial: self.trial,
                        frameIndex: attempt,
                        attemptIndex: attempt,
                        tokenID: self.tokenID,
                        isInputCarry: true,
                        pausedImmediatelyAfterSubmit: false,
                        eventTimeS: self.t0S,
                        callbackS: cbS,
                        afterAcquireS: nowS,
                        targetTimestampS: nil,
                        targetPresentationS: nil,
                        commitS: nowS,
                        screenLockedAtSubmit: self.winStatus.screenLocked,
                        windowOccludedAtSubmit: self.winStatus.windowOccluded,
                        appActiveAtSubmit: self.winStatus.appActive,
                        keyWindowAtSubmit: self.winStatus.keyWindow
                    )
                    let idx = self.store.appendFrame(rec)
                    self.store.markCompleted(index: idx, cbTime: nowS, gpuStart: 0, gpuEnd: 0, status: "nil_drawable")
                    _ = self.store.markPresented(index: idx, cbTime: nowS, presentedTime: 0.0)
                    self.budget.releaseImmediately(slotID)
                    self.lock.withLock { s in
                        s.attempts += 1
                        s.nilDrawables += 1
                        if s.firstCbS == nil { s.firstCbS = cbS }
                    }
                    self.store.updateInput(index: self.inputIdx) { rec in
                        if rec.firstEncodedCallbackS == nil {
                            rec.firstEncodedFrameIndex = attempt
                            rec.firstEncodedCallbackS = cbS
                        }
                        rec.droppedCarryingFrames += 1
                    }
                    self.scheduleRetry(nextAttempt: attempt + 1, delayMs: self.backoffDelayMs(for: attempt))
                    return
                }

                struct AttemptBindState {
                    var idx: Int = -1
                    var commitS: Double = 0.0
                    var pendingComp: (Double, Double, Double, String)? = nil
                    var pendingPres: (Double, Double)? = nil
                }
                let afterAcquireS = CACurrentMediaTime()
                let bindLock = OSAllocatedUnfairLock<AttemptBindState>(initialState: AttemptBindState())

                let handlePresented: @Sendable (_ assignedIdx: Int, _ commitS: Double, _ cbT: Double, _ pT: Double) -> Void = { [weak self] assignedIdx, commitS, cbT, pT in
                    guard let self else { return }
                    let claimed: Bool = self.lock.withLock { s in
                        s.watchdogTimers.removeValue(forKey: attempt)?.cancel()
                        guard s.handledAttempts.insert(attempt).inserted else { return false }
                        return true
                    }
                    guard claimed else { return }

                    _ = self.store.markPresented(index: assignedIdx, cbTime: cbT, presentedTime: pT)
                    self.budget.markPresented(slotID)

                    if pT > 0.0 {
                        self.store.updateInput(index: self.inputIdx) { rec in
                            if rec.firstNonZeroPresentedS == nil {
                                rec.firstNonZeroFrameIndex = attempt
                                rec.firstNonZeroPresentedS = pT
                                rec.firstNonZeroPresentedCbS = cbT
                            }
                        }
                        self.finish(timedOut: false, winningCommitS: commitS, presentedS: pT, presentedCbS: cbT)
                    } else {
                        let stillOpen = self.lock.withLock { s -> Bool in
                            guard !s.done else { return false }
                            s.droppedFrames += 1
                            return true
                        }
                        guard stillOpen else { return }
                        self.store.updateInput(index: self.inputIdx) { $0.droppedCarryingFrames += 1 }
                        self.scheduleRetry(nextAttempt: attempt + 1, delayMs: self.backoffDelayMs(for: attempt))
                    }
                }

                guard let commitS = self.renderer.encodeAndSubmit(
                    drawable: drawable,
                    tokenID: self.tokenID,
                    frameIndex: attempt,
                    onCompleted: { [weak self] cbT, gS, gE, st in
                        guard let self else { return }
                        let assignedIdx: Int = bindLock.withLock { b in
                            if b.idx >= 0 { return b.idx }
                            b.pendingComp = (cbT, gS, gE, st)
                            return -1
                        }
                        if assignedIdx >= 0 {
                            self.store.markCompleted(index: assignedIdx, cbTime: cbT, gpuStart: gS, gpuEnd: gE, status: st)
                        }
                        self.budget.markCompleted(slotID, succeeded: st != "error")
                    },
                    onPresented: { cbT, pT in
                        let ready: (Int, Double)? = bindLock.withLock { b in
                            if b.idx >= 0 { return (b.idx, b.commitS) }
                            b.pendingPres = (cbT, pT)
                            return nil
                        }
                        if let (assignedIdx, cS) = ready {
                            handlePresented(assignedIdx, cS, cbT, pT)
                        }
                    }
                ) else {
                    self.budget.releaseImmediately(slotID)
                    self.scheduleRetry(nextAttempt: attempt + 1, delayMs: self.backoffDelayMs(for: attempt))
                    return
                }

                let rec = FrameRecord(
                    configID: self.config.id,
                    workload: .directColdNewWindow,
                    layerMode: self.config.layerMode,
                    maxDrawables: self.config.maxDrawableCount,
                    preferredLatency: 0,
                    submitMode: .directNextDrawable,
                    runLoopMode: self.config.runLoopMode,
                    trial: self.trial,
                    frameIndex: attempt,
                    attemptIndex: attempt,
                    tokenID: self.tokenID,
                    isInputCarry: true,
                    pausedImmediatelyAfterSubmit: false,
                    eventTimeS: self.t0S,
                    callbackS: cbS,
                    afterAcquireS: afterAcquireS,
                    targetTimestampS: nil,
                    targetPresentationS: nil,
                    commitS: commitS,
                    screenLockedAtSubmit: self.winStatus.screenLocked,
                    windowOccludedAtSubmit: self.winStatus.windowOccluded,
                    appActiveAtSubmit: self.winStatus.appActive,
                    keyWindowAtSubmit: self.winStatus.keyWindow
                )
                let assignedIdx = self.store.appendFrame(rec)
                let drained: ((Double, Double, Double, String)?, (Double, Double)?) = bindLock.withLock { b in
                    b.idx = assignedIdx
                    b.commitS = commitS
                    let c = b.pendingComp
                    let p = b.pendingPres
                    b.pendingComp = nil
                    b.pendingPres = nil
                    return (c, p)
                }

                self.lock.withLock { s in
                    s.attempts += 1
                    if s.firstCbS == nil { s.firstCbS = cbS }
                }
                self.store.updateInput(index: self.inputIdx) { rec in
                    if rec.firstEncodedCallbackS == nil {
                        rec.firstEncodedFrameIndex = attempt
                        rec.firstEncodedCallbackS = cbS
                    }
                }

                if let c = drained.0 {
                    self.store.markCompleted(index: assignedIdx, cbTime: c.0, gpuStart: c.1, gpuEnd: c.2, status: c.3)
                }
                if let p = drained.1 {
                    handlePresented(assignedIdx, commitS, p.0, p.1)
                } else {
                    // Arm 100 ms missing-addPresentedHandler watchdog matching kernel B6 recovery.
                    self.armMissingPresentationWatchdog(attempt: attempt, slotID: slotID, frameIndexInStore: assignedIdx)
                }
            }
    }

    private func finish(timedOut: Bool, winningCommitS: Double?, presentedS: Double?, presentedCbS: Double?) {
        let record: ColdWindowTrialRecord? = lock.withLock { s in
            guard !s.done else { return nil }
            s.done = true
            s.timedOut = timedOut
            s.winningCommitS = winningCommitS
            s.firstNonZeroPresentedS = presentedS
            s.firstNonZeroPresentedCbS = presentedCbS
            s.hardTimeoutTimer?.cancel()
            s.hardTimeoutTimer = nil
            for (_, t) in s.watchdogTimers { t.cancel() }
            s.watchdogTimers.removeAll()
            for t in s.retryTimers { t.cancel() }
            s.retryTimers.removeAll()
            return ColdWindowTrialRecord(
                configID: config.id,
                trial: trial,
                tokenID: tokenID,
                t0S: t0S,
                windowCreatedS: windowCreatedS,
                firstCbS: s.firstCbS,
                winningCommitS: winningCommitS,
                firstNonZeroPresentedS: presentedS,
                firstNonZeroPresentedCbS: presentedCbS,
                attempts: s.attempts,
                droppedFrames: s.droppedFrames,
                nilDrawables: s.nilDrawables,
                watchdogTriggers: s.watchdogTriggers,
                timedOut: timedOut,
                appActive: winStatus.appActive,
                keyWindow: winStatus.keyWindow,
                windowOccluded: winStatus.windowOccluded,
                screenLocked: winStatus.screenLocked,
                appActiveAtPresent: winStatus.appActive,
                keyWindowAtPresent: winStatus.keyWindow,
                windowOccludedAtPresent: winStatus.windowOccluded
            )
        }
        guard let record else { return }
        budget.setOnSlotFreed(nil)
        if timedOut {
            store.updateInput(index: inputIdx) { $0.timedOut = true }
        }
        if let cadl = self.cadl {
            let finishCb = self.onComplete
            bgLoop.enqueue { _ in
                cadl.invalidate()
                finishCb(record)
            }
        } else {
            onComplete(record)
        }
    }
}

@MainActor
extension ProbeExperimentController {
    private static func flushColdAppKitEvents() {
        let app = NSApplication.shared
        while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
            app.sendEvent(event)
        }
        app.updateWindows()
        CATransaction.flush()
    }

    private func resolveTargetScreenForColdWindow() -> NSScreen? {
        switch options.screenTarget {
        case "builtin":
            return NSScreen.screens.first(where: {
                CGDisplayIsBuiltin(ProbeEnvironmentInspector.displayID(for: $0)) != 0
            }) ?? NSScreen.screens.first ?? NSScreen.main
        case "primary":
            return NSScreen.screens.first ?? NSScreen.main
        default:
            return NSScreen.main ?? NSScreen.screens.first
        }
    }

    /// Creates a fresh NSWindow + direct backing CAMetalLayer identically to StandaloneMacMetalHost (640x384, backing+d3).
    private func createFreshColdWindow(
        config: ProbeConfiguration,
        targetScreen: NSScreen?
    ) -> (window: NSWindow, contentView: NSView, metalLayer: CAMetalLayer) {
        let widthPoints: CGFloat = 640
        let heightPoints: CGFloat = 384
        let originOffset = CGPoint(x: 60, y: 80)

        let visibleOrigin: CGPoint
        if let screenFrame = targetScreen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            visibleOrigin = CGPoint(
                x: min(max(screenFrame.minX + originOffset.x, screenFrame.minX), max(screenFrame.minX, screenFrame.maxX - widthPoints)),
                y: min(max(screenFrame.minY + originOffset.y, screenFrame.minY), max(screenFrame.minY, screenFrame.maxY - heightPoints))
            )
        } else {
            visibleOrigin = originOffset
        }

        let rect = NSRect(x: visibleOrigin.x, y: visibleOrigin.y, width: widthPoints, height: heightPoints)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.setFrameOrigin(visibleOrigin)
        win.level = .normal
        win.isOpaque = true
        win.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
        win.isReleasedWhenClosed = false
        win.title = "AirTTY P2-04 Probe Cold Window"

        let backingScale = max(1.0, win.backingScaleFactor)
        let bgColor = CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm_srgb
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = bgColor
        layer.isOpaque = true
        layer.wantsExtendedDynamicRangeContent = false
        layer.framebufferOnly = true
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.maximumDrawableCount = config.maxDrawableCount
        layer.contentsScale = backingScale
        layer.frame = NSRect(origin: .zero, size: rect.size)
        layer.drawableSize = CGSize(
            width: max(1, rect.width * backingScale),
            height: max(1, rect.height * backingScale)
        )

        let contentView: NSView
        switch config.layerMode {
        case .backing:
            let directView = DirectMetalBackingView(frame: NSRect(origin: .zero, size: rect.size), metalLayer: layer)
            win.contentView = directView
            // Re-assert exact properties after AppKit attaches backing layer (matching StandaloneMacMetalHost).
            layer.isOpaque = true
            layer.wantsExtendedDynamicRangeContent = false
            layer.framebufferOnly = true
            layer.displaySyncEnabled = true
            layer.presentsWithTransaction = false
            layer.allowsNextDrawableTimeout = true
            layer.maximumDrawableCount = config.maxDrawableCount
            layer.contentsScale = backingScale
            layer.drawableSize = CGSize(
                width: max(1, rect.width * backingScale),
                height: max(1, rect.height * backingScale)
            )
            layer.backgroundColor = bgColor
            contentView = directView

        case .sublayer:
            let hostView = NSView(frame: NSRect(origin: .zero, size: rect.size))
            let container = CALayer()
            container.frame = CGRect(origin: .zero, size: rect.size)
            container.contentsScale = backingScale
            container.isOpaque = true
            container.backgroundColor = bgColor
            container.addSublayer(layer)
            hostView.layer = container
            hostView.wantsLayer = true
            win.contentView = hostView
            contentView = hostView
        }

        NSApplication.shared.activate(ignoringOtherApps: true)
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
        win.displayIfNeeded()
        Self.flushColdAppKitEvents()
        return (win, contentView, layer)
    }

    func runDirectColdNewWindowSuite(config: ProbeConfiguration, samples: Int, filePrefix: String) {
        // Strict Step 4 Pre-Run Screen & Foreground Gate before running cold trials!
        let preCheck = ProbeEnvironmentInspector.inspectWindow(self.window)
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        if preCheck.screenIsLocked || preCheck.screenIsAsleep || !preCheck.appIsActive || !preCheck.windowIsKey || !preCheck.isUnobstructed {
            fputs(
                "[probe][ABORT] Pre-run foreground/unlock gate FAILED for direct_cold_new_window: " +
                "locked=\(preCheck.screenIsLocked) asleep=\(preCheck.screenIsAsleep) " +
                "active=\(preCheck.appIsActive) key=\(preCheck.windowIsKey) " +
                "unobstructed=\(preCheck.isUnobstructed) overlaps=\(preCheck.overlappingNormalWindows.count) " +
                "frontmost=\(frontBundle)\n",
                stderr
            )
            fflush(stderr)
            exit(2)
        }

        let targetScreen = resolveTargetScreenForColdWindow()
        // Tear down initial startup window cleanly before trial 0 (matching ux2_cold probeHost.teardown()).
        self.window.orderOut(nil)
        self.window.contentView = nil
        Self.flushColdAppKitEvents()

        let bgLoop = ProbeBackgroundRunLoop()
        bgLoop.start()
        self.activeBgLoop = bgLoop

        var prng = ColdPhasePRNG(seed: 0xC01D_F125_7001)
        var trialRecords: [ColdWindowTrialRecord] = []
        trialRecords.reserveCapacity(samples)
        final class ActiveTrialHolder {
            var current: ColdTrialController? = nil
        }
        let activeTrialHolder = ActiveTrialHolder()
        let periodS = self.measuredPeriodS
        let suiteStartS = CACurrentMediaTime()

        func runTrial(_ trialIdx: Int) {
            guard trialIdx < samples else {
                activeTrialHolder.current = nil
                self.waitInFlightDrain(maxWaitS: 1.5) {
                    let batch = self.store.drainAndClassify()
                    self.writeOutputs(frames: batch.frames, inputs: batch.inputs, filePrefix: filePrefix)
                    self.writeColdTrialOutputs(trials: trialRecords, filePrefix: filePrefix)
                    self.printColdSummary(config: config, trials: trialRecords, frames: batch.frames, elapsedS: CACurrentMediaTime() - suiteStartS)
                    self.finishAll()
                }
                return
            }

            let delayS = prng.nextPhaseDelaySeconds(periodS: periodS)
            self.scheduleAfter(delayS) {
                let tok = self.nextToken()
                // Sample screen-lock IPC BEFORE t0 so zero WindowServer IPC sits inside [t0 -> presentedTime]!
                let lockedBeforeTrial = ProbeEnvironmentInspector.isScreenLocked()
                var createdWindow: NSWindow? = nil
                var createdView: NSView? = nil
                var createdLayer: CAMetalLayer? = nil

                let t0 = CACurrentMediaTime()
                autoreleasepool {
                    let built = self.createFreshColdWindow(config: config, targetScreen: targetScreen)
                    createdWindow = built.window
                    createdView = built.contentView
                    createdLayer = built.metalLayer
                }
                let tWindowCreated = CACurrentMediaTime()

                guard let trialWindow = createdWindow,
                      let trialView = createdView,
                      let trialLayer = createdLayer else {
                    runTrial(trialIdx + 1)
                    return
                }

                // Pure local ObjC property reads (zero WindowServer IPC) between tWindowCreated and submit!
                let winStatus = ProbeDataStore.WindowStatusSnapshot(
                    screenLocked: lockedBeforeTrial,
                    windowOccluded: !trialWindow.occlusionState.contains(.visible),
                    appActive: NSApplication.shared.isActive,
                    keyWindow: trialWindow.isKeyWindow
                )
                self.store.updateWindowStatus(winStatus)

                let inIdx = self.store.appendInput(
                    InputEventRecord(
                        configID: config.id,
                        workload: .directColdNewWindow,
                        trial: trialIdx,
                        tokenID: tok,
                        eventTimeS: t0
                    )
                )

                let budget = DirectDrawableBudget(maxDrawables: config.maxDrawableCount)
                let layerBox = UncheckedMetalLayerBox(trialLayer)
                let cadl: ProbeCADisplayLinkBridge? = (self.options.coldRetryMode == "cadisplaylink")
                    ? ProbeCADisplayLinkBridge(view: trialView, maxHz: self.maxHz)
                    : nil
                let ctrl = ColdTrialController(
                    config: config,
                    trial: trialIdx,
                    tokenID: tok,
                    t0S: t0,
                    windowCreatedS: tWindowCreated,
                    winStatus: winStatus,
                    inputIdx: inIdx,
                    store: self.store,
                    renderer: self.renderer,
                    bgLoop: bgLoop,
                    layerBox: layerBox,
                    budget: budget,
                    cadl: cadl
                ) { rawRecord in
                    DispatchQueue.main.async {
                        // Sample live mapped visibility & active/key status right at presentation BEFORE teardown!
                        let activeAtPres = NSApplication.shared.isActive
                        let keyAtPres = trialWindow.isKeyWindow
                        let occludedAtPres = !trialWindow.occlusionState.contains(.visible)
                        if trialIdx == 0 {
                            let winSnap = ProbeEnvironmentInspector.inspectWindow(trialWindow)
                            self.envReport.perConfigWindowChecks[config.id] = winSnap
                            let layerSnap = ProbeEnvironmentInspector.inspectLayer(
                                config: config,
                                contentView: trialView,
                                metalLayer: layerBox.layer,
                                displayLink: nil
                            )
                            self.envReport.configLayerSettings.append(layerSnap)
                            print(String(
                                format: "[probe] config=%@ viewLayerIsMetal=%@ chain=%@ maxDraw=%d fbOnly=%@ sync=%@ tx=%@ timeout=%@ opaque=%@ edr=%@ fmt=%@ size=%dx%d key=%@ active=%@ unobstructed=%@ overlaps=%d",
                                config.id,
                                layerSnap.viewLayerIsMetalLayer ? "true" : "false",
                                layerSnap.layerChain.joined(separator: "->"),
                                layerSnap.maximumDrawableCount,
                                layerSnap.framebufferOnly ? "true" : "false",
                                layerSnap.displaySyncEnabled ? "true" : "false",
                                layerSnap.presentsWithTransaction ? "true" : "false",
                                layerSnap.allowsNextDrawableTimeout ? "true" : "false",
                                layerSnap.isOpaque ? "true" : "false",
                                layerSnap.wantsExtendedDynamicRangeContent ? "true" : "false",
                                layerSnap.pixelFormat,
                                layerSnap.drawableWidth,
                                layerSnap.drawableHeight,
                                winSnap.windowIsKey ? "true" : "false",
                                winSnap.appIsActive ? "true" : "false",
                                winSnap.isUnobstructed ? "true" : "false",
                                winSnap.overlappingNormalWindows.count
                            ))
                            fflush(stdout)
                        }
                        let record = ColdWindowTrialRecord(
                            configID: rawRecord.configID,
                            trial: rawRecord.trial,
                            tokenID: rawRecord.tokenID,
                            t0S: rawRecord.t0S,
                            windowCreatedS: rawRecord.windowCreatedS,
                            firstCbS: rawRecord.firstCbS,
                            winningCommitS: rawRecord.winningCommitS,
                            firstNonZeroPresentedS: rawRecord.firstNonZeroPresentedS,
                            firstNonZeroPresentedCbS: rawRecord.firstNonZeroPresentedCbS,
                            attempts: rawRecord.attempts,
                            droppedFrames: rawRecord.droppedFrames,
                            nilDrawables: rawRecord.nilDrawables,
                            watchdogTriggers: rawRecord.watchdogTriggers,
                            timedOut: rawRecord.timedOut,
                            appActive: rawRecord.appActive,
                            keyWindow: rawRecord.keyWindow,
                            windowOccluded: rawRecord.windowOccluded,
                            screenLocked: rawRecord.screenLocked,
                            appActiveAtPresent: activeAtPres,
                            keyWindowAtPresent: keyAtPres,
                            windowOccludedAtPresent: occludedAtPres
                        )
                        autoreleasepool {
                            layerBox.layer.removeFromSuperlayer()
                            trialView.removeFromSuperview()
                            trialWindow.orderOut(nil)
                            trialWindow.contentView = nil
                        }
                        trialRecords.append(record)
                        if (trialIdx + 1) % 200 == 0 || trialIdx + 1 == samples {
                            let elapsed = CACurrentMediaTime() - suiteStartS
                            let totalDrops = trialRecords.reduce(0) { $0 + $1.droppedFrames }
                            let totalTimeouts = trialRecords.reduce(0) { $0 + ($1.timedOut ? 1 : 0) }
                            let totalWatchdogs = trialRecords.reduce(0) { $0 + $1.watchdogTriggers }
                            let fgPresentOk = trialRecords.filter { $0.appActiveAtPresent && $0.keyWindowAtPresent && !$0.windowOccludedAtPresent && !$0.screenLocked }.count
                            let fgSubmitActKey = trialRecords.filter { $0.appActive && $0.keyWindow && !$0.screenLocked }.count
                            print(String(
                                format: "[probe] direct_cold_new_window progress %d/%d elapsed=%.1fs submit_actkey=%d/%d present_fg=%d/%d dropped=%d watchdogs=%d timeouts=%d",
                                trialIdx + 1, samples, elapsed, fgSubmitActKey, trialRecords.count, fgPresentOk, trialRecords.count, totalDrops, totalWatchdogs, totalTimeouts
                            ))
                            fflush(stdout)
                        }
                        runTrial(trialIdx + 1)
                    }
                }
                activeTrialHolder.current = ctrl
                ctrl.start()
            }
        }

        runTrial(0)
    }

    private func writeColdTrialOutputs(trials: [ColdWindowTrialRecord], filePrefix: String) {
        let trialsPath = (options.outputDir as NSString).appendingPathComponent("\(filePrefix)-trials.csv")
        var lines = [ColdWindowTrialRecord.csvHeader]
        lines.reserveCapacity(trials.count + 1)
        for r in trials { lines.append(r.toCSVRow()) }
        let csv = lines.joined(separator: "\n") + "\n"
        do {
            try csv.write(toFile: trialsPath, atomically: true, encoding: .utf8)
            print("[probe] wrote \(trials.count) cold-trial rows -> \(trialsPath)")
        } catch {
            print("[probe] ERROR writing \(trialsPath): \(error)")
        }
        fflush(stdout)
    }

    private func printColdSummary(config: ProbeConfiguration, trials: [ColdWindowTrialRecord], frames: [FrameRecord], elapsedS: Double) {
        let periodMs = measuredPeriodS * 1000.0
        func pct(_ sorted: [Double], _ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            if sorted.count == 1 { return sorted[0] }
            let idx = (p / 100.0) * Double(sorted.count - 1)
            let lo = Int(floor(idx))
            let hi = Int(ceil(idx))
            if lo == hi { return sorted[lo] }
            let frac = idx - Double(lo)
            return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
        }
        func fmtMetric(_ name: String, _ vals: [Double]) -> String {
            guard !vals.isEmpty else { return "[probe] \(name): n=0" }
            let s = vals.sorted()
            let p50 = pct(s, 50)
            let p95 = pct(s, 95)
            let p99 = pct(s, 99)
            let gate = p95 + 0.5 * periodMs
            return String(
                format: "P2-04-PROBE-COLD [%@] n=%d p50=%.3fms (%.3fT) p95=%.3fms (%.3fT) p99=%.3fms (%.3fT) min=%.3fms max=%.3fms gate(+0.5T)=%.3fms (%.3fT)",
                name, s.count, p50, p50 / periodMs, p95, p95 / periodMs, p99, p99 / periodMs, s[0], s[s.count - 1], gate, gate / periodMs
            )
        }

        let okTrials = trials.filter { !$0.timedOut && $0.firstNonZeroPresentedS != nil }
        let coldFirst = okTrials.compactMap { r -> Double? in r.firstNonZeroPresentedS.map { ($0 - r.t0S) * 1000.0 } }
        let hostNsWin = okTrials.map { ($0.windowCreatedS - $0.t0S) * 1000.0 }
        let afterWin = okTrials.compactMap { r -> Double? in r.firstNonZeroPresentedS.map { ($0 - r.windowCreatedS) * 1000.0 } }
        let commitToPres = okTrials.compactMap { r -> Double? in
            guard let p = r.firstNonZeroPresentedS, let c = r.winningCommitS else { return nil }
            return (p - c) * 1000.0
        }

        let timeouts = trials.filter { $0.timedOut }.count
        let droppedTotal = trials.reduce(0) { $0 + $1.droppedFrames }
        let nilTotal = trials.reduce(0) { $0 + $1.nilDrawables }
        let watchdogTotal = trials.reduce(0) { $0 + $1.watchdogTriggers }
        let trialsActive = trials.filter { $0.appActive }.count
        let trialsKey = trials.filter { $0.keyWindow }.count
        let trialsUnoccAtCreate = trials.filter { !$0.windowOccluded }.count
        let trialsUnlk = trials.filter { !$0.screenLocked }.count
        let trialsPresActive = trials.filter { $0.appActiveAtPresent }.count
        let trialsPresKey = trials.filter { $0.keyWindowAtPresent }.count
        let trialsPresUnocc = trials.filter { !$0.windowOccludedAtPresent }.count

        let framesActive = frames.filter { $0.appActiveAtSubmit }.count
        let framesKey = frames.filter { $0.keyWindowAtSubmit }.count
        let framesUnocc = frames.filter { !$0.windowOccludedAtSubmit }.count
        let framesUnlk = frames.filter { !$0.screenLockedAtSubmit }.count

        print(String(
            format: "P2-04-PROBE-COLD-META config=%@ display=%@ hz=%d T=%.4fms elapsed=%.2fs issued=%d ok=%d timeouts=%d dropped=%d nil_drawables=%d watchdogs=%d create_fg(act/key/unocc/unlk/n)=%d/%d/%d/%d/%d present_fg(act/key/unocc/unlk/n)=%d/%d/%d/%d/%d frame_fg=%d/%d/%d/%d/%d",
            config.id, envReport.display.localizedName, maxHz, periodMs, elapsedS,
            trials.count, okTrials.count, timeouts, droppedTotal, nilTotal, watchdogTotal,
            trialsActive, trialsKey, trialsUnoccAtCreate, trialsUnlk, trials.count,
            trialsPresActive, trialsPresKey, trialsPresUnocc, trialsUnlk, trials.count,
            framesActive, framesKey, framesUnocc, framesUnlk, frames.count
        ))
        print(fmtMetric("probe_cold_first_frame", coldFirst))
        print(fmtMetric("probe_cold_host_nswindow", hostNsWin))
        print(fmtMetric("probe_cold_after_window_to_pres", afterWin))
        print(fmtMetric("probe_cold_commit_to_pres", commitToPres))
        fflush(stdout)
    }
}
