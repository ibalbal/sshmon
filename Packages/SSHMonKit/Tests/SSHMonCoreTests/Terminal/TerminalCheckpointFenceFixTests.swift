#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointFenceFixTests: XCTestCase {
    let size = TerminalSize(cols: 80, rows: 24)

    private func value(_ id: UUID = UUID(), pty: String = "pty", state: Data = Data([0xff])) -> TerminalCheckpoint {
        TerminalCheckpoint(sessionID: id, ptySessionID: pty, streamOffset: 0, shellGeneration: 1,
            accountID: "a", hostNodeID: "n", cols: 80, rows: 24, state: state,
            title: "", workingDirectory: nil, savedAt: Date())
    }

    func testOldContextAfterReloginCannotForget() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let old = try store.fixtureAccess("a", "n")
        try await store.removeAll(accountID: "a", using: old)
        let cp = value()
        try await store.save(cp)
        let core = TerminalSessionCore(id: cp.sessionID, transport: FakeTerminalPTYTransport(),
            appearance: makeIsolatedAppearance(), checkpoints: store, checkpointing: old.context,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(.init(ptySessionID: "pty", resumeOffset: 0)), initialSize: size)
        XCTAssertNil(core.checkpointAccess)
        let result = await core.forget(terminating: false)
        XCTAssertEqual(result, .removalFailed(hostExitConfirmed: false))
        let current = await store.load(sessionID: cp.sessionID)
        XCTAssertEqual(current, cp)
    }

    func testUnstartedForeignPTYCannotProtectExistingFile() async throws {
        let state = try TerminalStateGuard().serializeState()
        let a = value(pty: "PTY-A", state: state)
        let c = value(pty: "PTY-C", state: state)
        let capacity = try max(a.header().count, c.header().count) + state.count
        let (store, _) = makeIsolatedCheckpointStore(capacity: capacity)
        try await store.save(a)
        let b = TerminalSessionCore(id: a.sessionID, transport: FakeTerminalPTYTransport(),
            appearance: makeIsolatedAppearance(), checkpoints: store,
            checkpointing: try store.fixtureAccess(a.accountID, a.hostNodeID).context,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(.init(ptySessionID: "PTY-B", resumeOffset: 0)), initialSize: size)
        defer { withExtendedLifetime(b) {} }
        XCTAssertEqual(b.scope.binding?.identity.host, .managed("PTY-B"))
        try await store.save(c)
        let remaining = await store.all()
        XCTAssertEqual(remaining, [c])
    }

    func testDisplayedFirstSaveAndMigrationResistEviction() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(ptySessionID: "pty")),
            .output(makeOutputSegment("A", at: 0))], onDemand: { demand.signal() })
        let id = UUID()
        let core = TerminalSessionCore(id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: try store.fixtureAccess("a", "n").context,
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size,
            scheduler: ManualTerminalSessionScheduler())
        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        for i in 0...1 {
            if i == 1 {
                await fake.inject(.attached(makeTestAttachedInfo(ptySessionID: "new", replacedSession: true)))
                await demand.wait(count: 4)
                await core.waitUntilParserIdle()
            }
            await core.saveCheckpoint()
            let loaded = await store.load(sessionID: id)
            let a = try XCTUnwrap(loaded)
            XCTAssertEqual(a.ptySessionID, i == 0 ? "pty" : "new")
            let limited = TerminalCheckpointStore(directory: dir, capacity: try a.header().count + a.state.count + 64)
            do { try await limited.save(value(state: a.state)); XCTFail("evicted visible A") }
            catch TerminalCheckpointStoreError.capacityExceeded {}
            let after = await limited.load(sessionID: id)
            XCTAssertNotNil(after)
        }
        await core.detach()
    }

    func testInFlightCommitKeepsPeriodicDeadline() async throws {
        let entered = TestAsyncGate(), release = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            beforeCommit: { _, _ in entered.signal(); await release.wait() })
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(ptySessionID: "pty")),
            .output(makeOutputSegment("A", at: 0))], onDemand: { demand.signal() })
        let scheduler = ManualTerminalSessionScheduler()
        let id = UUID()
        let core = TerminalSessionCore(id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: try store.fixtureAccess("a", "n").context,
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size, scheduler: scheduler)
        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        let save = Task { await core.saveCheckpoint() }
        await entered.wait()
        await fake.inject(.output(makeOutputSegment("B", at: 1)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        let controller = core.driver.checkpointController
        let first = try XCTUnwrap(controller.parserQueue.sync { controller.firstDirtyAt })
        release.signal()
        await save.value
        await scheduler.advance(by: .seconds(1))
        await fake.inject(.output(makeOutputSegment("C", at: 2)))
        await demand.wait(count: 5)
        await core.waitUntilParserIdle()
        XCTAssertEqual(controller.parserQueue.sync { controller.firstDirtyAt }, first)
        let committed = TestAsyncGate()
        controller.saves.didStore.withLock { hook in
            hook = { _ in committed.signal() }
        }
        await scheduler.advance(by: .seconds(2))
        await committed.wait()
        let latest = await store.load(sessionID: id)
        XCTAssertEqual(latest?.streamOffset, 3)
        await core.detach()
    }

    func testSensitiveOwnerForgetsWithoutWriting() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let cp = value(state: try TerminalStateGuard().serializeState())
        try await store.save(cp)
        let access = try store.fixtureAccess("a", "n")
        let read = try await store.load(sessionID: cp.sessionID, using: access)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(ptySessionID: "pty", resumed: true)),
            .output(makeOutputSegment("private", at: 0))], onDemand: { demand.signal() })
        let core = TerminalSessionCore(id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: .init(login: access.login, hostNodeID: "n", policy: .doNotPersist(.sensitive)),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: read, initialSize: size)
        core.start()
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        await core.saveCheckpoint()
        let before = await store.load(sessionID: cp.sessionID)
        XCTAssertEqual(before, cp)
        let result = await core.forget(terminating: false)
        XCTAssertEqual(result, .forgotten)
        let after = await store.load(sessionID: cp.sessionID)
        XCTAssertNil(after)
    }

    func testCorruptCleanupReopensAfterPermissionRestored() async throws {
        let denied = OSAllocatedUnfairLock(initialState: true)
        let store = TerminalCheckpointStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            removeFile: { url in
                if denied.withLock({ $0 }) { throw POSIXError(.EACCES) }
                try FileManager.default.removeItem(at: url)
            })
        let cp = value()
        try await store.save(cp)
        let access = try store.fixtureAccess("a", "n")
        func open(_ transport: FakeTerminalPTYTransport) async throws -> TerminalSessionCore {
            let read = try await store.load(sessionID: cp.sessionID, using: access)
            let core = TerminalSessionCore(id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: access.context, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: try XCTUnwrap(read), initialSize: size)
            core.start()
            return core
        }
        let first = try await open(FakeTerminalPTYTransport())
        let failed = await waitUntil(first) { if case .ended = $0.state.link { return true }; return false }
        XCTAssertTrue(failed)
        denied.withLock { $0 = false }
        let started = TestAsyncGate()
        let fake = FakeTerminalPTYTransport(onStart: { intent in
            XCTAssertEqual(intent, .restore(.init(ptySessionID: "pty", resumeOffset: 0)))
            started.signal()
        })
        let second = try await open(fake)
        await started.wait()
        let remaining = await store.load(sessionID: cp.sessionID)
        XCTAssertNil(remaining)
        await second.detach()
    }
}
#endif
