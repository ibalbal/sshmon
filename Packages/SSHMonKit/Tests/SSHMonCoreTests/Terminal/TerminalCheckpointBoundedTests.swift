import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

#if DEBUG
private final class SavePeaks: Sendable {
    private struct Counts: Sendable {
        var current: [String: Int] = [:]
        var peak: [String: Int] = [:]
    }
    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    func observe(_ core: TerminalSessionParserDriver) {
        core.checkpointController.saves.observer.withLock { observer in
            observer = { [self] work, change in
                counts.withLock { state in
                    let key = work.rawValue
                    state.current[key, default: 0] += change
                    state.peak[key] = max(state.current[key]!, state.peak[key, default: 0])
                }
            }
        }
    }

    var peak: [String: Int] { counts.withLock { $0.peak } }
}

@MainActor
final class TerminalCheckpointBoundedTests: XCTestCase {
    private let id = UUID()
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let demand = DemandLatch()
    private lazy var fake = FakeTerminalPTYTransport(onDemand: { [demand] in demand.signal() })
    private var sent = 0
    private let scheduler = ManualTerminalSessionScheduler()

    private func start(_ store: TerminalCheckpointStore, explicit: Bool = true,
                       serialize: (@Sendable () throws -> Data)? = nil) async -> TerminalSessionCore {
        let core = TerminalSessionCore(
            id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext().signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: explicit ? .restore(.init(ptySessionID: "p", resumeOffset: 0)) : .new,
            initialSize: .init(cols: 80, rows: 24), scheduler: scheduler,
            framePublishInterval: .zero, serializeStateOverride: serialize)
        core.start()
        await emit(.attached(makeTestAttachedInfo(ptySessionID: "p", resumed: true)), core)
        return core
    }

    private func emit(_ event: AirTTYTerminalEvent, _ core: TerminalSessionCore) async {
        sent += 1
        await fake.inject(event)
        await demand.wait(count: sent + 1)
        await core.waitUntilParserIdle()
    }

    private func cleanup() {
        do { try FileManager.default.removeItem(at: dir) }
        catch { XCTFail("cleanup: \(error)") }
    }

    func testE01E07NewAdmission() async throws {
        try await checkSecondSave(.remove)
    }

    private enum Change { case remove, detach, shell, reattach }

    private func checkSecondSave(_ change: Change) async throws {
        defer { cleanup() }
        let entered = TestAsyncGate(), release = TestAsyncGate()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            if count.withLock({ $0 += 1; return $0 }) == 1 {
                entered.signal()
                await release.wait()
            }
        })
        let core = await start(store)
        let metadata = "\u{1b}]0;old\u{7}\u{1b}]7;file://localhost/tmp\u{7}"
        await emit(.output(makeOutputSegment(metadata, at: 0)), core)
        let first = core.driver.startSaveCheckpointTaskForBoundary()
        await entered.wait()
        switch change {
        case .remove, .detach: await store.remove(sessionID: id)
        case .shell: await emit(.shellReplaced(generation: 2), core)
        case .reattach:
            await emit(.attached(makeTestAttachedInfo(ptySessionID: "p", resumed: true, shellGeneration: 2)), core)
        }
        if change == .detach {
            await core.detach()
            release.signal()
            await first.value
            let disk = await store.load(sessionID: id)
            XCTAssertEqual(count.withLock { $0 }, 2)
            XCTAssertEqual(disk?.streamOffset, UInt64(metadata.utf8.count))
            XCTAssertEqual(core.state.checkpoint.lastSavedAt, disk?.savedAt)
            return
        }
        let second = core.driver.startSaveCheckpointTaskForBoundary()
        await core.waitUntilParserIdle()
        release.signal()
        await first.value
        await second.value
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(count.withLock { $0 }, 2)
        let cp = try XCTUnwrap(disk)
        XCTAssertEqual(cp.shellGeneration, 1)
        if change == .shell || change == .reattach {
            XCTAssertEqual(cp.title, "")
            XCTAssertNil(cp.workingDirectory)
        }
        await fake.finishStream()
    }

    func testE02FinalAfterRemoval() async throws { try await checkSecondSave(.detach) }
    func testE03DirectReplacement() async throws { try await checkSecondSave(.shell) }
    func testE04SamePTYReplacement() async throws { try await checkSecondSave(.reattach) }

    func testE04RestoredFirstAttachment() async throws {
        defer { cleanup() }
        let store = TerminalCheckpointStore(directory: dir)
        let checkpoint = TerminalCheckpoint(sessionID: id, ptySessionID: "p", streamOffset: 17,
            shellGeneration: 1, accountID: "acct-test", hostNodeID: "node-local", cols: 80, rows: 24,
            state: try TerminalStateGuard().serializeState(), title: "old", workingDirectory: "/old", savedAt: Date())
        let core = TerminalSessionCore(id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext().signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: checkpoint,
            initialSize: .init(cols: 80, rows: 24), scheduler: scheduler)
        core.start()
        await demand.wait(count: 1)
        let version = core.driver.checkpointController.dirtySequence
        await emit(.attached(makeTestAttachedInfo(ptySessionID: "p", resumed: true, replayFrom: 17,
                                                  replayUntil: 17, shellGeneration: 2)), core)
        XCTAssertGreaterThan(core.driver.checkpointController.dirtySequence, version)
        await core.saveCheckpoint()
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(disk?.title, "")
        XCTAssertNil(disk?.workingDirectory)
        XCTAssertEqual(disk?.shellGeneration, 1)
        XCTAssertEqual(disk?.streamOffset, 17)
        await fake.finishStream()
    }

    func testE05IndependentSnapshotChanges() async throws {
        defer { cleanup() }
        let paused = DemandLatch()
        let releases = (0..<6).map { _ in TestAsyncGate() }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            let index = count.withLock { value in defer { value += 1 }; return value }
            if index % 2 == 0 {
                paused.signal()
                await releases[index / 2].wait()
            }
        })
        let core = await start(store)
        let driver = core.driver
        for index in 0..<6 {
            let old = driver.startSaveCheckpointTaskForBoundary()
            await paused.wait(count: index + 1)
            let before = driver.checkpointController.dirtySequence
            switch index {
            case 0: await emit(.outputSize(cols: 95, rows: 25, atOffset: 0), core)
            case 1: await emit(.streamGap(resumeAt: 7), core)
            case 2: await emit(.output(makeSyntheticSegment("\u{1b}[", at: 7)), core)
            case 3: await emit(.output(makeSyntheticSegment("3", at: 7)), core)
            case 4: driver.parserQueue.sync { driver.state.title = "only title" }
            default: driver.parserQueue.sync { driver.state.workingDirectory = "/only-directory" }
            }
            await core.waitUntilParserIdle()
            XCTAssertGreaterThan(driver.checkpointController.dirtySequence, before)
            let new = driver.startSaveCheckpointTaskForBoundary()
            await core.waitUntilParserIdle()
            releases[index].signal()
            await old.value
            await new.value
            XCTAssertEqual(count.withLock { $0 }, 2 * (index + 1))
        }
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(disk?.cols, 95)
        XCTAssertEqual(disk?.streamOffset, 7)
        XCTAssertEqual(disk?.resetParserOnRestore, true)
        XCTAssertEqual(disk?.title, "only title")
        XCTAssertEqual(disk?.workingDirectory, "/only-directory")
        await fake.finishStream()
    }

    private enum Boundary { case logout, remove, replace, pressure }

    private func exercisePressure(_ boundary: Boundary) async throws {
        defer { cleanup() }
        let release = TestAsyncGate(), entered = DemandLatch()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            entered.signal()
            await release.wait()
        })
        let core = await start(store)
        let driver = core.driver
        let peaks = SavePeaks()
        peaks.observe(driver)
        var saves: [Task<Void, Never>] = []
        let completed = DemandLatch()
        driver.checkpointController.saves.didStore.withLock { observer in
            observer = { _ in completed.signal() }
        }
        let length = boundary == .pressure ? 64 : 3
        for offset in 0..<length {
            await emit(.output(makeOutputSegment("x", at: UInt64(offset))), core)
            for _ in 0..<(boundary == .pressure ? 16 : 1) {
                saves.append(driver.startSaveCheckpointTaskForBoundary())
            }
            if offset < 2 { await entered.wait(count: offset + 1) }
        }
        await core.waitUntilParserIdle()
        switch boundary {
        case .logout: await store.removeAll(accountID: "acct-test")
        case .remove: await store.remove(sessionID: id)
        case .replace: await emit(.attached(makeTestAttachedInfo(ptySessionID: "new", replacedSession: true)), core)
        case .pressure: break
        }
        release.signal()
        for save in saves { await save.value }
        await completed.wait(count: 2)
        let disk = await store.load(sessionID: id)
        if boundary == .pressure {
            print("E09 peaks (1024 requests):", peaks.peak)
            XCTAssertEqual(peaks.peak["capture"], 1)
            XCTAssertEqual(peaks.peak["snapshot"], 2)
            XCTAssertEqual(peaks.peak["submission"], 2)
            XCTAssertEqual(peaks.peak["pending"], 1)
            XCTAssertTrue((1...2).contains(peaks.peak["publication"] ?? 0))
            XCTAssertEqual(disk?.streamOffset, UInt64(length))
        } else {
            XCTAssertNil(disk)
            XCTAssertNil(core.state.checkpoint.failure)
            if boundary == .replace {
                await core.saveCheckpoint()
                let replaced = await store.load(sessionID: id)
                XCTAssertEqual(replaced?.ptySessionID, "new")
            }
        }
        await fake.finishStream()
    }

    func testE08Logout() async throws { try await exercisePressure(.logout) }
    func testE08Remove() async throws { try await exercisePressure(.remove) }
    func testE08Replacement() async throws { try await exercisePressure(.replace) }
    func testE09BoundedCaptures() async throws { try await exercisePressure(.pressure) }

    func testE07InvalidatedWhileWaitingForParser() async throws {
        defer { cleanup() }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in count.withLock { $0 += 1 } })
        let core = await start(store)
        let driver = core.driver
        let gate = DispatchSemaphore(value: 0)
        let parked = TestAsyncGate()
        driver.parserQueue.async {
            parked.signal()
            gate.wait()
        }
        await parked.wait()
        let stale = driver.startSaveCheckpointTaskForBoundary()
        await store.remove(sessionID: id)
        let current = driver.startSaveCheckpointTaskForBoundary()
        gate.signal()
        await stale.value
        await current.value
        let disk = await store.load(sessionID: id)
        XCTAssertNotNil(disk)
        XCTAssertEqual(count.withLock { $0 }, 1)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, disk?.savedAt)
        await fake.finishStream()
    }

    func testE10PausedMainActor() async throws {
        defer { cleanup() }
        let core = await start(TerminalCheckpointStore(directory: dir), serialize: {
            throw TerminalCheckpointStoreError.invalidCheckpoint
        })
        let driver = core.driver
        let peaks = SavePeaks()
        peaks.observe(driver)
        // No suspension on MainActor until all parser barriers have passed.
        var saves: [Task<Void, Never>] = []
        for index in 0..<256 {
            driver.parserQueue.sync { driver.state.title = String(index) }
            saves.append(driver.startSaveCheckpointTaskForBoundary())
            driver.parserQueue.sync {}
        }
        print("E10 peaks:", peaks.peak)
        XCTAssertEqual(peaks.peak["publication"], 2)
        XCTAssertEqual(peaks.peak["pending"], 1)
        for save in saves { await save.value }
        XCTAssertEqual(core.state.checkpoint.failure, .encoding)
        await fake.finishStream()
    }

    func testE12RealRenameFailureSettlesAfterSuccess() async throws {
        defer { cleanup() }
        let renames = OSAllocatedUnfairLock(initialState: 0)
        let failed = TestAsyncGate(), release = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, renameFile: { source, destination in
            if renames.withLock({ $0 += 1; return $0 }) == 1 {
                errno = EIO
                return -1
            }
            return Darwin.rename(source, destination)
        })
        let core = await start(store, explicit: false)
        core.driver.checkpointController.saves.didStore.withLock { observer in
            observer = { outcome in XCTAssertEqual(outcome, .failed(.io)) }
        }
        core.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting {
            failed.signal()
            await release.wait()
        }
        let old = core.driver.startSaveCheckpointTaskForBoundary()
        await failed.wait()
        XCTAssertEqual(renames.withLock { $0 }, 1)
        XCTAssertNil(core.state.checkpoint.failure)
        core.driver.checkpointController.saves.didStore.withLock { $0 = nil }
        core.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting(nil)
        await emit(.output(makeOutputSegment("new", at: 0)), core)
        await core.saveCheckpoint()
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(renames.withLock { $0 }, 2)
        XCTAssertEqual(disk?.streamOffset, 3)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, disk?.savedAt)
        release.signal()
        await old.value
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, disk?.savedAt)
        XCTAssertNil(core.state.checkpoint.failure)
        await fake.finishStream()
    }

    func testE06E16PeriodicExplicitAndFinal() async throws {
        defer { cleanup() }
        let first = TestAsyncGate(), release = TestAsyncGate()
        let offsets = OSAllocatedUnfairLock(initialState: [UInt64]())
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { checkpoint, _ in
            offsets.withLock { $0.append(checkpoint.streamOffset) }
            if checkpoint.streamOffset == 1 {
                first.signal()
                await release.wait()
            }
        })
        let core = await start(store)
        await emit(.output(makeOutputSegment("a", at: 0)), core)
        await scheduler.advance(by: .seconds(2))
        await first.wait()
        let driver = core.driver
        let explicit = driver.startSaveCheckpointTaskForBoundary()
        await core.waitUntilParserIdle()
        XCTAssertEqual(driver.parserQueue.sync { driver.checkpointController.saves.active.first?.joined.first?.count }, 1)
        await fake.setDetachEvents([.output(makeOutputSegment("tail", at: 1)), .ended(exitCode: nil, error: nil)])
        await core.detach()
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(disk?.streamOffset, 5)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, disk?.savedAt)
        release.signal()
        await explicit.value
        XCTAssertEqual(offsets.withLock { $0 }, [1, 5])
        let final = await store.load(sessionID: id)
        XCTAssertEqual(final?.streamOffset, 5)
    }

    func testE18Encoding() async throws { try await failureFanout(.encoding) }
    func testE18Capacity() async throws { try await failureFanout(.capacityExceeded) }
    func testE18IO() async throws { try await failureFanout(.io) }

    private func failureFanout(_ failure: TerminalCheckpointFailure) async throws {
        defer { cleanup() }
        let store = TerminalCheckpointStore(directory: dir, capacity: failure == .capacityExceeded ? 1 : 256 << 20,
            renameFile: { _, _ in errno = EIO; return -1 })
        let core = await start(store, serialize: {
            if failure == .encoding { throw TerminalCheckpointStoreError.invalidCheckpoint }
            return try TerminalStateGuard().serializeState()
        })
        let driver = core.driver
        let tasks = driver.parserQueue.sync {
            (0..<64).map { _ in driver.startSaveCheckpointTaskForBoundary() }
        }
        for task in tasks {
            await task.value
            XCTAssertEqual(core.state.checkpoint.failure, failure)
            XCTAssertNil(core.state.checkpoint.lastSavedAt)
        }
        await fake.finishStream()
        await core.waitUntilParserIdle()
    }

    func testE19CancelAndPermanentRevocation() async throws {
        defer { cleanup() }
        let entered = TestAsyncGate(), release = TestAsyncGate(), finished = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            entered.signal()
            await release.wait()
        })
        let core = await start(store)
        core.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting { finished.signal() }
        let shared = core.driver.startSaveCheckpointTaskForBoundary()
        await entered.wait()
        let cancel = core.driver.startSaveCheckpointTaskForBoundary()
        await core.waitUntilParserIdle()
        cancel.cancel()
        await cancel.value
        await core.driver.revokePersistenceAndPublish()
        await shared.value
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        release.signal()
        await finished.wait()
        let disk = await store.load(sessionID: id)
        XCTAssertNil(disk)
        await fake.finishStream()
    }

    func testE19ReleaseWhileCommitting() async throws {
        defer { cleanup() }
        let entered = TestAsyncGate(), release = TestAsyncGate(), finished = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            entered.signal()
            await release.wait()
        })
        var owner: TerminalSessionCore? = await start(store)
        weak var released = owner
        owner?.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting { finished.signal() }
        let shared = try XCTUnwrap(owner?.driver.startSaveCheckpointTaskForBoundary())
        await entered.wait()
        owner = nil
        await shared.value
        XCTAssertNil(released)
        release.signal()
        await finished.wait()
        let disk = await store.load(sessionID: id)
        XCTAssertNil(disk)
        await fake.finishStream()
    }

    func testE20OlderSnapshotReachesStoreLast() async throws {
        defer { cleanup() }
        let entered = TestAsyncGate(), release = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir)
        let core = await start(store)
        let queue = core.driver.checkpointController.saves
        queue.beforeStore.withLock { hook in
            hook = { entered.signal(); await release.wait() }
        }
        let old = core.driver.startSaveCheckpointTaskForBoundary()
        await entered.wait()
        queue.beforeStore.withLock { $0 = nil }
        await emit(.output(makeOutputSegment("new", at: 0)), core)
        await core.saveCheckpoint()
        let savedAt = core.state.checkpoint.lastSavedAt
        XCTAssertNotNil(savedAt)
        queue.didStore.withLock { observer in
            observer = { outcome in XCTAssertEqual(outcome, .stale) }
        }
        release.signal()
        await old.value
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(disk?.streamOffset, 3)
        XCTAssertEqual(disk?.savedAt, savedAt)
        await fake.finishStream()
    }
}
#endif
