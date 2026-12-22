#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalColdRestoreTests: XCTestCase {
    private final class WeakCoreBox: @unchecked Sendable {
        private struct Storage { weak var core: TerminalSessionCore? }
        private let lock = OSAllocatedUnfairLock(initialState: Storage())
        func set(_ core: TerminalSessionCore) { lock.withLock { $0.core = core } }
        func get() -> TerminalSessionCore? { lock.withLock { $0.core } }
    }

    private static let row0 = TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80)
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_100)

    private func serializeScreen(_ payload: String, size: TerminalSize = .init(cols: 80, rows: 24)) throws -> Data {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: size.cols, rows: size.rows, scrollback: 2_000))
        if !payload.isEmpty { _ = guardState.feed(Array(payload.utf8)[...]) }
        _ = guardState.drainEvents()
        return try guardState.serializeState()
    }

    private func makeCheckpoint(
        id: UUID = UUID(), ptySessionID: String? = "pty-restore", streamOffset: UInt64 = 120,
        shellGeneration: UInt64? = 2, context: TestCheckpointSpec = makeTestCheckpointContext(),
        size: TerminalSize = .init(cols: 80, rows: 24), payload: String = "Restored-Line",
        stateOverride: Data? = nil, title: String = "SavedTitle", workingDirectory: String? = "/srv/work",
        savedAt: Date = TerminalColdRestoreTests.t0
    ) throws -> TerminalCheckpoint {
        let state = try stateOverride ?? serializeScreen(payload, size: size)
        return TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: context.accountID, hostNodeID: context.hostNodeID,
            cols: size.cols, rows: size.rows, state: state,
            title: title, workingDirectory: workingDirectory, savedAt: savedAt
        )
    }

    private func makeCore(
        id: UUID = UUID(), transport: any TerminalPTYTransport, store: TerminalCheckpointStore = makeIsolatedCheckpointStore().store,
        context: TestCheckpointSpec? = makeTestCheckpointContext(), hosting: TerminalHosting = .localDaemon,
        restoring cp: TerminalCheckpoint? = nil, opening: AirTTYTerminalOpenIntent = .new,
        callbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: any TerminalSessionScheduling = ManualTerminalSessionScheduler()
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(), checkpoints: store,
            checkpointing: context?.signedIn(to: store), hostingResolver: TestHostingResolver(hosting), restoring: cp,
            opening: opening, initialSize: .init(cols: 80, rows: 24),
            platformCallbacks: callbacks, scheduler: scheduler
        )
    }

    private func waitEnded(_ session: TerminalSessionCore) async -> (Int32?, AirTTYConnError?)? {
        let ok = await waitUntil(session) {
            if case .ended = $0.state.link { return true }
            return false
        }
        guard ok, case .ended(let code, let error) = session.state.link else { return nil }
        return (code, error)
    }

    // MARK: - Cold Restore Ordering, Intent & Unmanaged / Corrupt / Missing

    func testRestorePublishesScreenBeforeTransportStart() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(
            ptySessionID: "pty-r1", streamOffset: 1234, shellGeneration: 3, context: ctx,
            payload: "Restored-Line-0\r\nRestored-Line-1", title: "MyTitle", workingDirectory: "/srv/work"
        )
        let box = WeakCoreBox(); let verified = TestAsyncGate(); let demand = DemandLatch()
        let info = makeTestAttachedInfo(
            sessionID: "s-r1", ptySessionID: "pty-r1", resumed: true, replayFrom: 1234, replayUntil: 1234, shellGeneration: 3
        )
        let fake = FakeTerminalPTYTransport(script: [.attached(info)], onDemand: { demand.signal() }, onStart: { _ in
            await MainActor.run {
                guard let core = box.get() else { XCTFail("missing core"); return }
                XCTAssertEqual(core.state.link, .restored(checkpointDate: Self.t0))
                XCTAssertEqual(core.state.title, "MyTitle")
                XCTAssertEqual(core.state.workingDirectory, "/srv/work")
                XCTAssertEqual(core.metrics.parsedOffset, 1234)
                XCTAssertEqual(core.metrics.parsedShellGeneration, 3)
                XCTAssertNil(core.metrics.writableShellGeneration)
                XCTAssertEqual(core.state.checkpoint.lastSavedAt, Self.t0)
                var frame = TerminalRenderFrame()
                XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
                let lines = renderFrameLines(frame)
                XCTAssertEqual(lines.first, "Restored-Line-0")
                XCTAssertEqual(lines.dropFirst().first, "Restored-Line-1")
                verified.signal()
            }
        })
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp)
        box.set(core)
        core.start()
        await verified.wait()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.link, .attached(info))
        XCTAssertEqual(core.metrics.writableShellGeneration, 3)
        await core.detach()
    }

    func testColdRestoreRequestsObserveWithoutLease() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(ptySessionID: "pty-obs", streamOffset: 777, shellGeneration: 4, context: ctx)
        let started = TestAsyncGate()
        let recorded = OSAllocatedUnfairLock<AirTTYTerminalOpenIntent?>(initialState: nil)
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(
            ptySessionID: "pty-obs", resumed: true, replayFrom: 777, replayUntil: 777, shellGeneration: 4
        ))], onStart: { intent in
            recorded.withLock { $0 = intent }
            started.signal()
        })
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp)
        core.start()
        await started.wait()
        XCTAssertEqual(recorded.withLock { $0 }, .restore(AirTTYPTYResume(
            ptySessionID: "pty-obs", resumeOffset: 777, attachIntent: .observe, controlLease: nil
        )))
        XCTAssertEqual(core.state.controlRole, .observer)
        XCTAssertNil(core.state.controlState)
        await core.detach()
    }

    func testNoCheckpointHonorsExplicitOpeningIntent() async {
        let explicit = AirTTYTerminalOpenIntent.restore(AirTTYPTYResume(
            ptySessionID: "pty-list", resumeOffset: 0, attachIntent: .observe, controlLease: nil
        ))
        for intent in [AirTTYTerminalOpenIntent.new, explicit] {
            let started = TestAsyncGate()
            let got = OSAllocatedUnfairLock<AirTTYTerminalOpenIntent?>(initialState: nil)
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-list"))],
                onStart: { captured in got.withLock { $0 = captured }; started.signal() }
            )
            let core = makeCore(transport: fake, context: nil, restoring: nil, opening: intent)
            core.start()
            await started.wait()
            XCTAssertEqual(got.withLock { $0 }, intent)
            await core.detach()
        }
    }

    func testValidUnmanagedCheckpointNeverStartsTransport() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(
            ptySessionID: nil, streamOffset: 0, shellGeneration: nil, context: ctx,
            payload: "\u{1b}[?2026hUnmanagedScreen"
        )
        let fake = FakeTerminalPTYTransport()
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, hosting: .inProcess, restoring: cp)
        core.start()
        let ended = await waitEnded(core)
        XCTAssertEqual(ended?.0, nil)
        XCTAssertNil(ended?.1)
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(renderFrameLines(frame).contains(where: { $0.contains("UnmanagedScreen") }))
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, Self.t0)
    }

    func testCorruptOpaqueStateRestoresSamePTYFromZero() async throws {
        let ctx = makeTestCheckpointContext()
        let (store, _) = makeIsolatedCheckpointStore()
        let id = UUID()
        let corrupt = try makeCheckpoint(
            id: id, ptySessionID: "pty-corrupt", streamOffset: 900, shellGeneration: 5, context: ctx,
            stateOverride: Data([0xDE, 0xAD, 0xBE, 0xEF]), title: "StaleTitle", workingDirectory: "/stale"
        )
        try await store.save(corrupt)

        let started = TestAsyncGate()
        let gotIntent = OSAllocatedUnfairLock<AirTTYTerminalOpenIntent?>(initialState: nil)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-corrupt", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 5))],
            onDemand: { demand.signal() },
            onStart: { intent in gotIntent.withLock { $0 = intent }; started.signal() }
        )
        let core = makeCore(id: id, transport: fake, store: store, context: ctx, restoring: corrupt)
        core.start()
        await started.wait()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()
        XCTAssertEqual(gotIntent.withLock { $0 }, .restore(AirTTYPTYResume(
            ptySessionID: "pty-corrupt", resumeOffset: 0, attachIntent: .observe, controlLease: nil
        )))
        let onDiskAfterCorrupt = await store.load(sessionID: id)
        XCTAssertNil(onDiskAfterCorrupt, "corrupt file must be deleted")
        XCTAssertEqual(core.metrics.parsedOffset, 0)
        XCTAssertNil(core.metrics.parsedShellGeneration)
        XCTAssertEqual(core.state.title, "")
        XCTAssertNil(core.state.workingDirectory)
        XCTAssertNil(core.state.checkpoint.lastSavedAt)
        await core.detach()

        // Concurrent newer valid checkpoint must NOT be deleted when stale corrupt copy fails restore!
        let (store2, _) = makeIsolatedCheckpointStore()
        let newer = try makeCheckpoint(
            id: id, ptySessionID: "pty-corrupt", streamOffset: 1000, shellGeneration: 5, context: ctx,
            payload: "ValidNewer", savedAt: Self.t0.addingTimeInterval(60)
        )
        try await store2.save(corrupt)
        let access = try store2.fixtureAccess(ctx.accountID, ctx.hostNodeID)
        let loaded = try await store2.load(sessionID: id, using: access)
        let read = try XCTUnwrap(loaded)
        try await store2.save(newer)
        let fake2 = FakeTerminalPTYTransport()
        let core2 = TerminalSessionCore(id: id, transport: fake2, appearance: makeIsolatedAppearance(),
            checkpoints: store2, checkpointing: ctx.signedIn(to: store2), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read, initialSize: .init(cols: 80, rows: 24))
        core2.start()
        await core2.waitForRestoreTask()
        let calls = await fake2.calls
        XCTAssertTrue(calls.isEmpty, "stale read must not launch fallback")
        let preserved = await store2.load(sessionID: id)
        XCTAssertEqual(preserved, newer, "corrupt cleanup must not delete newer valid checkpoint")
        await core2.detach()
    }

    func testCorruptUnmanagedCheckpointUsesOpeningIntent() async throws {
        let ctx = makeTestCheckpointContext()
        let (store, _) = makeIsolatedCheckpointStore()
        let corrupt = try makeCheckpoint(
            ptySessionID: nil, streamOffset: 0, shellGeneration: nil, context: ctx,
            stateOverride: Data([0x01, 0x02, 0x03])
        )
        try await store.save(corrupt)
        let started = TestAsyncGate()
        let gotIntent = OSAllocatedUnfairLock<AirTTYTerminalOpenIntent?>(initialState: nil)
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo())],
            onStart: { intent in gotIntent.withLock { $0 = intent }; started.signal() }
        )
        let core = makeCore(id: corrupt.sessionID, transport: fake, store: store, context: ctx, restoring: corrupt, opening: .new)
        core.start()
        await started.wait()
        XCTAssertEqual(gotIntent.withLock { $0 }, .new)
        let deleted = await store.load(sessionID: corrupt.sessionID)
        XCTAssertNil(deleted)
        await core.detach()
    }

    func testMissingHostedSessionEndsWithoutNewShell() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(ptySessionID: "pty-gone", streamOffset: 50, shellGeneration: 1, context: ctx, payload: "Before404")
        let notFound = AirTTYConnError(code: .sessionNotFound, message: "missing", retryable: false, stage: .channel)
        let fake = FakeTerminalPTYTransport(script: [.ended(exitCode: nil, error: notFound)])
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp)
        core.start()
        let ended = await waitEnded(core)
        XCTAssertNil(ended?.0)
        XCTAssertEqual(ended?.1, notFound)
        let text = await core.screenText(range: Self.row0)
        XCTAssertEqual(text, "Before404")
        let starts = await fake.calls.filter { if case .start = $0 { return true }; return false }
        XCTAssertEqual(starts.count, 1)
    }

    func testRepeatedStartAndCancelledRestoreDoNotOpenTwice() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(ptySessionID: "pty-once", streamOffset: 10, shellGeneration: 1, context: ctx)
        let started = TestAsyncGate()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-once", resumed: true, replayFrom: 10, replayUntil: 10))],
            onStart: { _ in started.signal() }
        )
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp)
        core.start(); core.start(); core.start()
        await started.wait()
        await core.waitUntilParserIdle()
        let starts = await fake.calls.filter { if case .start = $0 { return true }; return false }
        XCTAssertEqual(starts.count, 1)
        await core.detach()

        // Cancel restore prep immediately via detach() and forget(.historyOnly): zero transport.start, zero hang.
        for action in ["detach", "forget"] {
            let f = FakeTerminalPTYTransport()
            let c = makeCore(id: cp.sessionID, transport: f, context: ctx, restoring: cp)
            c.start()
            switch action {
            case "detach": await c.detach()
            default: _ = await c.forget(.historyOnly)
            }
            let cStarts = await f.calls.filter { if case .start = $0 { return true }; return false }
            XCTAssertTrue(cStarts.isEmpty, "cancelled restore (\(action)) must not launch transport")
            if case .ended = c.state.link {} else { XCTFail("expected .ended after \(action)") }
        }

        // Unattached close(expecting:) during restore returns .targetChanged with zero transport.close.
        let foreignID = try await makeProbeAttachmentIdentity()
        let fClose = FakeTerminalPTYTransport()
        let cClose = makeCore(id: cp.sessionID, transport: fClose, context: ctx, restoring: cp)
        cClose.start()
        let closeOutcome = await cClose.close(expecting: foreignID)
        XCTAssertEqual(closeOutcome, .targetChanged)
        let closeCalls = await fClose.calls.filter { $0 == .close }
        XCTAssertTrue(closeCalls.isEmpty)
        await cClose.detach()
    }

    // MARK: - Parser Continuation, DEC 2026, Plugin Metadata & Side-Effect Isolation

    func testRestorePreservesPartialParserContinuation() async throws {
        let ctx = makeTestCheckpointContext()
        let cases: [(label: String, first: Data, second: Data, check: @MainActor (TerminalSessionCore) async -> Void)] = [
            ("UTF8", Data([0xE4, 0xBD]), Data([0xA0]), { c in
                let text = await c.screenText(range: Self.row0); XCTAssertEqual(text, "你")
            }),
            ("CSI", Data("\u{1b}[3".utf8), Data("1mRED".utf8), { c in
                let text = await c.screenText(range: Self.row0); XCTAssertEqual(text, "RED")
            }),
            ("OSC", Data("\u{1b}]2;Half".utf8), Data("Title\u{07}".utf8), { c in
                XCTAssertEqual(c.state.title, "HalfTitle")
            }),
            ("DCS", Data("\u{1b}P".utf8), Data("ignored\u{1b}\\AFTER_DCS".utf8), { c in
                let text = await c.screenText(range: Self.row0); XCTAssertEqual(text, "AFTER_DCS")
            }),
            ("APC", Data("\u{1b}_".utf8), Data("ignored\u{1b}\\AFTER_APC".utf8), { c in
                let text = await c.screenText(range: Self.row0); XCTAssertEqual(text, "AFTER_APC")
            })
        ]

        for entry in cases {
            let (store, _) = makeIsolatedCheckpointStore()
            let id = UUID()
            let d1 = DemandLatch()
            let seg1 = AirTTYTerminalOutput(bytes: entry.first, kind: .live, offsets: 0..<UInt64(entry.first.count), shellGeneration: 1)
            let fake1 = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-cont")), .output(seg1)],
                onDemand: { d1.signal() }
            )
            let s1 = makeCore(id: id, transport: fake1, store: store, context: ctx)
            s1.start(); await d1.wait(count: 3); await s1.waitUntilParserIdle()
            await s1.saveCheckpoint()
            await s1.detach()

            let loadedRaw = await store.load(sessionID: id)
            let loaded = try XCTUnwrap(loadedRaw, "missing saved checkpoint for \(entry.label)")
            let d2 = DemandLatch()
            let startOff = seg1.offsets.upperBound
            let seg2 = AirTTYTerminalOutput(
                bytes: entry.second, kind: .live, offsets: startOff..<(startOff + UInt64(entry.second.count)), shellGeneration: 1
            )
            let fake2 = FakeTerminalPTYTransport(
                script: [
                    .attached(makeTestAttachedInfo(ptySessionID: "pty-cont", resumed: true, replayFrom: startOff, replayUntil: startOff)),
                    .output(seg2)
                ],
                onDemand: { d2.signal() }
            )
            let s2 = makeCore(id: id, transport: fake2, store: store, context: ctx, restoring: loaded)
            s2.start(); await d2.wait(count: 3); await s2.waitUntilParserIdle()
            await entry.check(s2)
            await s2.detach()
        }
    }

    func testRestoredDEC2026ExpiresWithoutFurtherOutput() async throws {
        let ctx = makeTestCheckpointContext()
        let cp = try makeCheckpoint(ptySessionID: "pty-dec", streamOffset: 30, shellGeneration: 1, context: ctx, payload: "\u{1b}[?2026hSyncRestored")

        // (a) Timer expires with zero further output after restore.
        let sched = ManualTerminalSessionScheduler(); let started = TestAsyncGate()
        let fakeA = FakeTerminalPTYTransport(script: [], onStart: { _ in started.signal() })
        let coreA = makeCore(id: cp.sessionID, transport: fakeA, context: ctx, restoring: cp, scheduler: sched)
        coreA.start(); await started.wait()
        var frameA = TerminalRenderFrame()
        XCTAssertFalse(coreA.renderSource.copyFrame(into: &frameA))
        let deadline = coreA.stateGuard.synchronizedOutputDeadline ?? (sched.now + .milliseconds(200))
        await sched.advance(to: deadline + .milliseconds(10))
        await coreA.waitUntilParserIdle()
        XCTAssertTrue(coreA.renderSource.copyFrame(into: &frameA))
        XCTAssertTrue(renderFrameLines(frameA).contains(where: { $0.contains("SyncRestored") }))
        await coreA.detach()

        // (b) Immediate .ended expires DEC 2026 so final restored frame is copyable.
        let fakeB = FakeTerminalPTYTransport(script: [.ended(exitCode: nil, error: AirTTYConnError(code: .sessionNotFound, message: "gone"))])
        let coreB = makeCore(id: cp.sessionID, transport: fakeB, context: ctx, restoring: cp)
        coreB.start()
        _ = await waitEnded(coreB)
        var frameB = TerminalRenderFrame()
        XCTAssertTrue(coreB.renderSource.copyFrame(into: &frameB))
        XCTAssertTrue(renderFrameLines(frameB).contains(where: { $0.contains("SyncRestored") }))
    }

    func testRestoredPluginMetadataSurvivesUnrelatedOutput() async throws {
        let ctx = makeTestCheckpointContext(); let sched = ManualTerminalSessionScheduler(); let demand = DemandLatch()
        let cp = try makeCheckpoint(
            ptySessionID: "pty-meta", streamOffset: 100, shellGeneration: 1, context: ctx,
            title: "Build Runner", workingDirectory: "/srv/repo"
        )
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(ptySessionID: "pty-meta", resumed: true, replayFrom: 100, replayUntil: 100)),
            .output(makeOutputSegment("compiling...\r\n", kind: .live, at: 100))
        ], onDemand: { demand.signal() })
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp, scheduler: sched)
        core.start(); await demand.wait(count: 3); await core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: sched, session: core, by: .milliseconds(500))
        await advanceAndSettle(scheduler: sched, session: core, by: .milliseconds(1_500))
        XCTAssertEqual(core.state.title, "Build Runner")
        XCTAssertEqual(core.state.workingDirectory, "/srv/repo")
        await core.detach()
    }

    func testRestoreDoesNotEmitExternalSideEffects() async throws {
        let ctx = makeTestCheckpointContext(); let sched = ManualTerminalSessionScheduler()
        let demand = DemandLatch(); let callbacks = RecordedPlatformCallbacks()
        let noisy = "\u{1b}[c\u{1b}[6n\u{1b}]52;c;aGVsbG8=\u{07}\u{1b}]9;alert\u{07}\u{1b}]777;notify;T;B\u{07}\u{07}\u{1b}[?3h"
            + "You've hit your limit\r\nPermission required\r\n1. Yes\r\n2. No"
        let cp = try makeCheckpoint(ptySessionID: "pty-fx", streamOffset: 200, shellGeneration: 1, context: ctx, payload: noisy)
        let replaySeg = makeOutputSegment(noisy, kind: .replay, at: 200)
        let gapAt = replaySeg.offsets.upperBound + 50
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(ptySessionID: "pty-fx", resumed: true, replayFrom: 200, replayUntil: gapAt)),
            .output(replaySeg),
            .streamGap(resumeAt: gapAt),
            .output(makeSyntheticSegment(noisy, at: gapAt)),
            .replayEnded(at: gapAt)
        ], onDemand: { demand.signal() })
        let core = makeCore(
            id: cp.sessionID, transport: fake, context: ctx, restoring: cp,
            callbacks: callbacks.callbacks, scheduler: sched
        )
        core.start(); await demand.wait(count: 6); await core.waitUntilParserIdle()
        for step in [Duration.milliseconds(300), .milliseconds(1_500), .milliseconds(4_000)] {
            await advanceAndSettle(scheduler: sched, session: core, by: step)
        }
        let calls = await fake.calls
        XCTAssertTrue(calls.allSatisfy { if case .start = $0 { return true }; return false })
        XCTAssertTrue(callbacks.clipboardCopies.isEmpty)
        XCTAssertTrue(callbacks.notifications.isEmpty)
        XCTAssertTrue(callbacks.sizeChanges.isEmpty)
        XCTAssertEqual(core.state.bellCount, 0)
        XCTAssertNil(core.state.approvalHint)
        XCTAssertNil(core.state.quotaHint)
        await core.detach()
    }

    func testRestoredHintBaselineAllowsOnlyNewLiveHints() async throws {
        let ctx = makeTestCheckpointContext(); let sched = ManualTerminalSessionScheduler(); let demand = DemandLatch()
        let cp = try makeCheckpoint(
            ptySessionID: "pty-hint", streamOffset: 50, shellGeneration: 1, context: ctx,
            payload: "You've hit your limit\r\n1. Yes"
        )
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(ptySessionID: "pty-hint", resumed: true, replayFrom: 50, replayUntil: 50))
        ], onDemand: { demand.signal() })
        let core = makeCore(id: cp.sessionID, transport: fake, context: ctx, restoring: cp, scheduler: sched)
        core.start(); var req = 2; var off: UInt64 = 50
        await demand.wait(count: req); await core.waitUntilParserIdle()
        func live(_ text: String) async {
            let seg = makeOutputSegment(text, kind: .live, at: off); off = seg.offsets.upperBound; req += 1
            await fake.inject(.output(seg)); await demand.wait(count: req); await core.waitUntilParserIdle()
            await advanceAndSettle(scheduler: sched, session: core, by: .milliseconds(300))
        }
        await live("\u{1b}[32m"); await live("\u{1b}[20;1Hunrelated")
        XCTAssertNil(core.state.approvalHint); XCTAssertNil(core.state.quotaHint)
        await live("\u{1b}[2;6H\r\n2. No")
        XCTAssertEqual(core.state.approvalHint?.summary, "AI 工具执行待拍板")
        XCTAssertNil(core.state.quotaHint)
        await live("\u{1b}[2J\u{1b}[H"); await live("You've hit your limit")
        XCTAssertEqual(core.state.quotaHint?.text, "You've hit your limit")
        await core.detach()
    }
}
#endif
