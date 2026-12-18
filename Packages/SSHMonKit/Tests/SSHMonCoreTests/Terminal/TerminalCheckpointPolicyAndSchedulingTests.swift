import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

#if DEBUG
private final class PolicyCommitTracker: Sendable {
    private struct State: Sendable {
        var count = 0
        var waiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record() {
        let ready = lock.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.count += 1
            var out: [CheckedContinuation<Void, Never>] = []
            s.waiters.removeAll { w in
                guard s.count >= w.target else { return false }
                out.append(w.cont); return true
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
                s.waiters.append((target, cont)); return false
            }
            if done { cont.resume() }
        }
    }

    var count: Int { lock.withLock { $0.count } }
}

private final class PolicyDrivenTransport: Sendable {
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

@MainActor
final class TerminalCheckpointPolicyAndSchedulingTests: XCTestCase {
    private func cleanup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { XCTFail("Failed to remove test directory: \(error)") }
    }

    private func loadRequired(_ store: TerminalCheckpointStore, _ id: UUID) async throws -> TerminalCheckpoint {
        let loaded = await store.load(sessionID: id)
        return try XCTUnwrap(loaded)
    }

    private func makeCore(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        store: TerminalCheckpointStore,
        context: TestCheckpointSpec? = makeTestCheckpointContext(),
        hostingResolver: any TerminalHostingResolver = TestHostingResolver(.localDaemon),
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        dateClock: ManualCheckpointDateClock = ManualCheckpointDateClock()
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id,
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: context?.signedIn(to: store),
            hostingResolver: hostingResolver,
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler,
            dateProvider: dateClock.provider,
            framePublishInterval: .zero
        )
    }

    func testCheckpointPolicyAndAccessScopeMatrix() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        defer { cleanup(dir) }

        struct CaseSpec {
            let label: String
            let context: TestCheckpointSpec?
            let hosting: TerminalHosting
            let scope: AirTTYAttachAccessScope?
            let ptyID: String?
            let controlRole: AirTTYPTYControlState.Role
            let expectEnabled: Bool
            let expectStoredPTY: String?
            let expectStoredGen: UInt64?
        }

        let cases: [CaseSpec] = [
            CaseSpec(label: "nil context", context: nil, hosting: .localDaemon, scope: .owner, ptyID: "p1", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "unverified", context: makeTestCheckpointContext(policy: .doNotPersist(.unverifiedAccount)), hosting: .localDaemon, scope: .owner, ptyID: "p1", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "guestOfShare policy", context: makeTestCheckpointContext(policy: .doNotPersist(.guestOfShare)), hosting: .localDaemon, scope: .owner, ptyID: "p1", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "sensitive policy", context: makeTestCheckpointContext(policy: .doNotPersist(.sensitive)), hosting: .localDaemon, scope: .owner, ptyID: "p1", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "owner observer localDaemon", context: makeTestCheckpointContext(), hosting: .localDaemon, scope: .owner, ptyID: "p-obs", controlRole: .observer, expectEnabled: true, expectStoredPTY: "p-obs", expectStoredGen: 2),
            CaseSpec(label: "guest controller", context: makeTestCheckpointContext(), hosting: .localDaemon, scope: .guest, ptyID: "p-gst", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "nil scope", context: makeTestCheckpointContext(), hosting: .localDaemon, scope: nil, ptyID: "p-nil", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "localDaemon missing ptyID", context: makeTestCheckpointContext(), hosting: .localDaemon, scope: .owner, ptyID: nil, controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "peerDaemon matching nodeID", context: makeTestCheckpointContext(hostNodeID: "peer-A"), hosting: .peerDaemon(nodeID: "peer-A"), scope: .owner, ptyID: "p-peer", controlRole: .observer, expectEnabled: true, expectStoredPTY: "p-peer", expectStoredGen: 2),
            CaseSpec(label: "peerDaemon mismatched nodeID", context: makeTestCheckpointContext(hostNodeID: "peer-A"), hosting: .peerDaemon(nodeID: "peer-B"), scope: .owner, ptyID: "p-peer", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "inProcess strips ptyID and gen", context: makeTestCheckpointContext(), hosting: .inProcess, scope: .owner, ptyID: "inproc-pty", controlRole: .controller, expectEnabled: true, expectStoredPTY: nil, expectStoredGen: nil),
            CaseSpec(label: "unknown hosting disabled", context: makeTestCheckpointContext(), hosting: .unknown, scope: .owner, ptyID: "p-unk", controlRole: .controller, expectEnabled: false, expectStoredPTY: nil, expectStoredGen: nil),
        ]

        for spec in cases {
            let id = UUID()
            let resolverCalls = OSAllocatedUnfairLock(initialState: 0)
            let resolver = TestHostingResolver { _ in
                resolverCalls.withLock { $0 += 1 }
                return spec.hosting
            }
            let transport = PolicyDrivenTransport()
            let core = makeCore(id: id, transport: transport.fake, store: store, context: spec.context, hostingResolver: resolver)
            let expectedInitial: TerminalCheckpointEligibility = (spec.context?.signedIn(to: store).allowsPersistence ?? false) ? .pending : .disabled
            XCTAssertEqual(core.state.checkpoint.eligibility, expectedInitial, spec.label)
            core.start()

            await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: spec.ptyID, shellGeneration: 2, accessScope: spec.scope)))
            await transport.emit(.controlChanged(AirTTYPTYControlState(role: spec.controlRole, writeMode: "exclusive", controllerDeviceName: nil)))
            await transport.emit(.output(makeOutputSegment("DATA", at: 0, shellGeneration: 2)))
            await core.waitUntilParserIdle()

            // routeChanged must NEVER call hostingResolver or alter eligibility.
            let callsAfterAttach = resolverCalls.withLock { $0 }
            XCTAssertEqual(callsAfterAttach, 1, spec.label)
            await transport.emit(.routeChanged(makeTestRoute(kind: .meshRelay, engine: .sshcore, rttMs: 42)))
            await core.waitUntilParserIdle()
            XCTAssertEqual(resolverCalls.withLock { $0 }, callsAfterAttach, spec.label)

            XCTAssertEqual(core.state.checkpoint.eligibility, spec.expectEnabled ? .enabled : .disabled, spec.label)
            XCTAssertNil(core.state.checkpoint.failure, spec.label)

            await core.saveCheckpoint()
            let saved = await store.load(sessionID: id)
            if spec.expectEnabled {
                let cp = try XCTUnwrap(saved, spec.label)
                XCTAssertEqual(cp.ptySessionID, spec.expectStoredPTY, spec.label)
                XCTAssertEqual(cp.shellGeneration, spec.expectStoredGen, spec.label)
                XCTAssertNotNil(core.state.checkpoint.lastSavedAt, spec.label)
            } else {
                XCTAssertNil(saved, spec.label)
                XCTAssertNil(core.state.checkpoint.lastSavedAt, spec.label)
                XCTAssertNil(core.state.checkpoint.failure, spec.label)
            }
            await core.detach()
        }
    }

    func testScopeDowngradeInvalidatesPendingSave() async throws {
        for downgradeScope in [AirTTYAttachAccessScope.guest, nil] as [AirTTYAttachAccessScope?] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-down-\(UUID().uuidString)")
            defer { cleanup(dir) }
            let entered = TestAsyncGate()
            let release = TestAsyncGate()
            let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
                entered.signal()
                await release.wait()
            })

            let id = UUID()
            let transport = PolicyDrivenTransport()
            let core = makeCore(id: id, transport: transport.fake, store: store)
            core.start()

            await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-dg", accessScope: .owner)))
            await transport.emit(.output(makeOutputSegment("SECRET", at: 0)))
            await core.waitUntilParserIdle()

            let pendingSave = Task { await core.saveCheckpoint() }
            await entered.wait()

            // Downgrade then regain owner: epoch incremented twice so the old save MUST stay invalid.
            await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-dg", resumed: true, accessScope: downgradeScope)))
            await core.waitUntilParserIdle()
            XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
            XCTAssertNil(core.state.checkpoint.failure)

            await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-dg", resumed: true, accessScope: .owner)))
            await core.waitUntilParserIdle()
            XCTAssertEqual(core.state.checkpoint.eligibility, .enabled)

            release.signal()
            await pendingSave.value

            let disk = await store.load(sessionID: id)
            XCTAssertNil(disk)
            XCTAssertNil(core.state.checkpoint.lastSavedAt)
            XCTAssertNil(core.state.checkpoint.failure)
            await core.detach()
        }
    }

    func testQuietAndContinuousCheckpointDeadlines() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-sched-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let tracker = PolicyCommitTracker()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let transport = PolicyDrivenTransport()
        let id = UUID()
        let core = makeCore(id: id, transport: transport.fake, store: store, scheduler: scheduler)
        core.start()

        // 1. Quiet 2 s deadline.
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-sched")))
        await transport.emit(.output(makeOutputSegment("A", at: 0)))
        await core.waitUntilParserIdle()

        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1900))
        XCTAssertEqual(tracker.count, 0)
        await scheduler.advance(by: .milliseconds(100))
        await tracker.wait(count: 1)
        let saved1 = await waitUntil(core) { $0.state.checkpoint.lastSavedAt != nil }
        XCTAssertTrue(saved1)
        XCTAssertEqual(tracker.count, 1)

        // 2. Continuous 30 s deadline prevents starvation when output arrives every 1.5 s.
        var offset: UInt64 = 1
        for step in 0..<20 {
            await transport.emit(.output(makeOutputSegment("X", at: offset)))
            offset += 1
            await core.waitUntilParserIdle()
            if step < 19 {
                await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1500))
                XCTAssertEqual(tracker.count, 1, "must not save early at step \(step)")
            }
        }
        // Elapsed since first continuous dirty = 19 * 1.5 s = 28.5 s; 1.5 s more hits 30.0 s.
        await scheduler.advance(by: .milliseconds(1500))
        await tracker.wait(count: 2)
        await core.waitUntilParserIdle()
        XCTAssertEqual(tracker.count, 2)

        // 3. Simultaneous 2 s quiet + 30 s continuous deadlines coalesce into ONE single save.
        await transport.emit(.output(makeOutputSegment("C", at: offset)))
        offset += 1
        await core.waitUntilParserIdle()
        for _ in 0..<18 {
            await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1500))
            await transport.emit(.output(makeOutputSegment("C", at: offset)))
            offset += 1
            await core.waitUntilParserIdle()
        }
        // At +27 s emit one more at +28 s so quiet = +30 s AND continuous = +30 s.
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(1))
        await transport.emit(.output(makeOutputSegment("C", at: offset)))
        offset += 1
        await core.waitUntilParserIdle()
        XCTAssertEqual(tracker.count, 2)

        await scheduler.advance(by: .seconds(2))
        await tracker.wait(count: 3)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(10))
        XCTAssertEqual(tracker.count, 3)
        await core.detach()
    }

    func testIdleCheckpointDoesNotRepeatWithoutChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-idle-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let tracker = PolicyCommitTracker()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let transport = PolicyDrivenTransport()
        let core = makeCore(transport: transport.fake, store: store, scheduler: scheduler)
        core.start()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-idle")))
        await transport.emit(.output(makeOutputSegment("ONCE", at: 0)))
        await core.waitUntilParserIdle()

        await scheduler.advance(by: .seconds(2))
        await tracker.wait(count: 1)
        let settled = await waitUntil(core) { $0.state.checkpoint.lastSavedAt != nil }
        XCTAssertTrue(settled)
        await core.waitUntilParserIdle()

        for _ in 0..<10 {
            await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(30))
        }
        XCTAssertEqual(tracker.count, 1)
        XCTAssertEqual(scheduler.pendingTimerCount, 0)
        await core.detach()
    }

    func testOutputDuringSaveRemainsDirty() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-dirty-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let save1Entered = TestAsyncGate()
        let save1Release = TestAsyncGate()
        let committed = PolicyCommitTracker()
        let callNum = OSAllocatedUnfairLock(initialState: 0)
        let store = TerminalCheckpointStore(
            directory: dir,
            renameFile: { src, dst in
                let rc = Darwin.rename(src, dst)
                if rc == 0 { committed.record() }
                return rc
            },
            beforeCommit: { _, _ in
                let n = callNum.withLock { $0 += 1; return $0 }
                if n == 1 {
                    save1Entered.signal()
                    await save1Release.wait()
                }
            }
        )

        let scheduler = ManualTerminalSessionScheduler()
        let wallClock = ManualCheckpointDateClock(Date(timeIntervalSince1970: 1_700_002_000))
        let transport = PolicyDrivenTransport()
        let id = UUID()
        let core = makeCore(id: id, transport: transport.fake, store: store, scheduler: scheduler, dateClock: wallClock)
        core.start()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-dirty")))
        await transport.emit(.output(makeOutputSegment("PART1", at: 0)))
        await core.waitUntilParserIdle()

        await scheduler.advance(by: .seconds(2))
        await save1Entered.wait()

        // Output arrives WHILE save 1 is in flight.
        wallClock.advance(by: 10)
        let t2 = wallClock.now
        await transport.emit(.output(makeOutputSegment("PART2", at: 5)))
        await core.waitUntilParserIdle()

        // Even if the 2 s timer fires while save 1 is still in flight, bounded coalescing waits for save 1.
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(2))
        XCTAssertEqual(callNum.withLock { $0 }, 1)

        save1Release.signal()
        await committed.wait(count: 2)
        let settled = await waitUntil(core) { $0.state.checkpoint.lastSavedAt == t2 }
        XCTAssertTrue(settled)
        await core.waitUntilParserIdle()

        let finalCP = try await loadRequired(store, id)
        XCTAssertEqual(finalCP.streamOffset, 10)
        await core.detach()
    }

    func testExplicitSaveAwaitsItsOwnCommit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-exp-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let entered = TestAsyncGate()
        let release = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            entered.signal()
            await release.wait()
        })

        let clock = ManualCheckpointDateClock(Date(timeIntervalSince1970: 1_700_005_000))
        let transport = PolicyDrivenTransport()
        let id = UUID()
        let core = makeCore(id: id, transport: transport.fake, store: store, dateClock: clock)
        core.start()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-exp")))
        await transport.emit(.output(makeOutputSegment("EXPLICIT", at: 0)))
        await core.waitUntilParserIdle()

        let returned = OSAllocatedUnfairLock(initialState: false)
        let task = Task { @MainActor in
            await core.saveCheckpoint()
            returned.withLock { $0 = true }
        }
        await entered.wait()
        // Before atomic commit finishes, saveCheckpoint() MUST NOT have returned or updated lastSavedAt.
        XCTAssertFalse(returned.withLock { $0 })
        XCTAssertNil(core.state.checkpoint.lastSavedAt)

        release.signal()
        await task.value
        XCTAssertTrue(returned.withLock { $0 })
        XCTAssertEqual(core.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: clock.now, failure: nil))
        let disk = try await loadRequired(store, id)
        XCTAssertEqual(disk.savedAt, clock.now)
        await core.detach()

        // Capacity and IO failures settle synchronously before saveCheckpoint() returns and deduplicate repeats.
        let capDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-cap-\(UUID().uuidString)")
        defer { cleanup(capDir) }
        let capStore = TerminalCheckpointStore(directory: capDir, capacity: 32)
        let capTransport = PolicyDrivenTransport()
        let capCore = makeCore(transport: capTransport.fake, store: capStore)
        capCore.start()
        await capTransport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-cap")))
        await capTransport.emit(.output(makeOutputSegment("BIGGER-THAN-32B", at: 0)))
        await capCore.waitUntilParserIdle()
        await capCore.saveCheckpoint()
        XCTAssertEqual(capCore.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: nil, failure: .capacityExceeded))
        let pubCount = capCore.statePublishCount
        await capCore.saveCheckpoint()
        XCTAssertEqual(capCore.statePublishCount, pubCount)
        await capCore.detach()

        let ioDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-io-\(UUID().uuidString)")
        defer { cleanup(ioDir) }
        let ioStore = TerminalCheckpointStore(directory: ioDir, renameFile: { _, _ in errno = EIO; return -1 })
        let ioTransport = PolicyDrivenTransport()
        let ioCore = makeCore(transport: ioTransport.fake, store: ioStore)
        ioCore.start()
        await ioTransport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-io")))
        await ioTransport.emit(.output(makeOutputSegment("IO-TEST", at: 0)))
        await ioCore.waitUntilParserIdle()
        await ioCore.saveCheckpoint()
        XCTAssertEqual(ioCore.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: nil, failure: .io))
        await ioCore.detach()
    }

    func testWallClockChangesDoNotShiftCheckpointDeadlines() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-wall-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let tracker = PolicyCommitTracker()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in tracker.record() })
        let scheduler = ManualTerminalSessionScheduler()
        let wallClock = ManualCheckpointDateClock(Date(timeIntervalSince1970: 1_700_010_000))
        let transport = PolicyDrivenTransport()
        let id = UUID()
        let core = makeCore(id: id, transport: transport.fake, store: store, scheduler: scheduler, dateClock: wallClock)
        core.start()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-wall")))
        await transport.emit(.output(makeOutputSegment("WALL", at: 0)))
        await core.waitUntilParserIdle()

        // Jump wall clock +2 hours forward: monotonic 2 s deadline MUST NOT fire early.
        wallClock.advance(by: 7200)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(1900))
        XCTAssertEqual(tracker.count, 0)

        // Jump wall clock -3 hours backward: monotonic 2 s deadline still fires at +2.0 s and uses dateProvider().
        wallClock.advance(by: -10800)
        let expectedSavedAt = wallClock.now
        await scheduler.advance(by: .milliseconds(100))
        await tracker.wait(count: 1)
        let settled = await waitUntil(core) { $0.state.checkpoint.lastSavedAt == expectedSavedAt }
        XCTAssertTrue(settled)
        let loaded = try await loadRequired(store, id)
        XCTAssertEqual(loaded.savedAt, expectedSavedAt)
        await core.detach()
    }
}
#endif
