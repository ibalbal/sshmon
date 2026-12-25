import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

#if DEBUG
private struct TestEncodingFailure: Error {}

private final class AtomicCounter: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    @discardableResult func increment() -> Int { lock.withLock { $0 += 1; return $0 } }
}

private final class DrivenTransport: Sendable {
    let fake: FakeTerminalPTYTransport
    private let demand: DemandLatch
    private let sent = OSAllocatedUnfairLock(initialState: 0)
    init(onStart: (@Sendable (AirTTYTerminalOpenIntent) async -> Void)? = nil) {
        let latch = DemandLatch(); self.demand = latch
        self.fake = FakeTerminalPTYTransport(onDemand: { latch.signal() }, onStart: onStart)
    }
    func emit(_ event: AirTTYTerminalEvent) async {
        let target = sent.withLock { $0 += 1; return $0 + 1 }
        await fake.inject(event); await demand.wait(count: target)
    }
}

@MainActor
final class TerminalCheckpointDriverTests: XCTestCase {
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
        id: UUID = UUID(), transport: any TerminalPTYTransport, store: TerminalCheckpointStore,
        context: TestCheckpointSpec? = makeTestCheckpointContext(), hosting: TerminalHosting = .localDaemon,
        restoring: TerminalCheckpoint? = nil, restorationMode: TerminalRestorationMode = .automatic,
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        dateClock: ManualCheckpointDateClock = ManualCheckpointDateClock(),
        framePublishInterval: Duration = .zero, initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        serializeStateOverride: (@Sendable () throws -> Data)? = nil
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context?.signedIn(to: store), hostingResolver: TestHostingResolver(hosting),
            restoring: restoring, restorationMode: restorationMode, initialSize: initialSize,
            scheduler: scheduler, dateProvider: dateClock.provider,
            framePublishInterval: framePublishInterval, serializeStateOverride: serializeStateOverride
        )
    }

    private func screenLines(of core: TerminalSessionCore) -> [String] {
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        return renderFrameLines(frame)
    }

    private func makeSeed(id: UUID, pty: String?, offset: UInt64, gen: UInt64?) throws -> TerminalCheckpoint {
        TerminalCheckpoint(
            sessionID: id, ptySessionID: pty, streamOffset: offset, shellGeneration: gen,
            accountID: "acct-test", hostNodeID: "node-local", cols: 80, rows: 24,
            state: try TerminalStateGuard().serializeState(), title: "", workingDirectory: nil,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private func makeRestoredCore(
        id: UUID, store: TerminalCheckpointStore, checkpoint: TerminalCheckpoint
    ) async -> (TerminalSessionCore, DrivenTransport) {
        let started = TestAsyncGate()
        let transport = DrivenTransport(onStart: { _ in started.signal() })
        let core = makeCore(id: id, transport: transport.fake, store: store, restoring: checkpoint)
        core.start(); await started.wait()
        return (core, transport)
    }

    // MARK: - Section A: Snapshot Consistency & Round-Trip

    func testCheckpointCapturesOneParsedSliceBoundary() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-slice")))
        await core.waitUntilParserIdle()

        // 160+ KiB spans multiple 64 KiB parse slices so Slice 1 ends strictly before full segment.
        let fullText = "SLICE1-HEAD\r\n" + String(repeating: "A", count: 70_000) + "\r\n"
            + String(repeating: "B", count: 70_000) + "\r\nSLICE-TAIL-ONLY\r\n"
        let fullBytes = Data(fullText.utf8)
        let capturedTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let fired = AtomicCounter()
        let driverRef = core.driver
        driverRef.setAfterSliceHookForTesting { [weak driverRef] in
            guard fired.increment() == 1, let driver = driverRef else { return }
            driver.setAfterSliceHookForTesting(nil)
            capturedTask.withLock { $0 = driver.startSaveCheckpointTaskForBoundary() }
        }

        await transport.emit(.output(AirTTYTerminalOutput(
            bytes: fullBytes, kind: .live, offsets: 0..<UInt64(fullBytes.count), shellGeneration: 1
        )))
        await core.waitUntilParserIdle()
        let boundaryTask = try XCTUnwrap(capturedTask.withLock { $0 })
        await boundaryTask.value

        let saved = try await loadRequired(store, sessionID)
        XCTAssertGreaterThan(saved.streamOffset, 0)
        XCTAssertLessThan(saved.streamOffset, UInt64(fullBytes.count))
        XCTAssertEqual(saved.ptySessionID, "pty-slice")
        XCTAssertEqual(saved.shellGeneration, 1)

        let transportB = DrivenTransport()
        let coreB = makeCore(id: sessionID, transport: transportB.fake, store: store, restoring: saved)
        coreB.start()
        let restoredB = await waitUntil(coreB) { if case .restored = $0.state.link { return true }; return false }
        XCTAssertTrue(restoredB)
        let beforeTail = await coreB.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 5000, endCol: 80))
        XCTAssertTrue(beforeTail.contains("SLICE1-HEAD"))
        XCTAssertFalse(beforeTail.contains("SLICE-TAIL-ONLY"))

        let remainder = fullBytes.subdata(in: Int(saved.streamOffset)..<fullBytes.count)
        await transportB.emit(.attached(makeTestAttachedInfo(
            ptySessionID: "pty-slice", resumed: true,
            replayFrom: saved.streamOffset, replayUntil: UInt64(fullBytes.count), shellGeneration: 1
        )))
        await transportB.emit(.output(AirTTYTerminalOutput(
            bytes: remainder, kind: .replay, offsets: saved.streamOffset..<UInt64(fullBytes.count), shellGeneration: 1
        )))
        await transportB.emit(.replayEnded(at: UInt64(fullBytes.count)))
        await coreB.waitUntilParserIdle()

        XCTAssertEqual(coreB.metrics.parsedOffset, core.metrics.parsedOffset)
        XCTAssertEqual(screenLines(of: coreB), screenLines(of: core))
        await core.detach(); await coreB.detach()
    }

    func testCheckpointUsesParserMetadataBeforeMainPublication() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-meta-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let capturedBox = OSAllocatedUnfairLock<TerminalCheckpoint?>(initialState: nil)
        let entered = TestAsyncGate(), release = TestAsyncGate(), committed = TestAsyncGate()
        let store = TerminalCheckpointStore(
            directory: dir,
            renameFile: { src, dst in
                let rc = Darwin.rename(src, dst)
                if rc == 0 { committed.signal() }
                return rc
            },
            beforeCommit: { cp, _ in
                capturedBox.withLock { $0 = cp }; entered.signal(); await release.wait()
            }
        )

        let transport = DrivenTransport(), scheduler = ManualTerminalSessionScheduler(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store, scheduler: scheduler, framePublishInterval: .seconds(60))
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-meta")))
        await transport.emit(.output(makeOutputSegment("\u{1b}]7;file://mac/Users/demo/repo\u{07}\u{1b}]2;ParserOnlyTitle\u{07}ready\r\n", at: 0)))
        await transport.emit(.outputSize(cols: 100, rows: 30, atOffset: 0))
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.state.title, ""); XCTAssertNil(core.state.workingDirectory)

        await scheduler.advance(by: .seconds(2)); await entered.wait()
        XCTAssertEqual(core.state.title, ""); XCTAssertNil(core.state.workingDirectory)
        let captured = try XCTUnwrap(capturedBox.withLock { $0 })
        XCTAssertEqual(captured.title, "ParserOnlyTitle"); XCTAssertEqual(captured.workingDirectory, "/Users/demo/repo")
        XCTAssertEqual(captured.cols, 100); XCTAssertEqual(captured.rows, 30)

        release.signal(); await committed.wait()
        let loaded = try await loadRequired(store, sessionID)
        XCTAssertEqual(loaded.title, "ParserOnlyTitle"); XCTAssertEqual(loaded.workingDirectory, "/Users/demo/repo")
        XCTAssertEqual(loaded.cols, 100); XCTAssertEqual(loaded.rows, 30)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(60))
        XCTAssertEqual(core.state.title, "ParserOnlyTitle")
        await core.detach()
    }

    func testCheckpointRoundTripPreservesTerminalState() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transportA = DrivenTransport(), sessionID = UUID(), size = TerminalSize(cols: 80, rows: 10)
        let coreA = makeCore(id: sessionID, transport: transportA.fake, store: store, initialSize: size)
        coreA.start()
        await transportA.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-rt")))

        var stream = "\u{1b}]7;file://mac/tmp/proj\u{07}\u{1b}]2;BuildTask\u{07}\u{1b}[?2004h"
        for i in 1...25 { stream += "HIST-\(i)\r\n" }
        stream += "\u{1b}[38;2;255;128;64mCOLORED\u{1b}[0m \u{1b}]8;;https://example.com\u{07}LINK\u{1b}]8;;\u{07}\r\nPROMPT> "
        await transportA.emit(.output(makeOutputSegment(stream, at: 0)))
        await coreA.waitUntilParserIdle()
        coreA.scroll(.lines(-6))
        let expectedScroll = coreA.state.scroll
        XCTAssertTrue(expectedScroll.isUserScrolling)
        await coreA.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        let coreB = makeCore(id: sessionID, transport: FakeTerminalPTYTransport(), store: store, restoring: cp, restorationMode: .historyOnly, initialSize: size)
        coreB.start(); let restoredB = await waitUntil(coreB) { $0.state.isHistoryOnly }; XCTAssertTrue(restoredB)
        XCTAssertEqual(coreB.state.title, "BuildTask"); XCTAssertEqual(coreB.state.workingDirectory, "/tmp/proj")
        XCTAssertEqual(coreB.state.scroll.topLine, expectedScroll.topLine); XCTAssertTrue(coreB.state.scroll.isUserScrolling)
        XCTAssertEqual(screenLines(of: coreB), screenLines(of: coreA))

        let row = try XCTUnwrap(coreB.driver.parserQueue.sync { coreB.stateGuard.readContent { $0.sessionRow(at: 0) } })
        let request = TerminalAnchoredSelectionRequest(bufferGeneration: row.bufferGeneration,
            historyTrimBaseline: row.historyTrimBaseline, startHistoryRow: row.historyRow, startCol: 0,
            endHistoryRow: row.historyRow, endCol: 6, startReflowGeneration: row.reflowGeneration)
        XCTAssertEqual(coreB.select(request), .applied(.init(startRow: 0, startCol: 0, endRow: 0, endCol: 6)))
        let copied = await coreB.selectedText()
        XCTAssertEqual(copied, "HIST-1")
        let fullHistory = await coreB.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 100, endCol: 80))
        XCTAssertTrue(fullHistory.contains("HIST-1") && fullHistory.contains("COLORED LINK") && fullHistory.contains("PROMPT>"))
        let modesA = coreA.stateGuard.readContent { ($0.bracketedPasteMode, $0.buffer.x, $0.buffer.y, $0.isCurrentBufferAlternate) }
        let modesB = coreB.stateGuard.readContent { ($0.bracketedPasteMode, $0.buffer.x, $0.buffer.y, $0.isCurrentBufferAlternate) }
        XCTAssertEqual(modesB.0, modesA.0); XCTAssertEqual(modesB.1, modesA.1)
        XCTAssertEqual(modesB.2, modesA.2); XCTAssertFalse(modesB.3)
        var frameA = TerminalRenderFrame(), frameB = TerminalRenderFrame()
        _ = coreA.renderSource.copyFrame(into: &frameA); _ = coreB.renderSource.copyFrame(into: &frameB)
        XCTAssertEqual(frameB.lines.map { $0.cells.map(\.attribute) }, frameA.lines.map { $0.cells.map(\.attribute) })
        XCTAssertEqual(frameB.lines.map { $0.cells.map(\.hasPayload) }, frameA.lines.map { $0.cells.map(\.hasPayload) })

        await transportA.emit(.output(makeOutputSegment("\u{1b}[?1049h\u{1b}[2J\u{1b}[1;1HALT-ACTIVE", at: coreA.metrics.parsedOffset)))
        await coreA.waitUntilParserIdle(); await coreA.saveCheckpoint()
        let cpAlt = try await loadRequired(store, sessionID)
        let coreAlt = makeCore(id: sessionID, transport: FakeTerminalPTYTransport(), store: store, restoring: cpAlt, restorationMode: .historyOnly, initialSize: size)
        coreAlt.start(); let restoredAlt = await waitUntil(coreAlt) { $0.state.isHistoryOnly }; XCTAssertTrue(restoredAlt)
        XCTAssertTrue(coreAlt.stateGuard.readContent { $0.isCurrentBufferAlternate })
        XCTAssertEqual(screenLines(of: coreAlt).first, "ALT-ACTIVE")
        await coreA.detach(); await coreB.detach(); await coreAlt.detach()
    }

    func testCheckpointEncodingFailureKeepsLastValidFile() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let clock = ManualCheckpointDateClock(Date(timeIntervalSince1970: 1_700_000_100))
        enum Mode: Sendable { case normal, throwError, emptyData }
        let modeLock = OSAllocatedUnfairLock(initialState: Mode.normal)
        let guardBox = OSAllocatedUnfairLock<TerminalStateGuard?>(initialState: nil)
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store, dateClock: clock) {
            switch modeLock.withLock({ $0 }) {
            case .normal: return try guardBox.withLock({ $0 })!.serializeState()
            case .throwError: throw TestEncodingFailure()
            case .emptyData: return Data()
            }
        }
        guardBox.withLock { $0 = core.stateGuard }
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-enc")))
        await transport.emit(.output(makeOutputSegment("VALID-1\r\n", at: 0)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let fileURL = dir.appendingPathComponent("\(sessionID.uuidString).checkpoint")
        let validBytes = try Data(contentsOf: fileURL)
        let t1 = clock.now
        XCTAssertEqual(core.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: t1, failure: nil))

        clock.advance(by: 60); modeLock.withLock { $0 = .throwError }
        await transport.emit(.output(makeOutputSegment("MORE-OUTPUT\r\n", at: core.metrics.parsedOffset)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()
        XCTAssertEqual(core.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: t1, failure: .encoding))
        XCTAssertEqual(try Data(contentsOf: fileURL), validBytes)
        XCTAssertTrue(screenLines(of: core).contains("MORE-OUTPUT"))

        let publishBefore = core.statePublishCount
        modeLock.withLock { $0 = .emptyData }
        await core.saveCheckpoint()
        XCTAssertEqual(core.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: t1, failure: .encoding))
        XCTAssertEqual(core.statePublishCount, publishBefore)

        clock.advance(by: 60); modeLock.withLock { $0 = .normal }
        await core.saveCheckpoint()
        XCTAssertEqual(core.state.checkpoint, TerminalCheckpointStatus(eligibility: .enabled, lastSavedAt: clock.now, failure: nil))
        XCTAssertNotEqual(try Data(contentsOf: fileURL), validBytes)
        await core.detach()
    }

    // MARK: - Section C: Offsets, Generations, Gaps & Cold Restore Continuity

    func testGapAdvancesCheckpointOffsetWithoutRealOutput() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gap")))
        await transport.emit(.output(makeOutputSegment("hello", at: 0, shellGeneration: 2)))
        await transport.emit(.streamGap(resumeAt: 100))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        XCTAssertEqual(cp.streamOffset, 100); XCTAssertEqual(cp.shellGeneration, 2)
        await core.detach()
    }

    func testCheckpointImmediatelyAfterGapCanRestoreAgain() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let sessionID = UUID(), tA = DrivenTransport()
        let coreA = makeCore(id: sessionID, transport: tA.fake, store: store)
        coreA.start()
        await tA.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gap2")))
        await tA.emit(.output(makeOutputSegment("BEFORE\r\n", at: 0, shellGeneration: 1)))
        await tA.emit(.streamGap(resumeAt: 256))
        await coreA.waitUntilParserIdle(); await coreA.saveCheckpoint(); await coreA.detach()

        let cp = try await loadRequired(store, sessionID)
        let (coreB, tB) = await makeRestoredCore(id: sessionID, store: store, checkpoint: cp)

        let calls = await tB.fake.calls
        XCTAssertEqual(calls.first, .start(.restore(AirTTYPTYResume(
            ptySessionID: "pty-gap2", resumeOffset: 256, attachIntent: .observe, controlLease: nil
        ))))
        await tB.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gap2", resumed: true, replayFrom: 256, replayUntil: 256, shellGeneration: 1)))
        await tB.emit(.output(makeOutputSegment("AFTER\r\n", at: 256, shellGeneration: 1)))
        await coreB.waitUntilParserIdle()
        XCTAssertFalse(coreB.state.restoreGap); XCTAssertEqual(coreB.metrics.parsedOffset, 263)
        XCTAssertEqual(screenLines(of: coreB).prefix(2), ["BEFORE", "AFTER"])
        await coreB.detach()
    }

    func testSyntheticRecoveryChangesNeitherOffsetNorGeneration() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-syn")))
        await transport.emit(.output(makeOutputSegment("ABC", at: 0, shellGeneration: 1)))
        await transport.emit(.streamGap(resumeAt: 50))
        await transport.emit(.output(makeSyntheticSegment("\r\nSYNTHETIC-OK", at: 50, shellGeneration: 99)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        XCTAssertEqual(cp.streamOffset, 50); XCTAssertEqual(cp.shellGeneration, 1)
        XCTAssertTrue(screenLines(of: core).contains("SYNTHETIC-OK"))
        await core.detach()
    }

    func testReplayEndedDoesNotRepairParsedOffset() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-re", replayFrom: 0, replayUntil: 20)))
        await transport.emit(.output(makeOutputSegment("0123456789", kind: .replay, at: 0, shellGeneration: 1)))
        await transport.emit(.replayEnded(at: 20))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        XCTAssertEqual(core.metrics.parsedOffset, 10); XCTAssertEqual(cp.streamOffset, 10)
        await core.detach()
    }

    func testCheckpointTracksProducingGenerationAcrossReplay() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gen", replayFrom: 0, replayUntil: 8, shellGeneration: 3)))

        await transport.emit(.output(makeOutputSegment("G1\r\n", kind: .replay, at: 0, shellGeneration: 1)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()
        let cp1 = try await loadRequired(store, sessionID); XCTAssertEqual(cp1.shellGeneration, 1)

        await transport.emit(.output(makeOutputSegment("G2\r\n", kind: .replay, at: 4, shellGeneration: 2)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()
        let cp2 = try await loadRequired(store, sessionID); XCTAssertEqual(cp2.shellGeneration, 2)

        await transport.emit(.replayEnded(at: 8))
        await transport.emit(.output(makeOutputSegment("G3\r\n", kind: .live, at: 8, shellGeneration: 3)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()
        let cp3 = try await loadRequired(store, sessionID); XCTAssertEqual(cp3.shellGeneration, 3)
        await core.detach()
    }

    func testShellReplacementWithoutOutputKeepsCheckpointGeneration() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-sr", shellGeneration: 1)))
        await transport.emit(.output(AirTTYTerminalOutput(bytes: Data(), kind: .live, offsets: 0..<0, shellGeneration: 5)))
        await core.waitUntilParserIdle(); XCTAssertNil(core.metrics.parsedShellGeneration)

        await transport.emit(.output(makeOutputSegment("OLD", at: 0, shellGeneration: 1)))
        await transport.emit(.shellReplaced(generation: 2))
        await transport.emit(.output(AirTTYTerminalOutput(bytes: Data(), kind: .live, offsets: 3..<3, shellGeneration: 2)))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        XCTAssertEqual(core.metrics.writableShellGeneration, 2)
        XCTAssertEqual(core.metrics.parsedShellGeneration, 1); XCTAssertEqual(cp.shellGeneration, 1)
        await core.detach()
    }

    func testReplacedSessionDropsPreviousPTYBaseline() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let sessionID = UUID()
        let seed = try makeSeed(id: sessionID, pty: "pty-old", offset: 500, gen: 3)
        let (core, transport) = await makeRestoredCore(id: sessionID, store: store, checkpoint: seed)

        await transport.emit(.attached(makeTestAttachedInfo(
            ptySessionID: "pty-new", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: true
        )))
        await core.waitUntilParserIdle(); await core.saveCheckpoint()

        let cp = try await loadRequired(store, sessionID)
        XCTAssertEqual(cp.ptySessionID, "pty-new"); XCTAssertEqual(cp.streamOffset, 0)
        XCTAssertNil(cp.shellGeneration); XCTAssertTrue(core.state.shellReplacedNotice)
        await core.detach()
    }

    func testColdGenerationMismatchProducesOneNotice() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let id1 = UUID()
        let (core1, t1) = await makeRestoredCore(id: id1, store: store, checkpoint: try makeSeed(id: id1, pty: "pty-gm1", offset: 10, gen: 1))
        await t1.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gm1", resumed: true, replayFrom: 10, replayUntil: 10, shellGeneration: 2)))
        await core1.waitUntilParserIdle()
        XCTAssertTrue(core1.state.shellReplacedNotice)
        let replaced1 = core1.recentFeedbackEvents.filter { $0.kind == .shellReplaced }
        XCTAssertEqual(replaced1.count, 1); XCTAssertEqual(replaced1.first?.count, 1)
        XCTAssertEqual(core1.metrics.parsedShellGeneration, 1); XCTAssertEqual(core1.metrics.writableShellGeneration, 2)
        await core1.detach()

        let id2 = UUID()
        let (core2, t2) = await makeRestoredCore(id: id2, store: store, checkpoint: try makeSeed(id: id2, pty: "pty-gm2", offset: 0, gen: nil))
        await t2.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-gm2", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 2)))
        await core2.waitUntilParserIdle()
        XCTAssertFalse(core2.state.shellReplacedNotice)
        XCTAssertTrue(core2.recentFeedbackEvents.filter { $0.kind == .shellReplaced }.isEmpty)
        await core2.detach()
    }

    func testOldPTYSaveCannotOverwriteReplacedSession() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-cp-oldpty-\(UUID().uuidString)")
        defer { cleanup(dir) }
        let oldEntered = TestAsyncGate(), oldRelease = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { cp, _ in
            if cp.ptySessionID == "pty-1" { oldEntered.signal(); await oldRelease.wait() }
        })
        let transport = DrivenTransport(), sessionID = UUID()
        let core = makeCore(id: sessionID, transport: transport.fake, store: store)
        core.start()
        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-1")))
        await transport.emit(.output(makeOutputSegment("OLD-PTY", at: 0)))
        await core.waitUntilParserIdle()

        let staleSave = Task { await core.saveCheckpoint() }
        await oldEntered.wait()

        await transport.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-2", replacedSession: true)))
        await transport.emit(.output(makeOutputSegment("NEW-PTY", at: 0)))
        await core.waitUntilParserIdle()

        oldRelease.signal(); await staleSave.value
        let diskBeforeNewSave = await store.load(sessionID: sessionID)
        XCTAssertNil(diskBeforeNewSave); XCTAssertNil(core.state.checkpoint.failure)

        await core.saveCheckpoint()
        let loaded = try await loadRequired(store, sessionID)
        XCTAssertEqual(loaded.ptySessionID, "pty-2")
        await core.detach()
    }

    func testTwoConsecutiveColdRestoresPreserveExactOutput() async throws {
        let (store, dir) = makeIsolatedCheckpointStore(); defer { cleanup(dir) }
        let sessionID = UUID(), tA = DrivenTransport()
        let coreA = makeCore(id: sessionID, transport: tA.fake, store: store)
        coreA.start()
        await tA.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-chain")))
        let segA = "LINE-A1\r\nLINE-A2\r\n"
        await tA.emit(.output(makeOutputSegment(segA, at: 0, shellGeneration: 1)))
        await coreA.waitUntilParserIdle(); await coreA.detach()
        let cp1 = try await loadRequired(store, sessionID)
        XCTAssertEqual(cp1.streamOffset, UInt64(segA.utf8.count))

        let (coreB, tB) = await makeRestoredCore(id: sessionID, store: store, checkpoint: cp1)
        await tB.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-chain", resumed: true, replayFrom: cp1.streamOffset, replayUntil: cp1.streamOffset, shellGeneration: 1)))
        let segB = "LINE-B1\r\nLINE-B2\r\n"
        await tB.emit(.output(makeOutputSegment(segB, at: cp1.streamOffset, shellGeneration: 1)))
        await coreB.waitUntilParserIdle(); await coreB.detach()
        let cp2 = try await loadRequired(store, sessionID)
        XCTAssertEqual(cp2.streamOffset, cp1.streamOffset + UInt64(segB.utf8.count))

        let (coreC, tC) = await makeRestoredCore(id: sessionID, store: store, checkpoint: cp2)
        await tC.emit(.attached(makeTestAttachedInfo(ptySessionID: "pty-chain", resumed: true, replayFrom: cp2.streamOffset, replayUntil: cp2.streamOffset, shellGeneration: 1)))
        let segC = "LINE-C1\r\n"
        await tC.emit(.output(makeOutputSegment(segC, at: cp2.streamOffset, shellGeneration: 1)))
        await coreC.waitUntilParserIdle()
        XCTAssertEqual(coreC.metrics.parsedOffset, cp2.streamOffset + UInt64(segC.utf8.count))
        XCTAssertEqual(screenLines(of: coreC).prefix(5), ["LINE-A1", "LINE-A2", "LINE-B1", "LINE-B2", "LINE-C1"])
        await coreC.detach()
    }
}
#endif
