#if DEBUG && os(macOS)
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointStartRevocationTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 24)
    private let target = AirTTYConnectionTarget(serverID: "f4", local: true, host: "", port: 0, username: "")

    private func attachment(_ service: any ConnectionService) -> AirTTYTerminalAttachment {
        .init(service: service, target: target, size: size, term: "xterm-256color",
              name: "f4", labels: [:], requestContext: .init(source: .background))
    }

    private func core(_ attachment: AirTTYTerminalAttachment, store: TerminalCheckpointStore,
                      branch: Int, pty: String = "pty") async throws -> TerminalSessionCore {
        let context = makeTestCheckpointContext()
        let id = UUID()
        var read: AirTTYCheckpointRead?
        if branch < 3 {
            let guardState = TerminalStateGuard()
            _ = guardState.feed(Array("private".utf8)[...])
            _ = guardState.drainEvents()
            let state = branch == 0 ? try guardState.serializeState() : Data([1, 2, 3])
            let checkpoint = TerminalCheckpoint(sessionID: id, ptySessionID: branch == 2 ? nil : pty,
                streamOffset: 0, shellGeneration: branch == 2 ? nil : 1,
                accountID: context.accountID, hostNodeID: context.hostNodeID, cols: 80, rows: 24,
                state: state, title: "secret", workingDirectory: "/private", savedAt: Date())
            try await store.save(checkpoint)
            let access = try store.fixtureAccess(context.accountID, context.hostNodeID)
            read = try await store.load(sessionID: id, using: access)
            XCTAssertNotNil(read)
        }
        return TerminalSessionCore(id: id, transport: attachment, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read, opening: branch == 3 ? .restore(.init(ptySessionID: pty, resumeOffset: 0)) : .new,
            initialSize: size)
    }

    private func revoke(_ core: TerminalSessionCore, store: TerminalCheckpointStore) async throws {
        let access = try XCTUnwrap(core.checkpointAccess)
        let source = core.renderSource
        try await store.removeAll(accountID: access.context.accountID, using: access)
        core.reconnectNow()
        core.start()
        var frame = TerminalRenderFrame()
        _ = source.copyFrame(into: &frame)
        XCTAssertTrue(frame.isAccessRevoked)
        XCTAssertTrue(core.state.title.isEmpty)
        XCTAssertNil(core.state.workingDirectory)
        if case .restored = core.state.link { XCTFail("late restore") }
        XCTAssertTrue(core.recentFeedbackEvents.isEmpty)
    }

    func testB14B15RevocationDuringQueuedReadsAndLateFeedback() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let transport = FakeTerminalPTYTransport()
        let session = TerminalSessionCore(transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext().signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size)
        session.start()
        session.start()
        await transport.inject(.attached(makeTestAttachedInfo(accessScope: .owner)))
        await transport.inject(.output(makeOutputSegment("secret", at: 0, shellGeneration: 1)))
        let ready = await waitUntil(session) { $0.metrics.parsedOffset == 6 }
        XCTAssertTrue(ready)
        session.select(.all)
        let queue = session.driver.parserQueue
        queue.suspend()
        let admitted = TestAsyncGate()
        let selection = Task { @MainActor in await session.selectedText() }
        let search = Task { @MainActor in await session.search(.init(text: "secret")) }
        let text = Task { @MainActor in
            admitted.signal()
            return await session.screenText(range: .init(startRow: 0, startCol: 0, endRow: 0, endCol: 6))
        }
        await admitted.wait()
        await transport.inject(.shellReplaced(generation: 2))
        do { try await revoke(session, store: store) }
        catch { queue.resume(); throw error }
        queue.resume()
        let results = await (selection.value, search.value, text.value)
        XCTAssertNil(results.0)
        XCTAssertEqual(results.1.matchCount, 0)
        XCTAssertEqual(results.2, "")
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.metrics.parsedOffset, 0)
        XCTAssertTrue(session.recentFeedbackEvents.isEmpty)
        await transport.finishStream()
    }

    func testB05B06ActorEntryAndFinalConsumptionAllBranches() async throws {
        for branch in 0...4 {
            for entry in [true, false] {
                let fake = FakeConnectionService()
                let transport = attachment(fake)
                let (store, _) = makeIsolatedCheckpointStore()
                let session = try await core(transport, store: store, branch: branch)
                let reached = TestAsyncGate(), release = TestAsyncGate()
                let barrier: @Sendable () async -> Void = { await release.wait { reached.signal() } }
                await transport.pauseStart(entry: entry ? barrier : nil, commit: entry ? nil : barrier)
                session.start()
                await reached.wait()
                try await revoke(session, store: store)
                release.signal()
                await session.readerTaskLock.withLock { $0 }?.value
                let task = await transport.task
                XCTAssertNil(task)
                XCTAssertTrue(fake.openedPTYRequests.isEmpty)
            }
        }
    }

    func testR5B07B08BeforeOpeningAndLateHandle() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "r5")
        defer { fixture.stop() }
        let netd = try await fixture.startNetd()
        let client = fixture.makeClient()
        let pty = try await client.openPTY(target, size: size, term: "xterm-256color",
            name: "host", labels: [:], interactive: false, requestContext: .init(source: .background))
        let id = try XCTUnwrap(pty.ptySessionID)
        let host = RealControllerPTYDriver(handle: pty)
        for late in [false, true] {
            let transport = attachment(fixture.makeClient())
            let installed = OSAllocatedUnfairLock(initialState: 0)
            await transport.setInstallationHook { _ in installed.withLock { $0 += 1 } }
            let reached = TestAsyncGate(), release = TestAsyncGate()
            let barrier: @Sendable () async -> Void = { await release.wait { reached.signal() } }
            await transport.pauseStart(commit: late ? nil : barrier, handle: late ? barrier : nil)
            let (store, _) = makeIsolatedCheckpointStore()
            let session = try await core(transport, store: store, branch: 0, pty: id)
            session.start()
            await reached.wait()
            let running = await transport.task
            XCTAssertEqual(running != nil, late)
            try await revoke(session, store: store)
            await transport.stopRevokedLifecycle()
            release.signal()
            _ = await running?.value
            await session.readerTaskLock.withLock { $0 }?.value
            let handle = await transport.handle
            XCTAssertNil(handle)
            XCTAssertEqual(installed.withLock { $0 }, 0)
            let sessions = try await client.ptySessions.list()
            XCTAssertEqual(sessions.map(\.ptySessionID), [id])
            XCTAssertTrue(netd.isRunning)
            print("R5 pty=\(id) late=\(late) opening=\(running != nil) installs=0 shells=\(sessions.count)")
        }
        await host.close()
    }
}
#endif
