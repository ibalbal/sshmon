#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointControlLeaseTests: XCTestCase {
    private func cleanup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { XCTFail("Failed to remove test directory: \(error)") }
    }

    private func screenState(_ text: String = "screen") throws -> Data {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))
        _ = guardState.feed(Array(text.utf8)[...])
        _ = guardState.drainEvents()
        return try guardState.serializeState()
    }

    private func makeCore(
        id: UUID = UUID(),
        transport: FakeTerminalPTYTransport,
        store: TerminalCheckpointStore,
        context: TestCheckpointSpec = makeTestCheckpointContext(),
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        restoring: TerminalCheckpoint? = nil,
        opening: AirTTYTerminalOpenIntent = .new
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(), checkpoints: store,
            checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: restoring, opening: opening, initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler, framePublishInterval: .zero
        )
    }

    func testLeaseRoundTripAndEmptyLeaseRejected() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        defer { cleanup(dir) }
        let context = makeTestCheckpointContext()
        let id = UUID()
        let savedAt = Date(timeIntervalSinceReferenceDate: 50)
        let withLease = TerminalCheckpoint(
            sessionID: id, ptySessionID: "pty-lease", streamOffset: 40, shellGeneration: 2,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState(), title: "leased", workingDirectory: nil, savedAt: savedAt, controlLease: "lease-kept"
        )
        let resume = AirTTYPTYControlState.resume(
            ptySessionID: "pty-lease", resumeOffset: 0, archive: withLease, confirmed: nil
        )
        XCTAssertEqual(resume.screen, withLease)
        XCTAssertEqual(resume.resume, AirTTYPTYResume(
            ptySessionID: "pty-lease", resumeOffset: 40, attachIntent: .auto, controlLease: "lease-kept"
        ))
        try await store.save(withLease)
        let loaded = await store.load(sessionID: id)
        XCTAssertEqual(loaded, withLease)

        let observer = TerminalCheckpoint(
            sessionID: id, ptySessionID: "pty-lease", streamOffset: 40, shellGeneration: 2,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState(), title: "watch", workingDirectory: nil, savedAt: savedAt
        )
        XCTAssertNil(observer.controlLease)
        let watching = AirTTYPTYControlState.resume(
            ptySessionID: "pty-lease", resumeOffset: 0, archive: observer, confirmed: nil
        )
        XCTAssertEqual(watching.resume.attachIntent, .observe)
        XCTAssertNil(watching.resume.controlLease)
        let unmanaged = TerminalCheckpoint(
            sessionID: id, ptySessionID: nil, streamOffset: 0, shellGeneration: nil,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState(), title: "local", workingDirectory: nil, savedAt: savedAt, controlLease: "ignored"
        )
        XCTAssertNil(AirTTYPTYControlState.coldRestoreTarget(archive: unmanaged, layoutPTY: "pty-layout"))

        let empty = TerminalCheckpoint(
            sessionID: id, ptySessionID: "pty-lease", streamOffset: 1, shellGeneration: 1,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: Data([1]), title: "bad", workingDirectory: nil, savedAt: savedAt, controlLease: ""
        )
        XCTAssertThrowsError(try empty.header()) { error in
            XCTAssertEqual(error as? TerminalCheckpointStoreError, .invalidCheckpoint)
        }
    }

    func testLeaseChangeSchedulesSaveWithoutFurtherOutput() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-lease-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let tracker = LeaseCommitTracker()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let transport = LeaseDrivenTransport()
        let id = UUID()
        let core = makeCore(id: id, transport: transport.fake, store: store, scheduler: scheduler)
        core.start()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-sched", shellGeneration: 1)))
        await transport.emit(.output(makeOutputSegment("A", at: 0)))
        await core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1_900))
        XCTAssertEqual(tracker.count, 0)
        await scheduler.advance(by: .milliseconds(100))
        await tracker.wait(count: 1)
        let first = await waitUntil(core) { $0.state.checkpoint.lastSavedAt != nil }
        XCTAssertTrue(first)
        let quiet = try await loadRequired(store, id)
        XCTAssertNil(quiet.controlLease)

        let leased = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-new")
        await transport.emit(.controlChanged(leased))
        await core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1_900))
        XCTAssertEqual(tracker.count, 1)
        await scheduler.advance(by: .milliseconds(100))
        await tracker.wait(count: 2)
        let saved = await waitUntil(core) { $0.state.checkpoint.lastSavedAt != quiet.savedAt }
        XCTAssertTrue(saved)
        let withLease = try await loadRequired(store, id)
        XCTAssertEqual(withLease.controlLease, "lease-new")
        XCTAssertEqual(AirTTYPTYControlState.resume(
            ptySessionID: "pty-sched", resumeOffset: 0, archive: withLease, confirmed: nil
        ).resume.attachIntent, .auto)

        await transport.emit(.controlChanged(leased))
        await core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(2_000))
        XCTAssertEqual(tracker.count, 2, "an unchanged lease must not schedule another save")

        await transport.emit(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Other"
        )))
        await core.waitUntilParserIdle()
        await scheduler.advance(by: .milliseconds(2_000))
        await tracker.wait(count: 3)
        await core.waitUntilParserIdle()
        let cleared = try await loadRequired(store, id)
        XCTAssertNil(cleared.controlLease)
        XCTAssertEqual(AirTTYPTYControlState.resume(
            ptySessionID: "pty-sched", resumeOffset: 0, archive: cleared, confirmed: nil
        ).resume.attachIntent, .observe)
        await core.detach()
    }

    func testLivingDetachKeepsLeaseAndHostExitClearsIt() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        defer { cleanup(dir) }
        let kept = LeaseDrivenTransport()
        let keptID = UUID()
        let keptCore = makeCore(id: keptID, transport: kept.fake, store: store)
        keptCore.start()
        await kept.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-keep")))
        await kept.emit(.output(makeOutputSegment("K", at: 0)))
        await kept.emit(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-keep"
        )))
        await keptCore.waitUntilParserIdle()
        await keptCore.saveCheckpoint()
        await keptCore.detach()
        let afterDetach = try await loadRequired(store, keptID)
        XCTAssertEqual(afterDetach.controlLease, "lease-keep")

        let exitDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-exit-\(UUID().uuidString)")
        defer { cleanup(exitDir) }
        let tracker = LeaseCommitTracker()
        let exitStore = TerminalCheckpointStore(directory: exitDir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let ended = LeaseDrivenTransport()
        let endedID = UUID()
        let endedCore = makeCore(id: endedID, transport: ended.fake, store: exitStore, scheduler: scheduler)
        endedCore.start()
        await ended.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-end")))
        await ended.emit(.output(makeOutputSegment("E", at: 0)))
        await ended.emit(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-end"
        )))
        await endedCore.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: endedCore, by: .milliseconds(1_900))
        XCTAssertEqual(tracker.count, 0)
        await scheduler.advance(by: .milliseconds(100))
        await tracker.wait(count: 1)
        let leased = try await loadRequired(exitStore, endedID)
        XCTAssertEqual(leased.controlLease, "lease-end")
        // `.ended` stops the reader. The session-end commit must land without another timer tick.
        let commitsBeforeEnd = tracker.count
        await ended.fake.inject(.ended(exitCode: 0, error: nil))
        let finished = await waitUntil(endedCore) { if case .ended = $0.state.link { return true }; return false }
        XCTAssertTrue(finished)
        await endedCore.waitUntilParserIdle()
        await tracker.wait(count: commitsBeforeEnd + 1)
        let afterExit = try await loadRequired(exitStore, endedID)
        XCTAssertNil(afterExit.controlLease)
        let follow = AirTTYPTYControlState.resume(
            ptySessionID: "pty-end", resumeOffset: 0, archive: afterExit, confirmed: nil
        )
        XCTAssertNil(follow.resume.controlLease)
        XCTAssertEqual(follow.resume.attachIntent, .observe)
    }

    func testColdRestoreUsesArchivedLeaseAndDoesNotClaim() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        defer { cleanup(dir) }
        let context = makeTestCheckpointContext()
        let id = UUID()
        let checkpoint = TerminalCheckpoint(
            sessionID: id, ptySessionID: "pty-cold", streamOffset: 4, shellGeneration: 1,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState("cold"), title: "cold", workingDirectory: nil,
            savedAt: Date(timeIntervalSinceReferenceDate: 80), controlLease: "lease-cold"
        )
        try await store.save(checkpoint)
        let started = TestAsyncGate()
        let intent = OSAllocatedUnfairLock<AirTTYTerminalOpenIntent?>(initialState: nil)
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(
                ptySessionID: "pty-cold", resumed: true, replayFrom: 4, replayUntil: 4, shellGeneration: 1
            )),
            .controlChanged(AirTTYPTYControlState(
                role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-reissued"
            )),
        ], onStart: { captured in
            intent.withLock { $0 = captured }
            started.signal()
        })
        let core = makeCore(id: id, transport: fake, store: store, context: context, restoring: checkpoint)
        core.start()
        let opened = await waitUntil(core, timeoutSeconds: 2) { session in
            if case .attached = session.state.link { return true }
            if case .ended = session.state.link { return true }
            return intent.withLock { $0 != nil }
        }
        let captured = intent.withLock { $0 }
        XCTAssertTrue(
            opened,
            "intent=\(String(describing: captured)) link=\(core.state.link) role=\(core.state.controlRole) eligibility=\(core.state.checkpoint.eligibility)"
        )
        let expected = AirTTYPTYControlState.resume(
            ptySessionID: "pty-cold", resumeOffset: 0, archive: checkpoint, confirmed: nil
        ).resume
        XCTAssertEqual(captured, .restore(expected))
        let attached = await waitUntil(core) { $0.state.controlRole == .controller && $0.state.controlState?.controlLease == "lease-reissued" }
        XCTAssertTrue(attached)
        let calls = await fake.calls
        XCTAssertFalse(calls.contains { if case .claimControl = $0 { return true }; return false })
        await core.detach()
    }

    func testMismatchedArchiveSuppliesNeitherLeaseNorScreen() async throws {
        let context = makeTestCheckpointContext()
        let archive = TerminalCheckpoint(
            sessionID: UUID(), ptySessionID: "pty-A", streamOffset: 40, shellGeneration: 2,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState("FROM-ARCHIVE"), title: "archived", workingDirectory: nil,
            savedAt: Date(timeIntervalSinceReferenceDate: 90), controlLease: "lease-a"
        )
        let foreign = AirTTYPTYControlState.resume(
            ptySessionID: "pty-B", resumeOffset: 0, archive: archive, confirmed: nil
        )
        XCTAssertNil(foreign.screen)
        XCTAssertEqual(foreign.resume, AirTTYPTYResume(
            ptySessionID: "pty-B", resumeOffset: 0, attachIntent: .observe, controlLease: nil
        ))
        XCTAssertEqual(AirTTYPTYControlState.coldRestoreTarget(archive: archive, layoutPTY: "pty-B"), "pty-A")
        let chosen = AirTTYPTYControlState.resume(
            ptySessionID: "pty-A", resumeOffset: 0, archive: archive, confirmed: nil
        )
        XCTAssertEqual(chosen.resume.resumeOffset, 40)
        XCTAssertEqual(chosen.resume.controlLease, "lease-a")
        XCTAssertNotNil(chosen.screen)
        let inProcess = TerminalCheckpoint(
            sessionID: archive.sessionID, ptySessionID: nil, streamOffset: 0, shellGeneration: nil,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState("local"), title: "local", workingDirectory: nil,
            savedAt: archive.savedAt
        )
        XCTAssertNil(AirTTYPTYControlState.coldRestoreTarget(archive: inProcess, layoutPTY: "pty-B"))

        let (store, dir) = makeIsolatedCheckpointStore()
        defer { cleanup(dir) }
        let rejected = makeCore(
            id: archive.sessionID, transport: FakeTerminalPTYTransport(), store: store, context: context,
            restoring: archive, opening: .restore(foreign.resume)
        )
        XCTAssertTrue(rejected.restoreRejected)
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(ptySessionID: "pty-B")),
            .output(makeOutputSegment("LIVE-B", at: 0)),
        ])
        let core = makeCore(
            transport: fake, store: store, context: context, restoring: nil, opening: .restore(foreign.resume)
        )
        core.start()
        let attached = await waitUntil(core) { if case .attached = $0.state.link { return true }; return false }
        XCTAssertTrue(attached)
        await core.waitUntilParserIdle()
        let text = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: 80))
        XCTAssertFalse(text.contains("FROM-ARCHIVE"))
        XCTAssertTrue(text.contains("LIVE-B"))
        await core.detach()
    }

    func testConfirmedObserverClearsTheCommittedLease() async throws {
        let fixture = try await leasedRestore(pty: "pty-obs-clear", lease: "lease-old")
        defer { cleanup(fixture.dir) }
        let baseline = fixture.tracker.count
        await advanceAndSettle(scheduler: fixture.scheduler, session: fixture.core, by: .milliseconds(2_000))
        XCTAssertEqual(fixture.tracker.count, baseline, "an unconfirmed attach must not rewrite the committed lease")
        await fixture.transport.emit(.controlChanged(AirTTYPTYControlState(
            role: .observer, writeMode: "exclusive", controllerDeviceName: "Other"
        )))
        await fixture.core.waitUntilParserIdle()
        XCTAssertNotNil(fixture.core.state.controlState)
        XCTAssertEqual(fixture.core.state.controlRole, .observer)
        await advanceAndSettle(scheduler: fixture.scheduler, session: fixture.core, by: .milliseconds(1_900))
        XCTAssertEqual(fixture.tracker.count, baseline)
        await fixture.scheduler.advance(by: .milliseconds(100))
        await fixture.tracker.wait(count: baseline + 1)
        let loaded = try await loadRequired(fixture.store, fixture.id)
        XCTAssertNil(loaded.controlLease)
        await fixture.core.detach()
    }

    func testDaemonRestartClearsTheCommittedLease() async throws {
        let fixture = try await leasedRestore(pty: "pty-daemon", lease: "lease-old")
        defer { cleanup(fixture.dir) }
        let baseline = fixture.tracker.count
        await advanceAndSettle(scheduler: fixture.scheduler, session: fixture.core, by: .milliseconds(2_000))
        XCTAssertEqual(fixture.tracker.count, baseline, "an unconfirmed attach must not rewrite the committed lease")
        await fixture.transport.emit(.daemonRestarting)
        await fixture.core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: fixture.scheduler, session: fixture.core, by: .milliseconds(1_900))
        XCTAssertEqual(fixture.tracker.count, baseline)
        await fixture.scheduler.advance(by: .milliseconds(100))
        await fixture.tracker.wait(count: baseline + 1)
        let loaded = try await loadRequired(fixture.store, fixture.id)
        XCTAssertNil(loaded.controlLease)
        await fixture.core.detach()
    }

    private func leasedRestore(
        pty: String, lease: String
    ) async throws -> (
        core: TerminalSessionCore, id: UUID, store: TerminalCheckpointStore, dir: URL,
        scheduler: ManualTerminalSessionScheduler, tracker: LeaseCommitTracker, transport: LeaseDrivenTransport
    ) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-\(pty)-\(UUID().uuidString)")
        let tracker = LeaseCommitTracker()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let transport = LeaseDrivenTransport()
        let context = makeTestCheckpointContext()
        let id = UUID()
        let checkpoint = TerminalCheckpoint(
            sessionID: id, ptySessionID: pty, streamOffset: 4, shellGeneration: 1,
            accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
            state: try screenState("kept"), title: "kept", workingDirectory: nil,
            savedAt: Date(timeIntervalSinceReferenceDate: 90), controlLease: lease
        )
        try await store.save(checkpoint)
        let core = makeCore(
            id: id, transport: transport.fake, store: store, context: context,
            scheduler: scheduler, restoring: checkpoint
        )
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(
            ptySessionID: pty, resumed: true, replayFrom: 4, replayUntil: 4, shellGeneration: 1
        )))
        await core.waitUntilParserIdle()
        return (core, id, store, dir, scheduler, tracker, transport)
    }

    private func loadRequired(_ store: TerminalCheckpointStore, _ id: UUID) async throws -> TerminalCheckpoint {
        let loaded = await store.load(sessionID: id)
        return try XCTUnwrap(loaded)
    }

}

private final class LeaseCommitTracker: Sendable {
    private struct State: Sendable {
        var count = 0
        var waiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record() {
        let ready = lock.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.count += 1
            var out: [CheckedContinuation<Void, Never>] = []
            s.waiters.removeAll { waiter in
                guard s.count >= waiter.target else { return false }
                out.append(waiter.cont)
                return true
            }
            return out
        }
        for cont in ready { cont.resume() }
    }

    func wait(count target: Int) async {
        guard lock.withLock({ $0.count < target }) else { return }
        await withCheckedContinuation { cont in
            let done = lock.withLock { s -> Bool in
                if s.count >= target { return true }
                s.waiters.append((target, cont))
                return false
            }
            if done { cont.resume() }
        }
    }

    var count: Int { lock.withLock { $0.count } }
}

private final class LeaseDrivenTransport: Sendable {
    let fake: FakeTerminalPTYTransport
    private let demand: DemandLatch
    private let sent = OSAllocatedUnfairLock(initialState: 0)

    init() {
        let latch = DemandLatch()
        self.demand = latch
        self.fake = FakeTerminalPTYTransport(onDemand: { latch.signal() })
    }

    func emit(_ event: AirTTYTerminalEvent) async {
        let target = sent.withLock { $0 += 1; return $0 + 1 }
        await fake.inject(event)
        await demand.wait(count: target)
    }
}
#endif
