#if DEBUG
import Foundation
import Observation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalEngineConfigurationTests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_500)

    private func makeAnsi16(seed: UInt8) -> [TerminalFrameColor] { (0..<16).map { i in TerminalFrameColor(red8: UInt8((Int(seed) + i * 9) % 256), green8: UInt8((Int(seed) * 2 + i * 5) % 256), blue8: UInt8((Int(seed) * 3 + i * 7) % 256)) } }
    private func makePalette(seed: UInt8 = 10, fg: TerminalFrameColor = .init(red8: 0xe8, green8: 0xe9, blue8: 0xea), bg: TerminalFrameColor = .init(red8: 0x10, green8: 0x12, blue8: 0x14), cursor: TerminalFrameColor? = .init(red8: 0x00, green8: 0xaa, blue8: 0xff)) -> TerminalEnginePalette { .init(ansi16: makeAnsi16(seed: seed), foreground: fg, background: bg, cursor: cursor) }
    private func makeLayout(revision: UInt64 = 1, cols: Int = 80, rows: Int = 24, cellMetrics: TerminalCellMetrics = .default, scale: Double = 2.0, subrowOffset: Double = 0) -> TerminalLayoutSnapshot {
        TerminalLayoutSnapshot(revision: revision, drawableSize: TerminalPixelSize(width: max(0, cols) * cellMetrics.cellWidthPx, height: max(0, rows) * cellMetrics.cellHeightPx), scale: scale, cellMetrics: cellMetrics, columns: max(1, cols), rows: max(1, rows), contentInsets: .zero, subrowOffset: subrowOffset)
    }
    private func makeConfig(revision: UInt64, cols: Int = 80, rows: Int = 24, cellMetrics: TerminalCellMetrics = .default, palette: TerminalEnginePalette? = nil, scrollbackLines: Int = 10_000, cursorStyle: TerminalCursorStyle = .blinkBar, osc52Policy: TerminalOSC52Policy = .allow, layoutRevision: UInt64? = nil, subrowOffset: Double = 0) -> TerminalEngineConfiguration {
        TerminalEngineConfiguration(revision: revision, layout: makeLayout(revision: layoutRevision ?? revision, cols: cols, rows: rows, cellMetrics: cellMetrics, subrowOffset: subrowOffset), palette: palette ?? makePalette(), scrollbackLines: scrollbackLines, cursorStyle: cursorStyle, osc52Policy: osc52Policy)
    }
    private func makeCheckpoint(pty: String? = "pty-cfg", offset: UInt64 = 10, gen: UInt64? = 1, ctx: TestCheckpointSpec, cols: Int = 50, rows: Int = 10, state: Data, title: String = "Restored") -> TerminalCheckpoint {
        TerminalCheckpoint(sessionID: UUID(), ptySessionID: pty, streamOffset: offset, shellGeneration: pty == nil ? nil : gen, accountID: ctx.accountID, hostNodeID: ctx.hostNodeID, cols: cols, rows: rows, state: state, title: title, workingDirectory: "/tmp", savedAt: Self.t0)
    }
    private static let controllerControl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")

    private func makeFixture(
        script: [AirTTYTerminalEvent] = [.attached(makeTestAttachedInfo()), .controlChanged(controllerControl)],
        size: TerminalSize = .init(cols: 80, rows: 24), osc52Policy: TerminalOSC52Policy = .allow,
        provenance: TerminalSessionProvenance = .remote,
        restoring checkpoint: TerminalCheckpoint? = nil, restorationMode: TerminalRestorationMode = .automatic,
        context: TestCheckpointSpec? = nil, store: TerminalCheckpointStore = makeIsolatedCheckpointStore().store
    ) -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport, callbacks: RecordedPlatformCallbacks, demand: DemandLatch) {
        let demand = DemandLatch(); let callbacks = RecordedPlatformCallbacks()
        let fake = FakeTerminalPTYTransport(script: script, onDemand: { demand.signal() })
        let appearance = makeIsolatedAppearance(); appearance.osc52Policy = osc52Policy
        let core = TerminalSessionCore(id: checkpoint?.sessionID ?? UUID(), transport: fake, appearance: appearance, checkpoints: store, checkpointing: context?.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon), restoring: checkpoint, restorationMode: restorationMode, initialSize: size, provenance: provenance, platformCallbacks: callbacks.callbacks, scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .zero)
        return (core, fake, callbacks, demand)
    }
    private func sentResizes(_ fake: FakeTerminalPTYTransport) async -> [TerminalSize] { await fake.calls.compactMap { if case .resize(let s) = $0 { return s }; return nil } }
    private func assertApply(_ core: TerminalSessionCore, _ config: TerminalEngineConfiguration, equals expected: TerminalConfigurationResult, file: StaticString = #filePath, line: UInt = #line) async { let actual = await core.applyConfiguration(config); XCTAssertEqual(actual, expected, file: file, line: line) }
    private func assertResizes(_ fake: FakeTerminalPTYTransport, equals expected: [TerminalSize], file: StaticString = #filePath, line: UInt = #line) async { let actual = await sentResizes(fake); XCTAssertEqual(actual, expected, file: file, line: line) }

    // MARK: - 1. Valid / Invalid / Unchanged / Stale / Closed

    func testApplyConfigurationValidInvalidUnchangedStaleAndClosed() async {
        let f = makeFixture(); f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [])
        let p1 = makePalette(seed: 15)
        let cfg1 = makeConfig(revision: 1, cols: 100, rows: 30, palette: p1, scrollbackLines: 5_000, cursorStyle: .steadyBlock, osc52Policy: .confirmToast)
        await assertApply(f.core, cfg1, equals: .applied); await f.core.waitUntilParserIdle()
        var frame = TerminalRenderFrame(); XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80); XCTAssertEqual(frame.rows, 24)
        XCTAssertEqual(frame.palette.foreground, p1.foreground); XCTAssertEqual(frame.modes.cursorStyle, .steadyBlock)
        XCTAssertEqual(frame.scroll.scrollbackLimit, 5_000); XCTAssertEqual(f.core.state.scroll.scrollbackLimit, 5_000)
        await assertResizes(f.fake, equals: [.init(cols: 100, rows: 30)])

        await f.fake.inject(.outputSize(cols: 100, rows: 30, atOffset: 0))
        await f.demand.wait(count: 4); await f.core.waitUntilParserIdle()
        XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame)); XCTAssertEqual(frame.cols, 100); XCTAssertEqual(frame.rows, 30)

        let cfg2 = makeConfig(revision: 2, cols: 100, rows: 30, palette: p1, scrollbackLines: 5_000, cursorStyle: .steadyBlock, osc52Policy: .confirmToast, layoutRevision: 99, subrowOffset: 3.5)
        await assertApply(f.core, cfg2, equals: .unchanged); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [.init(cols: 100, rows: 30)])

        // Stale revisions (<= 2) -> .superseded without modifying state.
        await assertApply(f.core, makeConfig(revision: 2, cols: 120, rows: 40, palette: makePalette(seed: 99), scrollbackLines: 2_000), equals: .superseded)
        await assertApply(f.core, makeConfig(revision: 1, cols: 120, rows: 40), equals: .superseded)

        // Invalid configurations return .invalid, NEVER partially apply, NEVER advance revision watermark.
        func badLayout(_ mutate: (inout TerminalLayoutSnapshot) -> Void) -> TerminalLayoutSnapshot {
            var l = makeLayout(cols: 80, rows: 24); mutate(&l); return l
        }
        let altP = makePalette(seed: 80)
        let badPalette = TerminalEnginePalette(ansi16: Array(makeAnsi16(seed: 1).prefix(15)), foreground: .white, background: .black, cursor: nil)
        let invalids: [TerminalEngineConfiguration] = [
            .init(revision: 3, layout: badLayout { $0.columns = 1 }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 4, layout: badLayout { $0.rows = 0 }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 5, layout: badLayout { $0.columns = Int(UInt16.max) + 1 }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 6, layout: badLayout { $0.scale = .nan }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 7, layout: badLayout { $0.cellMetrics.widthPoints = .infinity }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 8, layout: badLayout { $0.cellMetrics.widthPoints = 1e20 }, palette: altP, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            .init(revision: 9, layout: makeLayout(cols: 90, rows: 25), palette: badPalette, scrollbackLines: 2_000, cursorStyle: .blinkUnderline, osc52Policy: .block),
            makeConfig(revision: 10, cols: 90, rows: 25, palette: altP, scrollbackLines: 999, cursorStyle: .blinkUnderline, osc52Policy: .block),
            makeConfig(revision: 11, cols: 90, rows: 25, palette: altP, scrollbackLines: 100_001, cursorStyle: .blinkUnderline, osc52Policy: .block)
        ]
        for invalid in invalids { await assertApply(f.core, invalid, equals: .invalid) }
        XCTAssertFalse(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 100); XCTAssertEqual(frame.palette.foreground, p1.foreground)
        XCTAssertEqual(frame.modes.cursorStyle, .steadyBlock); XCTAssertEqual(frame.scroll.scrollbackLimit, 5_000)

        // Revision 3 still valid (watermark unpoisoned); after detach -> .closed.
        await assertApply(f.core, makeConfig(revision: 3, cols: 110, rows: 32, palette: p1, scrollbackLines: 5_000, cursorStyle: .steadyBlock, osc52Policy: .confirmToast), equals: .applied)
        await f.core.detach()
        await assertApply(f.core, makeConfig(revision: 4, cols: 90, rows: 25), equals: .closed)
    }

    // MARK: - 2. High-Concurrency Coalescing (Last Valid Wins, Earlier Superseded)

    func testHighConcurrencyBurstCoalescesAndAppliesLastValid() async {
        let f = makeFixture(); f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        let queue = f.core.driver.parserQueue
        queue.suspend()
        var tasks: [(UInt64, Task<TerminalConfigurationResult, Never>)] = []
        for rev in UInt64(1)...20 {
            let cfg = makeConfig(
                revision: rev, cols: 80 + Int(rev), rows: 24 + Int(rev % 5),
                palette: makePalette(seed: UInt8(rev * 5)), scrollbackLines: 1_000 + Int(rev) * 200,
                cursorStyle: rev == 20 ? .steadyUnderline : .blinkBlock, osc52Policy: rev == 20 ? .block : .allow
            )
            tasks.append((rev, Task { @MainActor in await f.core.applyConfiguration(cfg) }))
        }
        let invalidTask = Task { @MainActor in await f.core.applyConfiguration(makeConfig(revision: 21, scrollbackLines: 500)) }
        let resumeTask = Task { @MainActor in queue.resume() }
        await resumeTask.value

        let invalidResult = await invalidTask.value; XCTAssertEqual(invalidResult, .invalid)
        for (rev, task) in tasks { let res = await task.value; XCTAssertEqual(res, rev == 20 ? .applied : .superseded) }
        await f.core.waitUntilParserIdle()
        var frame = TerminalRenderFrame()
        XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80); XCTAssertEqual(frame.rows, 24)
        XCTAssertEqual(frame.modes.cursorStyle, .steadyUnderline); XCTAssertEqual(frame.scroll.scrollbackLimit, 5_000)
        // Remote resize lane records latest layout synchronously on inputGate (independent of parserQueue),
        // so intermediate steps may dispatch while parserQueue is suspended, and the final resize converges to 100x24.
        await f.core.driver.writer.drain()
        let burstResizes = await sentResizes(f.fake)
        XCTAssertEqual(burstResizes.last, .init(cols: 100, rows: 24))
        XCTAssertLessThanOrEqual(burstResizes.count, 20)
        await f.core.detach()
    }

    // MARK: - 3. Resize & Full Configuration Interleaving + Hosted DECCOLM Disabled

    func testResizeAndFullConfigurationInterleaveAndDECCOLMDedupe() async {
        let replaySeg = makeOutputSegment("\u{1b}[?40h\u{1b}[?3h", kind: .replay, at: 0)
        let f = makeFixture(script: [
            .attached(makeTestAttachedInfo(replayFrom: 0, replayUntil: replaySeg.offsets.upperBound)),
            .controlChanged(Self.controllerControl),
            .output(replaySeg), .replayEnded(at: replaySeg.offsets.upperBound)
        ])
        f.core.start(); await f.demand.wait(count: 5); await f.core.waitUntilParserIdle()

        var frame = TerminalRenderFrame()
        XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80, "Hosted session disables DECCOLM unilateral resize")
        await assertResizes(f.fake, equals: [])

        // Local resize intent emits remote resize without unilaterally mutating local grid.
        f.core.resize(.init(cols: 96, rows: 28)); await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.gridSize, .init(cols: 80, rows: 24))
        await assertResizes(f.fake, equals: [.init(cols: 96, rows: 28)])
        XCTAssertTrue(f.callbacks.sizeChanges.isEmpty)

        // Full config (100x30 + ThemeB + scrollback 4000) + queued resize(120x40) merges without losing fields or regressing size.
        let themeB = makePalette(seed: 55)
        let queue = f.core.driver.parserQueue; queue.suspend()
        let fullTask = Task { @MainActor in
            await f.core.applyConfiguration(makeConfig(revision: 1, cols: 100, rows: 30, palette: themeB, scrollbackLines: 4_000))
        }
        let mergeAndResume = Task { @MainActor in f.core.resize(.init(cols: 120, rows: 40)); queue.resume() }
        await mergeAndResume.value
        let fullRes = await fullTask.value; XCTAssertEqual(fullRes, .applied)
        await f.core.waitUntilParserIdle()

        XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80); XCTAssertEqual(frame.rows, 24)
        XCTAssertEqual(frame.palette.foreground, themeB.foreground); XCTAssertEqual(frame.scroll.scrollbackLimit, 4_000)
        let resizes = await sentResizes(f.fake)
        XCTAssertEqual(resizes.last, .init(cols: 120, rows: 40))
        XCTAssertTrue(f.callbacks.sizeChanges.isEmpty)
        await f.core.detach()
    }

    // MARK: - 4. Metrics-Only Config Does Not Send PTY Resize & Updates Image Layout

    func testMetricsOnlyChangeSkipsPTYResizeAndRelayoutsImages() async throws {
        let imgSeq = "\u{1b}_Ga=T,f=32,s=64,v=64,i=9,p=1;\(Data(repeating: 0xFF, count: 64 * 64 * 4).base64EncodedString())\u{1b}\\"
        let f = makeFixture(script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment(imgSeq, kind: .live, at: 0))], provenance: .local)
        f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        let m2 = TerminalCellMetrics(widthPoints: 16, heightPoints: 32, scale: 2, baselinePoints: 8)
        await assertApply(f.core, makeConfig(revision: 1, cols: 80, rows: 24, cellMetrics: m2), equals: .applied)
        await f.core.waitUntilParserIdle(); await assertResizes(f.fake, equals: [])
        var frame = TerminalRenderFrame(); XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cellMetrics, m2)
        let placement = try XCTUnwrap(frame.images.visiblePlacements.first)
        XCTAssertEqual(placement.cols, 2); XCTAssertEqual(placement.rows, 1); await f.core.detach()
    }

    // MARK: - 5. OSC 52 Policy Switching & Replay / Synthetic / Restore Side-Effect Isolation

    func testOSC52PolicySwitchingAndHistoryIsolation() async {
        let osc52 = "\u{1b}]52;c;aGVsbG8=\u{07}"
        let replaySeg = makeOutputSegment(osc52, kind: .replay, at: 0)
        let synthSeg = makeSyntheticSegment(osc52, at: replaySeg.offsets.upperBound)
        let f = makeFixture(script: [.attached(makeTestAttachedInfo(replayFrom: 0, replayUntil: replaySeg.offsets.upperBound)), .output(replaySeg), .output(synthSeg), .replayEnded(at: replaySeg.offsets.upperBound)], osc52Policy: .confirmToast)
        f.core.start(); await f.demand.wait(count: 5); await f.core.waitUntilParserIdle()
        XCTAssertTrue(f.callbacks.clipboardRequests.isEmpty)
        var off = replaySeg.offsets.upperBound
        let l1 = makeOutputSegment(osc52, kind: .live, at: off); off = l1.offsets.upperBound
        await f.fake.inject(.output(l1)); await f.demand.wait(count: 6); await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.callbacks.clipboardRequests, [.init(data: Data("hello".utf8), requiresConfirmation: true)])
        await assertApply(f.core, makeConfig(revision: 1, osc52Policy: .block), equals: .applied)
        let l2 = makeOutputSegment(osc52, kind: .live, at: off); off = l2.offsets.upperBound
        await f.fake.inject(.output(l2)); await f.demand.wait(count: 7); await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.callbacks.clipboardRequests.count, 1)
        await assertApply(f.core, makeConfig(revision: 2, osc52Policy: .allow), equals: .applied)
        await f.fake.inject(.output(makeOutputSegment(osc52, kind: .live, at: off)))
        await f.demand.wait(count: 8); await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.callbacks.clipboardRequests, [.init(data: Data("hello".utf8), requiresConfirmation: true), .init(data: Data("hello".utf8), requiresConfirmation: false)])
        await assertResizes(f.fake, equals: []); await f.core.detach()
    }

    // MARK: - 6. Cold Restore Ordering & All Paths (historyOnly / unmanaged / corrupt / cancel / revoke)

    func testColdRestorePublishesArchivedSizeBeforeReconcilingPlatformConfig() async throws {
        let ctx = makeTestCheckpointContext()
        let seed = TerminalStateGuard(options: .init(cols: 60, rows: 12, scrollback: 2_000))
        var hist = ""; for i in 0..<40 { hist += String(format: "hist-%02d\r\n", i) }
        _ = seed.feed(Array(hist.utf8)[...]); _ = seed.scroll(.toLine(10)); _ = seed.drainEvents()
        let cp = makeCheckpoint(pty: "pty-cfg", offset: 100, gen: 2, ctx: ctx, cols: 60, rows: 12, state: try seed.serializeState())
        let replaySeg = makeOutputSegment("replay-line\r\n", kind: .replay, at: 100, shellGeneration: 2)
        let f = makeFixture(
            script: [
                .attached(makeTestAttachedInfo(ptySessionID: "pty-cfg", resumed: true, replayFrom: 100, replayUntil: replaySeg.offsets.upperBound, shellGeneration: 2)),
                .controlChanged(Self.controllerControl),
                .output(replaySeg), .replayEnded(at: replaySeg.offsets.upperBound)
            ],
            size: .init(cols: 80, rows: 24), restoring: cp, context: ctx
        )
        // Observe the first published external frame right after cold-restore publish succeeds
        // by pausing parserQueue at state publication so queued config reconciliation waits.
        let publishedGate = TestAsyncGate()
        let parserQueue = f.core.driver.parserQueue
        withObservationTracking { _ = f.core.state } onChange: {
            parserQueue.suspend()
            DispatchQueue.main.async { publishedGate.signal() }
        }
        let targetPalette = makePalette(seed: 70)
        let cfgTask = Task { @MainActor in
            await f.core.applyConfiguration(makeConfig(revision: 1, cols: 100, rows: 30, palette: targetPalette, scrollbackLines: 3_000))
        }
        let startTask = Task { @MainActor in f.core.start() }; await startTask.value

        await publishedGate.wait()
        XCTAssertEqual(f.core.state.link, .restored(checkpointDate: Self.t0))
        var firstFrame = TerminalRenderFrame()
        XCTAssertTrue(f.core.renderSource.copyFrame(into: &firstFrame))
        XCTAssertEqual(firstFrame.cols, 60); XCTAssertEqual(firstFrame.rows, 12)
        XCTAssertEqual(firstFrame.scroll.topLine, 10); XCTAssertTrue(firstFrame.scroll.isUserScrolling)
        XCTAssertEqual(renderFrameLines(firstFrame)[firstFrame.scroll.topLine - firstFrame.firstLineAbsoluteIndex], "hist-10")
        parserQueue.resume()

        let cfgRes = await cfgTask.value; XCTAssertEqual(cfgRes, .applied)
        await f.demand.wait(count: 5); await f.core.waitUntilParserIdle()
        var frame = TerminalRenderFrame(); XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 60); XCTAssertEqual(frame.rows, 12, "Archived grid stays intact until host emits outputSize")
        XCTAssertEqual(frame.palette.foreground, targetPalette.foreground); XCTAssertEqual(frame.scroll.scrollbackLimit, 3_000)
        await assertResizes(f.fake, equals: [.init(cols: 100, rows: 30)])
        await f.core.detach()
    }

    func testBlockedRestorePublishRevocationCancellationAndDeallocation() async throws {
        let ctx = makeTestCheckpointContext()
        let seed = TerminalStateGuard(options: .init(cols: 50, rows: 10, scrollback: 1_000))
        _ = seed.feed(Array("archived\r\n".utf8)[...]); let data = try seed.serializeState()

        // 1. Revocation while restore publication is blocked settles pending config .closed with zero leak.
        weak var weakRevCore: TerminalSessionCore?; weak var weakRevGate: TerminalSessionInputGate?; weak var weakRevGuard: TerminalStateGuard?
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let cp = makeCheckpoint(pty: "pty-brev", ctx: ctx, state: data); try await store.save(cp)
            let f = makeFixture(script: [], restoring: cp, context: ctx, store: store)
            weakRevCore = f.core; weakRevGate = f.core.driver.inputGate; weakRevGuard = f.core.stateGuard
            let ready = TestAsyncGate(); let release = DispatchSemaphore(value: 0)
            f.core.driver.setBeforePublishRestoreHookForTesting { ready.signal(); _ = release.wait(timeout: .now() + .seconds(10)) }
            let cfgTask = Task { @MainActor in await f.core.applyConfiguration(makeConfig(revision: 1, cols: 92, rows: 22)) }
            f.core.start(); await ready.wait()
            await store.removeAll(accountID: ctx.accountID)
            release.signal()
            let cfgRes = await cfgTask.value; XCTAssertEqual(cfgRes, .closed)
            await f.core.waitForRestoreTask(); await f.core.driver.writer.drain()
            let calls = await f.fake.calls; XCTAssertTrue(calls.isEmpty)
        }
        XCTAssertNil(weakRevCore); XCTAssertNil(weakRevGate); XCTAssertNil(weakRevGuard)

        // 2. Cancellation (detach) while restore publication is blocked settles pending config .closed with zero leak.
        weak var weakCanCore: TerminalSessionCore?; weak var weakCanGate: TerminalSessionInputGate?; weak var weakCanGuard: TerminalStateGuard?
        do {
            let f = makeFixture(script: [], restoring: makeCheckpoint(pty: "pty-bcan", ctx: ctx, state: data), context: ctx)
            weakCanCore = f.core; weakCanGate = f.core.driver.inputGate; weakCanGuard = f.core.stateGuard
            let ready = TestAsyncGate(); let release = DispatchSemaphore(value: 0)
            f.core.driver.setBeforePublishRestoreHookForTesting { ready.signal(); _ = release.wait(timeout: .now() + .seconds(10)) }
            let cfgTask = Task { @MainActor in await f.core.applyConfiguration(makeConfig(revision: 1, cols: 94, rows: 24)) }
            f.core.start(); await ready.wait()
            let detachTask = Task { @MainActor in await f.core.detach() }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
            XCTAssertTrue(f.core.restoreCancelledLock.withLock { $0 })
            release.signal()
            await detachTask.value
            let cfgRes = await cfgTask.value; XCTAssertEqual(cfgRes, .closed)
            await f.core.driver.writer.drain()
            let calls = await f.fake.calls; XCTAssertTrue(calls.isEmpty)
        }
        XCTAssertNil(weakCanCore); XCTAssertNil(weakCanGate); XCTAssertNil(weakCanGuard)

        // 3. Normal live session deallocates gate and stateGuard cleanly (no gate retain cycle).
        weak var weakLiveGate: TerminalSessionInputGate?; weak var weakLiveGuard: TerminalStateGuard?
        do {
            let f = makeFixture()
            weakLiveGate = f.core.driver.inputGate; weakLiveGuard = f.core.stateGuard
            f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
            await assertApply(f.core, makeConfig(revision: 1, cols: 90, rows: 25), equals: .applied)
            await f.core.detach(); await f.core.driver.writer.drain()
        }
        XCTAssertNil(weakLiveGate); XCTAssertNil(weakLiveGuard)
    }

    func testHistoryOnlyUnmanagedCorruptAndRevokedRestoreConfigurationPaths() async throws {
        let ctx = makeTestCheckpointContext()
        let seed = TerminalStateGuard(options: .init(cols: 50, rows: 10, scrollback: 1_000))
        _ = seed.feed(Array("archived\r\n".utf8)[...]); let data = try seed.serializeState()

        // 1. historyOnly (isInputClosed == true MUST still allow local configuration)
        let h = makeFixture(script: [], restoring: makeCheckpoint(pty: "pty-h", ctx: ctx, state: data), restorationMode: .historyOnly, context: ctx)
        XCTAssertTrue(h.core.driver.inputGate.isInputClosed)
        let hTask = Task { @MainActor in await h.core.applyConfiguration(makeConfig(revision: 1, cols: 90, rows: 20)) }
        h.core.start(); let hRes = await hTask.value; XCTAssertEqual(hRes, .applied); await h.core.waitUntilParserIdle()
        var frame = TerminalRenderFrame(); XCTAssertTrue(h.core.renderSource.copyFrame(into: &frame)); XCTAssertEqual(frame.cols, 90)
        let hCalls = await h.fake.calls; XCTAssertTrue(hCalls.isEmpty); await h.core.detach()
        await assertApply(h.core, makeConfig(revision: 2, cols: 92, rows: 22), equals: .closed)

        // 2. Unmanaged PTY
        let u = makeFixture(script: [], restoring: makeCheckpoint(pty: nil, offset: 0, gen: nil, ctx: ctx, state: data), context: ctx)
        let uTask = Task { @MainActor in await u.core.applyConfiguration(makeConfig(revision: 1, cols: 88, rows: 18)) }
        let uStart = Task { @MainActor in u.core.start() }; await uStart.value
        let uRes = await uTask.value; XCTAssertEqual(uRes, .applied)
        _ = await waitUntil(u.core) { if case .ended = $0.state.link { return true }; return false }
        await assertApply(u.core, makeConfig(revision: 2, cols: 92, rows: 20), equals: .closed)
        let uCalls = await u.fake.calls; XCTAssertTrue(uCalls.isEmpty)

        // 3. Corrupt checkpoint fallback (.automatic)
        let (corruptStore, _) = makeIsolatedCheckpointStore()
        let cpBad = makeCheckpoint(pty: "pty-bad", ctx: ctx, state: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        try await corruptStore.save(cpBad)
        let cf = makeFixture(
            script: [
                .attached(makeTestAttachedInfo(ptySessionID: "pty-bad", resumed: true, replayFrom: 0, replayUntil: 0)),
                .controlChanged(Self.controllerControl)
            ],
            restoring: cpBad, context: ctx, store: corruptStore
        )
        let cfTask = Task { @MainActor in await cf.core.applyConfiguration(makeConfig(revision: 1, cols: 94, rows: 22)) }
        let cfStart = Task { @MainActor in cf.core.start() }; await cfStart.value
        let cfRes = await cfTask.value; XCTAssertEqual(cfRes, .applied)
        await cf.demand.wait(count: 3); await cf.core.waitUntilParserIdle()
        await assertResizes(cf.fake, equals: [.init(cols: 94, rows: 22)]); await cf.core.detach()

        // 4. Cancel / detach before restore start
        let c = makeFixture(script: [], restoring: makeCheckpoint(pty: "pty-c", ctx: ctx, state: data), context: ctx)
        let cTask = Task { @MainActor in await c.core.applyConfiguration(makeConfig(revision: 1, cols: 95, rows: 22)) }
        await c.core.detach(); let cRes = await cTask.value; XCTAssertEqual(cRes, .closed)

        // 5. Revoked account before restore start
        let (revStore, _) = makeIsolatedCheckpointStore()
        let r = makeFixture(script: [], restoring: makeCheckpoint(pty: "pty-r", ctx: ctx, state: data), context: ctx, store: revStore)
        let rTask = Task { @MainActor in await r.core.applyConfiguration(makeConfig(revision: 1, cols: 95, rows: 22)) }
        await revStore.removeAll(accountID: ctx.accountID); let rRes = await rTask.value; XCTAssertEqual(rRes, .closed)
    }

    // MARK: - 7. Remote Resize Admission (Replay / Offline / Reconnect / Stale Attachment)

    func testRemoteResizeAdmissionBlocksReplayOfflineAndSyncsOnReconnect() async {
        let replaySeg = makeOutputSegment("hist\r\n", kind: .replay, at: 0)
        let f = makeFixture(script: [
            .attached(makeTestAttachedInfo(sessionID: "s1", replayFrom: 0, replayUntil: replaySeg.offsets.upperBound)),
            .controlChanged(Self.controllerControl)
        ])
        f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [])
        await assertApply(f.core, makeConfig(revision: 1, cols: 96, rows: 28), equals: .applied)
        await f.core.waitUntilParserIdle(); await assertResizes(f.fake, equals: [])
        await f.fake.inject(.output(replaySeg)); await f.fake.inject(.replayEnded(at: replaySeg.offsets.upperBound))
        await f.demand.wait(count: 5); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [.init(cols: 96, rows: 28)])
        await f.fake.inject(.reconnecting(attempt: 1, retryInSeconds: 2)); await f.demand.wait(count: 6); await f.core.waitUntilParserIdle()
        await assertApply(f.core, makeConfig(revision: 2, cols: 112, rows: 34), equals: .applied)
        await f.core.waitUntilParserIdle(); await assertResizes(f.fake, equals: [.init(cols: 96, rows: 28)])
        await f.fake.inject(.reconnected); await f.demand.wait(count: 7); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [.init(cols: 96, rows: 28), .init(cols: 112, rows: 34)])
        // Offline config -> switch PTY (.attached advances attachEpoch, unwritable until controlChanged): old target MUST NOT be sent to unwritable new PTY.
        await f.fake.inject(.reconnecting(attempt: 1, retryInSeconds: 2)); await f.demand.wait(count: 8); await f.core.waitUntilParserIdle()
        await assertApply(f.core, makeConfig(revision: 3, cols: 124, rows: 38), equals: .applied); await f.core.waitUntilParserIdle()
        await f.fake.inject(.attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "p2", replacedSession: true)))
        await f.demand.wait(count: 9); await f.core.waitUntilParserIdle()
        await assertResizes(f.fake, equals: [.init(cols: 96, rows: 28), .init(cols: 112, rows: 34)]); await f.core.detach()
        // Unbound pre-attach intent binds only to first attachment; crossing past first attachment without write grant sends zero resizes.
        for suspendParser in [false, true] {
            let u = makeFixture(script: []); u.core.start(); await u.demand.wait(count: 1); await u.core.waitUntilParserIdle()
            await assertApply(u.core, makeConfig(revision: 1, cols: 91, rows: 21), equals: .applied)
            if suspendParser { u.core.driver.parserQueue.suspend() }
            await u.fake.inject(.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "p1", replayFrom: 0, replayUntil: suspendParser ? 0 : 4)))
            if !suspendParser { await u.demand.wait(count: 2); await u.core.waitUntilParserIdle() }
            await u.fake.inject(.attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "p2", replacedSession: true)))
            await u.demand.wait(count: 3); if suspendParser { u.core.driver.parserQueue.resume() }
            await u.core.waitUntilParserIdle(); await assertResizes(u.fake, equals: []); await u.core.detach()
        }
    }

    func testWriterDropsStaleAttachmentResizeOnRevalidation() async {
        final class BlockingFirstResizeTransport: TerminalPTYTransport {
            let fake: FakeTerminalPTYTransport; let enteredFirst = TestAsyncGate(); let releaseFirst = TestAsyncGate()
            private let count = OSAllocatedUnfairLock(initialState: 0)
            init(_ fake: FakeTerminalPTYTransport) { self.fake = fake }
            nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
            func start(_ i: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(i, permit: permit) }
            func write(_ d: Data, token: TerminalWriteToken) async { await fake.write(d, token: token) }
            func writeImmediately(_ d: Data, forSessionID s: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(d, forSessionID: s, token: token) }
            func claimControl(forSessionID s: String, expectedGeneration g: UInt64, expectedReplayLeg l: UInt64, expectedArbitrationEpoch e: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool { await fake.claimControl(forSessionID: s, expectedGeneration: g, expectedReplayLeg: l, expectedArbitrationEpoch: e, size: size, isCurrent: isCurrent) }
            @discardableResult
            func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
                let idx = count.withLock { c -> Int in c += 1; return c }; let sent = await fake.resize(size, token: token)
                if idx == 1 { enteredFirst.signal(); await releaseFirst.wait() }
                return sent
            }
            func reconnectNow() async { await fake.reconnectNow() }; func detach() async { await fake.detach() }; func close() async { await fake.close() }
        }
        let demand = DemandLatch(); let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "p1")), .controlChanged(Self.controllerControl)], onDemand: { demand.signal() })
        let blocking = BlockingFirstResizeTransport(fake)
        let core = TerminalSessionCore(transport: blocking, appearance: makeIsolatedAppearance(), checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .zero)
        core.start(); await demand.wait(count: 3); await core.waitUntilParserIdle()
        await assertApply(core, makeConfig(revision: 1, cols: 90, rows: 25), equals: .applied); await blocking.enteredFirst.wait()
        await assertApply(core, makeConfig(revision: 2, cols: 105, rows: 32), equals: .applied)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "p2", replacedSession: true))); await demand.wait(count: 4)
        blocking.releaseFirst.signal(); await core.waitUntilParserIdle(); await assertResizes(fake, equals: [.init(cols: 90, rows: 25)])
        await fake.inject(.controlChanged(Self.controllerControl)); await demand.wait(count: 5); await core.waitUntilParserIdle()
        await assertApply(core, makeConfig(revision: 3, cols: 115, rows: 36), equals: .applied); await core.waitUntilParserIdle()
        let resizesAfterPromotion = await sentResizes(fake)
        XCTAssertEqual(resizesAfterPromotion.first, .init(cols: 90, rows: 25)); XCTAssertEqual(resizesAfterPromotion.last, .init(cols: 115, rows: 36)); await core.detach()
    }

    // MARK: - 8. Runtime Scrollback Shrink in Core & Concurrent Parsing/Config/Copy

    func testRuntimeScrollbackShrinkInvalidatesSearchAndSelectionWithoutAdvancingScrollRevision() async {
        var text = ""; for i in 0..<1_500 { text += String(format: "line-%04d\r\n", i) }
        let f = makeFixture(script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment(text, kind: .live, at: 0))], size: .init(cols: 24, rows: 6))
        f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        f.core.scroll(.toLine(50)); f.core.select(.range(TerminalSelectionRange(startRow: 50, startCol: 0, endRow: 51, endCol: 9)))
        let summary = await f.core.search(TerminalSearchQuery(text: "line-0050", caseSensitive: true)); XCTAssertEqual(summary.status, .ready)
        let scrollRevBefore = f.core.scrollRevision
        await assertApply(f.core, makeConfig(revision: 1, cols: 24, rows: 6, scrollbackLines: 1_000), equals: .applied)
        XCTAssertEqual(f.core.scrollRevision, scrollRevBefore); XCTAssertEqual(f.core.state.scroll.scrollbackLimit, 1_000)
        XCTAssertEqual(f.core.state.scroll.topLine, 0); XCTAssertTrue(f.core.state.scroll.isUserScrolling)
        let moved = await f.core.moveSearch(.next, generation: summary.generation); XCTAssertEqual(moved.status, .stale)
        var frame = TerminalRenderFrame(); XCTAssertTrue(f.core.renderSource.copyFrame(into: &frame))
        XCTAssertNil(frame.selection); XCTAssertTrue(frame.searchHighlights.isEmpty); await f.core.detach()
    }

    func testConcurrentParsingConfigurationAndRenderCopyIsRaceFree() async {
        let f = makeFixture(); f.core.start(); await f.demand.wait(count: 3); await f.core.waitUntilParserIdle()
        let source = f.core.renderSource
        let reader = Task.detached {
            var frame = TerminalRenderFrame()
            for _ in 0..<150 {
                _ = source.copyFrame(into: &frame)
                if frame.cols > 0 { XCTAssertEqual(frame.palette.ansi.count, 256); XCTAssertTrue(frame.lines.allSatisfy { $0.cells.count == frame.cols }) }
            }
        }
        var offset: UInt64 = 0
        for step in UInt64(1)...15 {
            let chunk = makeOutputSegment("stream-\(step)\r\n\u{1b}]4;2;#102030\u{7}", kind: .live, at: offset); offset = chunk.offsets.upperBound
            await f.fake.inject(.output(chunk))
            let res = await f.core.applyConfiguration(makeConfig(revision: step, cols: 60 + Int(step % 4) * 10, rows: 18 + Int(step % 3) * 4, palette: makePalette(seed: UInt8(step * 11)), scrollbackLines: 1_000 + Int(step % 3) * 500, cursorStyle: step.isMultiple(of: 2) ? .steadyBar : .blinkBlock, osc52Policy: step.isMultiple(of: 2) ? .confirmToast : .allow))
            XCTAssertTrue(res == .applied || res == .unchanged)
        }
        await reader.value; await f.core.waitUntilParserIdle(); await f.core.detach()
    }
}
#endif
