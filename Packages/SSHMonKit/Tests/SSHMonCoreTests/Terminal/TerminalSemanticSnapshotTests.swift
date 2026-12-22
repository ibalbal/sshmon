#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSemanticSnapshotTests: XCTestCase {
    private static let controllerState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-sem")

    private func makeCore(
        id: UUID = UUID(), transport: any TerminalPTYTransport, size: TerminalSize = TerminalSize(cols: 80, rows: 12),
        scrollbackLines: Int = 10_000, plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        callbacks: TerminalSessionPlatformCallbacks = .init(), scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        framePublishInterval: Duration = .zero, checkpoints: TerminalCheckpointStore = makeIsolatedCheckpointStore().store,
        checkpointing: TerminalCheckpointContext? = nil, restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(scrollbackLines: scrollbackLines),
            checkpoints: checkpoints, checkpointing: checkpointing, hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read?.value, read: read, restorationMode: restorationMode, opening: .new,
            plugins: plugins, initialSize: size, platformCallbacks: callbacks, scheduler: scheduler, framePublishInterval: framePublishInterval
        )
    }

    private func makeConfig(revision: UInt64, cols: Int, rows: Int, scrollbackLines: Int = 1_000) -> TerminalEngineConfiguration {
        let layout = TerminalLayoutSnapshot(
            revision: revision, drawableSize: TerminalPixelSize(width: cols * 16, height: rows * 32), scale: 2,
            cellMetrics: TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2, baselinePoints: 12), columns: cols, rows: rows
        )
        let palette = TerminalEnginePalette(
            ansi16: Array(repeating: TerminalFrameColor(red: 0, green: 0, blue: 0), count: 16),
            foreground: TerminalFrameColor(red: 65535, green: 65535, blue: 65535), background: TerminalFrameColor(red: 0, green: 0, blue: 0)
        )
        return TerminalEngineConfiguration(revision: revision, layout: layout, palette: palette, scrollbackLines: scrollbackLines, cursorStyle: .blinkBlock, osc52Policy: .allow)
    }

    private func osc133Command(prompt: String = "$ ", cmd: String, output: String, exitCode: Int? = 0) -> String {
        "\u{1b}]133;A\u{07}\(prompt)\u{1b}]133;B\u{07}\(cmd)\r\n\u{1b}]133;C\u{07}\(output)\u{1b}]133;D\(exitCode.map { ";\($0)" } ?? "")\u{07}"
    }

    private func feed(
        _ text: String, offset: inout UInt64, demandCount: inout Int,
        into fake: FakeTerminalPTYTransport, demand: DemandLatch, core: TerminalSessionCore, shellGeneration: UInt64 = 1
    ) async {
        let seg = makeOutputSegment(text, at: offset, shellGeneration: shellGeneration)
        offset = seg.offsets.upperBound; demandCount += 1
        await fake.inject(.output(seg)); await demand.wait(count: demandCount); await core.waitUntilParserIdle()
    }

    private func assertCommandOutputError(
        _ expected: TerminalSemanticReadError, core: TerminalSessionCore, blockID: UInt64, revision: UInt64,
        includeCommand: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await core.commandOutput(blockID: blockID, revision: revision, includeCommand: includeCommand)
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as TerminalSemanticReadError { XCTAssertEqual(error, expected, file: file, line: line) }
        catch { XCTFail("Unexpected error \(error)", file: file, line: line) }
    }

    // MARK: - §8.2 Semantic Snapshot Coordinates & Revision Advancement

    func testSemanticSnapshotSameInstantCoordinatesAndRevisionAdvancement() async throws {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-sem-1"))], onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, size: TerminalSize(cols: 40, rows: 6), scrollbackLines: 4)
        core.start()
        var dc = 2
        await demand.wait(count: dc)
        await core.waitUntilParserIdle()

        let initialSnap = await core.semanticSnapshot()
        XCTAssertEqual(initialSnap.sessionID, core.id)
        XCTAssertEqual(initialSnap.revision, core.state.semanticRevision)
        XCTAssertGreaterThan(initialSnap.revision, 0)
        XCTAssertEqual(initialSnap.historyTrimBaseline, 0); XCTAssertTrue(initialSnap.blocks.isEmpty)

        var offset: UInt64 = 0
        await feed("plain line 0\r\nplain line 1\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        XCTAssertEqual(core.state.semanticRevision, initialSnap.revision)

        await feed("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo run\r\n\u{1b}]133;C\u{07}", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let revAtC = core.state.semanticRevision; XCTAssertGreaterThan(revAtC, initialSnap.revision)
        await feed("row-1\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let revRow1 = core.state.semanticRevision; XCTAssertGreaterThan(revRow1, revAtC)
        await feed("row-2\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let revRow2 = core.state.semanticRevision; XCTAssertGreaterThan(revRow2, revRow1)
        await feed("\u{1b}]133;D;0\u{07}", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let revFinished = core.state.semanticRevision; XCTAssertGreaterThan(revFinished, revRow2)

        await feed("\u{1b}]133;D;0\u{07}after-plain\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        XCTAssertEqual(core.state.semanticRevision, revFinished)

        let snapFinished = await core.semanticSnapshot()
        XCTAssertEqual(snapFinished.revision, revFinished); XCTAssertEqual(snapFinished.blocks.count, 1)
        XCTAssertEqual(snapFinished.blocks[0].phase, .finished); XCTAssertEqual(snapFinished.blocks[0].commandText, "echo run")
        XCTAssertEqual(snapFinished.blocks[0].exitCode, 0)
        let extracted = try await core.commandOutput(blockID: snapFinished.blocks[0].id, revision: snapFinished.revision, includeCommand: false)
        XCTAssertEqual(extracted, "row-1\nrow-2")

        let cfgResult = await core.applyConfiguration(makeConfig(revision: 1, cols: 20, rows: 6))
        XCTAssertEqual(cfgResult, .applied); await core.waitUntilParserIdle()
        let snapReflowed = await core.semanticSnapshot()
        XCTAssertGreaterThan(snapReflowed.reflowGeneration, snapFinished.reflowGeneration)
        XCTAssertGreaterThan(snapReflowed.revision, snapFinished.revision)
        XCTAssertEqual(core.state.semanticRevision, snapReflowed.revision)
        await core.detach()
    }

    func testCommandOutputErrorsStaleNotFoundUnavailableCrossCoreAndReusedLines() async throws {
        let demandA = DemandLatch(), demandB = DemandLatch()
        let fakeA = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-a"))], onDemand: { demandA.signal() })
        let fakeB = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-b"))], onDemand: { demandB.signal() })
        let store = makeIsolatedCheckpointStore().store
        let ctx = makeTestCheckpointContext(accountID: "acct-sem").signedIn(to: store)
        let coreA = makeCore(transport: fakeA, size: TerminalSize(cols: 20, rows: 4), scrollbackLines: 2, checkpoints: store, checkpointing: ctx)
        let coreB = makeCore(transport: fakeB, size: TerminalSize(cols: 20, rows: 4), scrollbackLines: 2)
        coreA.start(); coreB.start()
        var dcA = 2, dcB = 2
        var offsetA: UInt64 = 0, offsetB: UInt64 = 0
        await demandA.wait(count: dcA); await demandB.wait(count: dcB)
        await coreA.waitUntilParserIdle(); await coreB.waitUntilParserIdle()

        await feed(osc133Command(cmd: "cmd1", output: "secret-a\r\n"), offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        await feed(osc133Command(cmd: "cmd1", output: "secret-b\r\n"), offset: &offsetB, demandCount: &dcB, into: fakeB, demand: demandB, core: coreB)

        let snapA = await coreA.semanticSnapshot(), snapB = await coreB.semanticSnapshot()
        XCTAssertEqual(snapA.blocks.count, 1); XCTAssertEqual(snapB.blocks.count, 1)
        XCTAssertEqual(snapA.blocks[0].id, snapB.blocks[0].id, "Both cores start at blockID 1")
        XCTAssertNotEqual(snapA.revision, snapB.revision, "Process-unique semanticRevision prevents cross-Core confusion")

        await assertCommandOutputError(.stale, core: coreB, blockID: snapA.blocks[0].id, revision: snapA.revision)
        await assertCommandOutputError(.notFound, core: coreA, blockID: 9999, revision: snapA.revision)

        // Alternate screen switch bumps revision & hides normal blocks; exiting restores them.
        await feed("\u{1b}[?1049hALT SCREEN", offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        let snapAlt = await coreA.semanticSnapshot()
        XCTAssertGreaterThan(snapAlt.revision, snapA.revision); XCTAssertGreaterThan(snapAlt.bufferGeneration, snapA.bufferGeneration)
        XCTAssertEqual(snapAlt.historyTrimBaseline, 0); XCTAssertTrue(snapAlt.blocks.isEmpty)
        await assertCommandOutputError(.stale, core: coreA, blockID: snapA.blocks[0].id, revision: snapA.revision)
        await assertCommandOutputError(.notFound, core: coreA, blockID: snapA.blocks[0].id, revision: snapAlt.revision)

        await feed("\u{1b}[?1049l", offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        let snapBack = await coreA.semanticSnapshot()
        XCTAssertEqual(snapBack.blocks.count, 1)
        let afterAlt = try await coreA.commandOutput(blockID: snapBack.blocks[0].id, revision: snapBack.revision, includeCommand: false)
        XCTAssertEqual(afterAlt, "secret-a")

        // Scrollback rotation (min scrollback is 1_000 lines) recycles block 1's rows; old rev -> .stale, new rev -> .notFound.
        await feed((0..<1_010).map { "recycle-\($0)\r\n" }.joined(), offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        let snapRotated = await coreA.semanticSnapshot()
        XCTAssertGreaterThan(snapRotated.historyTrimBaseline, snapBack.historyTrimBaseline)
        XCTAssertGreaterThan(snapRotated.revision, snapBack.revision); XCTAssertTrue(snapRotated.blocks.isEmpty)
        await assertCommandOutputError(.stale, core: coreA, blockID: snapBack.blocks[0].id, revision: snapBack.revision)
        await assertCommandOutputError(.notFound, core: coreA, blockID: snapBack.blocks[0].id, revision: snapRotated.revision)

        // ED 2 clears viewport and reuses lines without OSC 133: never impersonates old command output.
        await feed(osc133Command(cmd: "cmd2", output: "old-val\r\n"), offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        let snapCmd2 = await coreA.semanticSnapshot(); XCTAssertEqual(snapCmd2.blocks.count, 1); let cmd2ID = snapCmd2.blocks[0].id
        await feed("\u{1b}[2J\u{1b}[Hreused-0\r\nreused-1\r\nreused-2\r\n", offset: &offsetA, demandCount: &dcA, into: fakeA, demand: demandA, core: coreA)
        let snapAfterED2 = await coreA.semanticSnapshot()
        XCTAssertGreaterThan(snapAfterED2.revision, snapCmd2.revision)
        await assertCommandOutputError(.notFound, core: coreA, blockID: cmd2ID, revision: snapAfterED2.revision)

        // Account revocation makes semanticSnapshot empty/redacted and commandOutput throw .unavailable.
        try await store.removeAll(accountID: "acct-sem", using: XCTUnwrap(coreA.checkpointAccess))
        let revokedSnap = await coreA.semanticSnapshot()
        XCTAssertEqual(revokedSnap.revision, 0); XCTAssertTrue(revokedSnap.blocks.isEmpty)
        await assertCommandOutputError(.unavailable, core: coreA, blockID: cmd2ID, revision: snapAfterED2.revision)
        await coreA.detach(); await coreB.detach()
    }

    func testCommandOutputPreservesSoftWrapHardNewlinesSignificantSpacesWideCharsAndIncludeCommand() async throws {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-text"))], onDemand: { demand.signal() })
        let core = makeCore(transport: fake, size: TerminalSize(cols: 10, rows: 10))
        core.start()
        var dc = 2; var offset: UInt64 = 0
        await demand.wait(count: dc); await core.waitUntilParserIdle()

        // Soft wrap with explicit space, blank hard newline, wide char "中" wrapping cleanly, leading/internal spaces.
        let out = String(repeating: "a", count: 9) + " Z\r\n\r\n" + String(repeating: "b", count: 9) + "中\r\n  two  sp\r\n"
        await feed(osc133Command(cmd: "fmt test", output: out), offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)

        let snap = await core.semanticSnapshot()
        XCTAssertEqual(snap.blocks.count, 1)
        let expected = String(repeating: "a", count: 9) + " Z\n\n" + String(repeating: "b", count: 9) + "中\n  two  sp"
        let outputOnly = try await core.commandOutput(blockID: snap.blocks[0].id, revision: snap.revision, includeCommand: false)
        XCTAssertEqual(outputOnly, expected)
        let withCommand = try await core.commandOutput(blockID: snap.blocks[0].id, revision: snap.revision, includeCommand: true)
        XCTAssertEqual(withCommand, "$ fmt test\n\(expected)")

        // Reflow preserves logical output text identically.
        let applied = await core.applyConfiguration(makeConfig(revision: 1, cols: 40, rows: 10))
        XCTAssertEqual(applied, .applied)
        await core.waitUntilParserIdle()
        let snapWide = await core.semanticSnapshot()
        let wideOut = try await core.commandOutput(blockID: snapWide.blocks[0].id, revision: snapWide.revision, includeCommand: false)
        XCTAssertEqual(wideOut, expected)
        await core.detach()
    }

    // MARK: - Mode Snapshot (5 modes + config + restore + DEC 2026 timeout + live input read)

    func testModeSnapshotFiveModesAcrossLiveConfigRestoreAndDec2026Timeout() async throws {
        let scheduler = ManualTerminalSessionScheduler(), demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-modes"))], onDemand: { demand.signal() })
        let store = makeIsolatedCheckpointStore().store
        let ctx = makeTestCheckpointContext(accountID: "acct-modes").signedIn(to: store)
        let core = makeCore(transport: fake, scheduler: scheduler, checkpoints: store, checkpointing: ctx)
        core.start(); var dc = 2; var offset: UInt64 = 0
        await demand.wait(count: dc); await core.waitUntilParserIdle()
        let allOff = TerminalModeSnapshot(alternateScreen: false, bracketedPasteMode: false, mouseReportingEnabled: false, cursorHidden: false, synchronizedOutput: false)
        let allOn = TerminalModeSnapshot(alternateScreen: true, bracketedPasteMode: true, mouseReportingEnabled: true, cursorHidden: true, synchronizedOutput: true)
        let syncOff = TerminalModeSnapshot(alternateScreen: true, bracketedPasteMode: true, mouseReportingEnabled: true, cursorHidden: true, synchronizedOutput: false)
        XCTAssertEqual(core.state.modes, allOff)

        await feed("\u{1b}[?1049h\u{1b}[?2004h\u{1b}[?1000h\u{1b}[?25l\u{1b}[?2026h", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        XCTAssertEqual(core.state.modes, allOn)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertEqual(core.state.modes, syncOff)

        await feed("\u{1b}[?2026h", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        XCTAssertTrue(core.state.modes.synchronizedOutput)
        let res = await core.applyConfiguration(makeConfig(revision: 1, cols: 90, rows: 12))
        XCTAssertEqual(res, .applied); await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.modes, syncOff)

        await core.saveCheckpoint(); await core.detach()
        let access = try XCTUnwrap(core.checkpointAccess)
        let loadedRaw = try await store.load(sessionID: core.id, using: access); let loaded = try XCTUnwrap(loadedRaw)
        let restored = makeCore(id: core.id, transport: FakeTerminalPTYTransport(), checkpoints: store, checkpointing: ctx, restoring: loaded, restorationMode: .historyOnly)
        restored.start()
        let published = await waitUntil(restored) { $0.state.isHistoryOnly }; XCTAssertTrue(published)
        XCTAssertEqual(restored.state.modes, syncOff)
        XCTAssertGreaterThan(restored.state.semanticRevision, 0)
        let histSnap = await restored.semanticSnapshot()
        XCTAssertEqual(histSnap.revision, restored.state.semanticRevision)
    }

    func testLiveInputPasteReadsParserQueueModeNotStaleStateSnapshot() async {
        let scheduler = ManualTerminalSessionScheduler(), demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-live-mode")), .controlChanged(Self.controllerState)],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, scheduler: scheduler, framePublishInterval: .seconds(60))
        core.start()
        await demand.wait(count: 3); await core.waitUntilParserIdle()

        await fake.inject(.output(makeOutputSegment("\u{1b}[?2004h", at: 0)))
        await demand.wait(count: 4); await core.waitUntilParserProcessed()
        XCTAssertFalse(core.state.modes.bracketedPasteMode, "MainActor snapshot intentionally lags before timer fires")

        core.paste("hello")
        await core.waitUntilParserProcessed()
        let writes = await fake.calls.compactMap { if case .write(let data, _) = $0 { return data }; return nil }
        XCTAssertEqual(writes, [Data("\u{1b}[200~hello\u{1b}[201~".utf8)])
        await core.detach()
    }

    // MARK: - §8.4 Port Hint Lifecycle, Multi-Candidate Baseline, Boundaries, Empty Plugins

    func testPortHintBoundariesBaselineDec2026RevocationAndEmptyPlugins() async throws {
        let scheduler = ManualTerminalSessionScheduler(), demand = DemandLatch()
        let replaySeg = makeOutputSegment("API on http://127.0.0.1:3000\r\nVite on http://[::1]:5173/\r\n", kind: .replay, at: 0)
        var offset = replaySeg.offsets.upperBound
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-port", replayUntil: offset)), .output(replaySeg), .replayEnded(at: offset)],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, plugins: [], scheduler: scheduler, framePublishInterval: .zero)
        core.start(); var dc = 4; await demand.wait(count: dc); await core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: core, by: .seconds(1))
        XCTAssertNil(core.state.detectedLocalhostPort, "Replay must not emit port hint")

        await feed("GET /health 200 OK\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertNil(core.state.detectedLocalhostPort)
        await feed("\u{1b}[2;1H\u{1b}[2K", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertNil(core.state.detectedLocalhostPort)

        await feed("\u{1b}[2J\u{1b}[Hready at localhost:1 and localhost:0 and localhost:65536\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertEqual(core.state.detectedLocalhostPort, 1)

        await feed("\u{1b}[?2026h\u{1b}[2J\u{1b}[Hhttp://[::1]:65535/\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(100)); XCTAssertEqual(core.state.detectedLocalhostPort, 1)
        await feed("\u{1b}[?2026l", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertEqual(core.state.detectedLocalhostPort, 65535)

        await feed("Vite ready at http://localhost:5173/\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertEqual(core.state.detectedLocalhostPort, 5173)
        await feed("\u{1b}[2J\u{1b}[Hidle\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250)); XCTAssertNil(core.state.detectedLocalhostPort)

        await feed("• Working (3s • esc to interrupt)\r\nnginx http://127.0.0.1:80\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertEqual(core.state.detectedLocalhostPort, 80)

        dc += 1; await fake.inject(.shellReplaced(generation: 2))
        await demand.wait(count: dc); await core.waitUntilParserIdle()
        XCTAssertNil(core.state.detectedLocalhostPort)

        await feed("new shell prompt\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core, shellGeneration: 2)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertNil(core.state.detectedLocalhostPort)

        // New PTY replacement also revokes an active port hint.
        await feed("http://0.0.0.0:443\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core, shellGeneration: 2)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertEqual(core.state.detectedLocalhostPort, 443)

        dc += 1
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-port-2", ptySessionID: "pty-new", shellGeneration: 1, replacedSession: true)))
        await demand.wait(count: dc); await core.waitUntilParserIdle()
        XCTAssertNil(core.state.detectedLocalhostPort)
        await core.detach()
    }

    func testColdRestorePortHintEstablishesBaselineAndDoesNotResurfaceOnLiveOutput() async throws {
        let store = makeIsolatedCheckpointStore().store
        let ctx = makeTestCheckpointContext(accountID: "acct-port-restore").signedIn(to: store)
        let demand1 = DemandLatch()
        let fake1 = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-pr-1", ptySessionID: "pty-pr"))], onDemand: { demand1.signal() })
        let core1 = makeCore(transport: fake1, plugins: [], checkpoints: store, checkpointing: ctx)
        core1.start(); var dc1 = 2; var offset1: UInt64 = 0
        await demand1.wait(count: dc1); await core1.waitUntilParserIdle()
        await feed("http://localhost:5173/\r\n", offset: &offset1, demandCount: &dc1, into: fake1, demand: demand1, core: core1)
        await core1.saveCheckpoint()
        let access = try XCTUnwrap(core1.checkpointAccess); let sessionID = core1.id
        await core1.detach()

        let loadedRaw = try await store.load(sessionID: sessionID, using: access); let loaded = try XCTUnwrap(loadedRaw)
        let scheduler = ManualTerminalSessionScheduler(); let demand2 = DemandLatch()
        let fake2 = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-pr-2", ptySessionID: "pty-pr", resumed: true, replayFrom: offset1, replayUntil: offset1)), .replayEnded(at: offset1)],
            onDemand: { demand2.signal() }
        )
        let core2 = makeCore(id: sessionID, transport: fake2, plugins: [], scheduler: scheduler, checkpoints: store, checkpointing: ctx, restoring: loaded, restorationMode: .automatic)
        core2.start(); var dc2 = 3
        await demand2.wait(count: dc2); await core2.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: core2, by: .seconds(1))
        XCTAssertNil(core2.state.detectedLocalhostPort, "Cold restore must not emit historical port hint")

        await feed("echo still-alive\r\n", offset: &offset1, demandCount: &dc2, into: fake2, demand: demand2, core: core2)
        await advanceAndSettle(scheduler: scheduler, session: core2, by: .milliseconds(250))
        XCTAssertNil(core2.state.detectedLocalhostPort)

        await feed("http://127.0.0.1:8080/\r\n", offset: &offset1, demandCount: &dc2, into: fake2, demand: demand2, core: core2)
        await advanceAndSettle(scheduler: scheduler, session: core2, by: .milliseconds(250))
        XCTAssertEqual(core2.state.detectedLocalhostPort, 8080)
        await core2.detach()
    }

    // MARK: - Concurrent TSan: Parsing + Semantic Snapshot + Command Output + Render Copy

    func testConcurrentParsingSnapshotCommandOutputAndRenderTSan() async {
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-tsan"))])
        let core = makeCore(transport: fake, size: TerminalSize(cols: 40, rows: 10), scrollbackLines: 200, framePublishInterval: .milliseconds(2))
        core.start(); await core.waitUntilParserIdle()
        let renderSource = core.renderSource
        let stopFlag = OSAllocatedUnfairLock(initialState: false)
        let renderTask = Task.detached {
            var frame = TerminalRenderFrame()
            while !stopFlag.withLock({ $0 }) { _ = renderSource.copyFrame(into: &frame) }
        }
        let feedTask = Task.detached {
            var offset: UInt64 = 0
            for i in 0..<40 {
                let seg = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}cmd-\(i)\r\n\u{1b}]133;C\u{07}out-\(i)\r\n\u{1b}]133;D;\(i % 2)\u{07}", at: offset)
                offset = seg.offsets.upperBound; await fake.inject(.output(seg))
            }
        }
        for _ in 0..<25 {
            let snap = await core.semanticSnapshot()
            _ = core.state.modes; _ = core.state.semanticRevision
            if let last = snap.blocks.last {
                do { _ = try await core.commandOutput(blockID: last.id, revision: snap.revision, includeCommand: true) }
                catch is TerminalSemanticReadError {} catch { XCTFail("Unexpected error: \(error)") }
            }
        }
        await feedTask.value; stopFlag.withLock { $0 = true }; await renderTask.value; await core.waitUntilParserIdle()
        let finalSnap = await core.semanticSnapshot(); XCTAssertEqual(finalSnap.blocks.count, 40)
        await core.detach()
    }

    // MARK: - fix1 Regressions: Per-Buffer Port Baseline & Strict Output Boundary/Integrity

    func testPortHintBaselinePreservedPerBufferAcrossAlternateScreenSwitch() async throws {
        let scheduler = ManualTerminalSessionScheduler(), demand = DemandLatch()
        let replaySeg = makeOutputSegment("Vite on http://localhost:5173/\r\n", kind: .replay, at: 0)
        var offset = replaySeg.offsets.upperBound
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-port-alt", replayUntil: offset)), .output(replaySeg), .replayEnded(at: offset)],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, plugins: [], scheduler: scheduler, framePublishInterval: .zero)
        core.start(); var dc = 4; await demand.wait(count: dc); await core.waitUntilParserIdle()

        // Enter empty alternate screen & probe -> must NOT wipe normal buffer's baseline.
        await feed("\u{1b}[?1049h", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertNil(core.state.detectedLocalhostPort)

        // Return to normal screen & probe -> historical 5173 must NOT resurface!
        await feed("\u{1b}[?1049l", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertNil(core.state.detectedLocalhostPort, "Historical normal-screen port must not resurface after visiting alternate screen")

        // Live port 9090 inside alternate screen surfaces, then revokes upon returning to normal screen (without resurfacing 5173).
        await feed("\u{1b}[?1049hhttp://127.0.0.1:9090/\r\n", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertEqual(core.state.detectedLocalhostPort, 9090)

        await feed("\u{1b}[?1049l", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await advanceAndSettle(scheduler: scheduler, session: core, by: .milliseconds(250))
        XCTAssertNil(core.state.detectedLocalhostPort)
        await core.detach()

        // Replay ends while in alternate screen: returning live to normal screen must keep normal buffer's baseline too.
        let s2 = ManualTerminalSessionScheduler(), d2 = DemandLatch()
        let rep2 = makeOutputSegment("Old http://localhost:5173/\r\n\u{1b}[?1049hALT", kind: .replay, at: 0)
        var off2 = rep2.offsets.upperBound
        let f2 = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-port-alt2", replayUntil: off2)), .output(rep2), .replayEnded(at: off2)],
            onDemand: { d2.signal() }
        )
        let c2 = makeCore(transport: f2, plugins: [], scheduler: s2, framePublishInterval: .zero)
        c2.start(); var dc2 = 4; await d2.wait(count: dc2); await c2.waitUntilParserIdle()
        await feed("\u{1b}[?1049l", offset: &off2, demandCount: &dc2, into: f2, demand: d2, core: c2)
        await advanceAndSettle(scheduler: s2, session: c2, by: .milliseconds(250))
        XCTAssertNil(c2.state.detectedLocalhostPort)
        await c2.detach()
    }

    func testCoreFix2NoNewlineSamePTYRewriteCrossPTYOverwriteColdRestoreAndAltScreen() async throws {
        let store = makeIsolatedCheckpointStore().store
        let ctx = makeTestCheckpointContext(accountID: "acct-fix2").signedIn(to: store)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "pty-1"))], onDemand: { demand.signal() })
        let core = makeCore(transport: fake, size: TerminalSize(cols: 40, rows: 12), checkpoints: store, checkpointing: ctx)
        core.start(); var dc = 2; var offset: UInt64 = 0
        await demand.wait(count: dc); await core.waitUntilParserIdle()

        // 1. No-newline D -> same-row A, implicit A, DEC 2026 sync output, and same-PTY rewrite return displayed text.
        await feed("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}printf foo\r\n\u{1b}]133;C\u{07}foo\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}printf bar\r\n\u{1b}]133;C\u{07}bar\u{1b}]133;A\u{07}$ ", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await feed("\u{1b}[?2026h\u{1b}]133;B\u{07}m\r\n\u{1b}]133;C\u{07}r1\r\nr2\r\nr3\r\n\u{1b}]133;D;0\u{07}\u{1b}[?2026l", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        await feed("\u{1b}[5;1H\u{1b}[2Kedited", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let s1 = await core.semanticSnapshot()
        let out0 = try await core.commandOutput(blockID: s1.blocks[0].id, revision: s1.revision, includeCommand: false); XCTAssertEqual(out0, "foo")
        let out1 = try await core.commandOutput(blockID: s1.blocks[1].id, revision: s1.revision, includeCommand: false); XCTAssertEqual(out1, "bar")
        let out2 = try await core.commandOutput(blockID: s1.blocks[2].id, revision: s1.revision, includeCommand: false); XCTAssertEqual(out2, "r1\nedited\nr3")

        // 2. Running block entering alternate screen -> .unavailable; prior finished block stays readable.
        await feed("\u{1b}[8;1H\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}vim\r\n\u{1b}]133;C\u{07}\u{1b}[?1049hVIM\u{1b}[?1049l\u{1b}]133;D;0\u{07}", offset: &offset, demandCount: &dc, into: fake, demand: demand, core: core)
        let sAlt = await core.semanticSnapshot()
        let outBeforeAlt = try await core.commandOutput(blockID: sAlt.blocks[0].id, revision: sAlt.revision, includeCommand: false); XCTAssertEqual(outBeforeAlt, "foo")
        await assertCommandOutputError(.unavailable, core: core, blockID: sAlt.blocks[3].id, revision: sAlt.revision)

        // 3. Cold restore (automatic resuming same PTY) -> old finished blocks .unavailable, new block readable.
        await core.saveCheckpoint()
        let access = try XCTUnwrap(core.checkpointAccess); let savedID = core.id
        await core.detach()
        let loadedRaw = try await store.load(sessionID: savedID, using: access); let loaded = try XCTUnwrap(loadedRaw)
        let dR = DemandLatch()
        let fR = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sr", ptySessionID: "pty-1", resumed: true, replayFrom: offset, replayUntil: offset)), .replayEnded(at: offset)], onDemand: { dR.signal() })
        let restored = makeCore(id: savedID, transport: fR, size: TerminalSize(cols: 40, rows: 12), checkpoints: store, checkpointing: ctx, restoring: loaded, restorationMode: .automatic)
        restored.start(); var dcR = 3; await dR.wait(count: dcR); await restored.waitUntilParserIdle()
        await feed("\u{1b}[10;1H\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}fresh\r\n\u{1b}]133;C\u{07}new-out\r\n\u{1b}]133;D;0\u{07}", offset: &offset, demandCount: &dcR, into: fR, demand: dR, core: restored)
        let rSnap = await restored.semanticSnapshot()
        await assertCommandOutputError(.unavailable, core: restored, blockID: rSnap.blocks[2].id, revision: rSnap.revision)
        let newOut = try await restored.commandOutput(blockID: rSnap.blocks.last!.id, revision: rSnap.revision, includeCommand: false); XCTAssertEqual(newOut, "new-out")
        await restored.detach()

        // 4. Cross-PTY overwrite (managed replacedSession, unmanaged remote SSH ptySessionID: nil, and .shellReplaced).
        let d2 = DemandLatch()
        let f2 = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "ssh-1", ptySessionID: nil))], onDemand: { d2.signal() })
        let core2 = makeCore(transport: f2, size: TerminalSize(cols: 40, rows: 10))
        core2.start(); var dc2 = 2; var off2: UInt64 = 0; await d2.wait(count: dc2); await core2.waitUntilParserIdle()
        await feed(osc133Command(cmd: "rem", output: "l1\r\nl2\r\nl3\r\n"), offset: &off2, demandCount: &dc2, into: f2, demand: d2, core: core2)
        dc2 += 1; off2 = 0
        await f2.inject(.attached(makeTestAttachedInfo(sessionID: "ssh-2", ptySessionID: nil, resumed: false, replacedSession: false)))
        await d2.wait(count: dc2); await core2.waitUntilParserIdle()
        await feed("\u{1b}[3;1H\u{1b}[2Khacked\u{1b}[5;1H" + osc133Command(cmd: "rem2", output: "ok2\r\n"), offset: &off2, demandCount: &dc2, into: f2, demand: d2, core: core2)
        let uSnap = await core2.semanticSnapshot()
        XCTAssertEqual(uSnap.blocks[0].commandText, "rem"); XCTAssertEqual(uSnap.blocks[0].exitCode, 0)
        await assertCommandOutputError(.unavailable, core: core2, blockID: uSnap.blocks[0].id, revision: uSnap.revision)
        let ok2Out = try await core2.commandOutput(blockID: uSnap.blocks[1].id, revision: uSnap.revision, includeCommand: false); XCTAssertEqual(ok2Out, "ok2")
        dc2 += 1; await f2.inject(.shellReplaced(generation: 2)); await d2.wait(count: dc2); await core2.waitUntilParserIdle()
        let srSnap = await core2.semanticSnapshot(); let beforeG2 = try await core2.commandOutput(blockID: uSnap.blocks[1].id, revision: srSnap.revision, includeCommand: false); XCTAssertEqual(beforeG2, "ok2")
        await feed("g2\r\n", offset: &off2, demandCount: &dc2, into: f2, demand: d2, core: core2, shellGeneration: 2)
        let g2Snap = await core2.semanticSnapshot(); await assertCommandOutputError(.unavailable, core: core2, blockID: uSnap.blocks[1].id, revision: g2Snap.revision)
        await core2.detach()
    }
}
#endif
