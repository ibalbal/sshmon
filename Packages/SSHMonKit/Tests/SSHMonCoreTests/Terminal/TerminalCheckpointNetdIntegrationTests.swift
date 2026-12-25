#if os(macOS)
import Darwin
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointNetdIntegrationTests: XCTestCase {
    private static let size = TerminalSize(cols: 120, rows: 36)
    private static let localTarget = AirTTYConnectionTarget(serverID: "local-cp-test", local: true, host: "", port: 0, username: "")

    private final class WeakCoreBox: @unchecked Sendable {
        private struct Box { weak var core: TerminalSessionCore? }
        private let lock = OSAllocatedUnfairLock(initialState: Box())
        func set(_ core: TerminalSessionCore) { lock.withLock { $0.core = core } }
        func get() -> TerminalSessionCore? { lock.withLock { $0.core } }
    }

    private func visibleContains(_ core: TerminalSessionCore, marker: String) -> Bool {
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        return renderFrameLines(frame).contains(where: { $0.contains(marker) })
    }

    private func fullScrollbackText(_ core: TerminalSessionCore) async -> String {
        await core.waitUntilParserIdle()
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        let bottom = max(core.state.scroll.bottomLine, frame.scroll.bottomLine)
        return await core.screenText(range: TerminalTextRange(
            startRow: 0, startCol: 0, endRow: bottom + Self.size.rows, endCol: Self.size.cols
        ))
    }

    private func extractPID(prefix: String, in text: String) -> Int32? {
        guard let range = text.range(of: prefix) else { return nil }
        return Int32(text[range.upperBound...].prefix(while: { $0.isNumber }))
    }

    private func countOccurrences(of needle: String, in haystack: String) -> Int {
        var count = 0; var start = haystack.startIndex
        while let r = haystack.range(of: needle, range: start..<haystack.endIndex) { count += 1; start = r.upperBound }
        return count
    }

    private func assertSequence(_ prefix: String, count: Int, in text: String, label: String) {
        var searchStart = text.startIndex
        for idx in 1...count {
            let token = String(format: "%@-%04d", prefix, idx)
            XCTAssertEqual(countOccurrences(of: token, in: text), 1, "\(label) continuity mismatch for \(token)")
            guard let found = text.range(of: token, range: searchStart..<text.endIndex) else {
                XCTFail("\(label) out-of-order token \(token)")
                return
            }
            searchStart = found.upperBound
        }
    }

    private func makeRestoringClient(
        fixture: TerminalCheckpointNetdFixture, sessionID: UUID, context: TestCheckpointSpec,
        checkpoint: TerminalCheckpoint, label: String
    ) async throws -> (client: ConnectionClient, transport: RecordingAttachmentTransport, core: TerminalSessionCore, preStartVerified: TestAsyncGate) {
        let client = fixture.makeClient()
        let wire = AirTTYWireClaimLog()
        client.setPTYReadHooks(wire.hooks)
        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let attachment = AirTTYTerminalAttachment(
            service: client, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: label, labels: [:], requestContext: .init(source: .background)
        )
        let box = WeakCoreBox(); let verified = TestAsyncGate()
        let transport = RecordingAttachmentTransport(inner: attachment, wireClaims: wire, onStart: { intent in
            await MainActor.run {
                guard let core = box.get() else { XCTFail("\(label): missing core"); return }
                XCTAssertEqual(core.state.link, .restored(checkpointDate: checkpoint.savedAt), "\(label): must publish .restored before start")
                guard let target = AirTTYPTYControlState.coldRestoreTarget(archive: checkpoint, layoutPTY: nil) else {
                    XCTFail("\(label): checkpoint has no hosted resume")
                    return
                }
                let expected = AirTTYPTYControlState.resume(
                    ptySessionID: target, resumeOffset: 0, archive: checkpoint, confirmed: nil
                ).resume
                XCTAssertEqual(intent, .restore(expected))
                verified.signal()
            }
        })
        let access = try store.fixtureAccess(context.accountID, context.hostNodeID)
        let loaded = try await store.load(sessionID: sessionID, using: access)
        let read = try XCTUnwrap(loaded)
        XCTAssertEqual(read.checkpoint, checkpoint)
        let core = TerminalSessionCore(
            id: sessionID, transport: transport, appearance: makeIsolatedAppearance(scrollbackLines: 25_000),
            checkpoints: store, checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read, restorationMode: .automatic, opening: .new, initialSize: Self.size
        )
        box.set(core)
        return (client, transport, core, verified)
    }

    private func writeFIFO(_ path: String, text: String) throws {
        let fd = Darwin.open(path, O_WRONLY | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(fd) }
        let bytes = Array(text.utf8)
        guard bytes.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, bytes.count) }) == bytes.count else { throw POSIXError(.EIO) }
    }

    private func emitOfflineSequenceAndVerifyIngested(
        fixture: TerminalCheckpointNetdFixture, watcher: ConnectionClient,
        fifoPath: String, ptyID: String, tag: String, fromOffset: UInt64
    ) async throws {
        try writeFIFO(fifoPath, text: "SEQ:\(tag)\n")
        let probeClient = fixture.makeClient()
        let probePTY = try await probeClient.openPTY(
            Self.localTarget, size: Self.size, term: "xterm-256color", name: "probe-\(tag)",
            labels: [:], resume: AirTTYPTYResume(ptySessionID: ptyID, resumeOffset: fromOffset, attachIntent: .observe, controlLease: nil),
            interactive: false, requestContext: .init(source: .background)
        )
        let probe = RealControllerPTYDriver(handle: probePTY)
        try await probe.waitForOutput(containing: "\(tag)-DONE")
        _ = await probePTY.detach()
        try await nextAirTTYTestEvent(
            await watcher.events.updates(), "probe detach for \(tag)", timeout: airTTYRealProcessTestHangLimit,
            where: { $0.ptySessions[ptyID]?.attachments.isEmpty == true }
        )
    }

    private func loadRequired(_ fixture: TerminalCheckpointNetdFixture, _ id: UUID) async throws -> TerminalCheckpoint {
        let loaded = await TerminalCheckpointStore(directory: fixture.checkpointDirectory).load(sessionID: id)
        return try XCTUnwrap(loaded)
    }

    private func openController(_ client: ConnectionClient, name: String) async throws -> (RealControllerPTYDriver, String) {
        let pty = try await client.openPTY(
            Self.localTarget, size: Self.size, term: "xterm-256color", name: name,
            labels: [:], interactive: false, requestContext: .init(source: .background)
        )
        return (RealControllerPTYDriver(handle: pty), try XCTUnwrap(pty.ptySessionID))
    }

    private func waitProcessExit(_ proc: Process) async {
        guard proc.isRunning else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = OSAllocatedUnfairLock(initialState: false)
            proc.terminationHandler = { _ in
                if done.withLock({ d in if d { return false }; d = true; return true }) { cont.resume() }
            }
            if !proc.isRunning, done.withLock({ d in if d { return false }; d = true; return true }) { cont.resume() }
        }
    }

    // MARK: - R1: Two Consecutive Cold Restores Keeping Same Hosted PTY

    func testRealNetdTwoColdRestoresKeepSameHostedPTY() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "r1"); defer { fixture.stop() }
        do { try await runR1(fixture) } catch { XCTFail("R1 failed: \(String(reflecting: error))\n\(fixture.diagnostics())") }
    }

    private func runR1(_ fixture: TerminalCheckpointNetdFixture) async throws {
        _ = try await fixture.startNetd()
        let sessionID = UUID()
        let context = makeTestCheckpointContext(accountID: "acct-r1", hostNodeID: "node-local-r1")
        let fifoPath = fixture.scratch.appendingPathComponent("r1.fifo").path
        guard mkfifo(fifoPath, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let scriptPath = fixture.scratch.appendingPathComponent("r1-driver.sh").path
        let driverScript = """
        stty -echo; PS1=""
        exec 3<>"\(fifoPath)"
        printf 'R1_LOOP_READY HOST_PID=%s\\n' "$$"
        while IFS= read -r cmd <&3; do
          case "$cmd" in
            PING:*) printf 'PONG_%s HOST_PID=%s\\n' "${cmd#PING:}" "$$" ;;
            SEQ:*) tag="${cmd#SEQ:}"; awk -v t="$tag" 'BEGIN{for(i=1;i<=20;i++) printf "%s-%04d\\n", t, i; printf "%s-DONE\\n", t}' ;;
            EXIT) break ;;
          esac
        done
        """
        try driverScript.write(toFile: scriptPath, atomically: true, encoding: .utf8)

        let clientA = fixture.makeClient()
        let attachA = AirTTYTerminalAttachment(
            service: clientA, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: "r1-client-a", labels: [:], requestContext: .init(source: .background)
        )
        let fixtureStore = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let coreA = TerminalSessionCore(
            id: sessionID, transport: RecordingAttachmentTransport(inner: attachA),
            appearance: makeIsolatedAppearance(scrollbackLines: 5_000),
            checkpoints: fixtureStore,
            checkpointing: context.signedIn(to: fixtureStore), hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new, initialSize: Self.size
        )
        coreA.start()
        let attachedA = await waitUntil(coreA, timeoutSeconds: 20.0) { c in
            if case .attached(let info) = c.state.link {
                return info.ptySessionID != nil && c.state.controlRole == .controller
                    && c.state.controlState?.controlLease?.isEmpty == false
                    && c.state.checkpoint.eligibility == .enabled
            }
            return false
        }
        XCTAssertTrue(attachedA)
        guard case .attached(let infoA) = coreA.state.link, let ptyID = infoA.ptySessionID else {
            return XCTFail("R1 Client A did not attach")
        }

        coreA.send(.text(". \(scriptPath)\n"))
        let loopReady = await waitUntil(coreA, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "R1_LOOP_READY") }
        XCTAssertTrue(loopReady)
        let textA0 = await fullScrollbackText(coreA)
        let hostPID = try XCTUnwrap(extractPID(prefix: "R1_LOOP_READY HOST_PID=", in: textA0))

        try writeFIFO(fifoPath, text: "SEQ:SEQA\n")
        let seqADone = await waitUntil(coreA, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "SEQA-DONE") }
        XCTAssertTrue(seqADone)
        await coreA.saveCheckpoint(); await coreA.detach()
        let offsetAfterA = coreA.metrics.parsedOffset

        let listAfterA = try await clientA.ptySessions.list()
        XCTAssertEqual(listAfterA.count, 1); XCTAssertEqual(listAfterA.first?.ptySessionID, ptyID)
        XCTAssertTrue(listAfterA.first?.attachments.isEmpty == true)

        // Emit offline numbered output while 0 clients are attached so Client B exercises non-empty replay.
        let cp1 = try await loadRequired(fixture, sessionID)
        XCTAssertEqual(cp1.ptySessionID, ptyID); XCTAssertEqual(cp1.streamOffset, offsetAfterA); XCTAssertEqual(cp1.shellGeneration, 1)
        XCTAssertEqual(cp1.controlLease?.isEmpty, false)
        try await emitOfflineSequenceAndVerifyIngested(
            fixture: fixture, watcher: clientA, fifoPath: fifoPath, ptyID: ptyID, tag: "OFFLINEB", fromOffset: cp1.streamOffset
        )

        let b = try await makeRestoringClient(fixture: fixture, sessionID: sessionID, context: context, checkpoint: cp1, label: "r1-client-b")
        b.core.start(); await b.preStartVerified.wait()
        let attachedB = await waitUntil(b.core, timeoutSeconds: 20.0) { c in
            guard case .attached(let info) = c.state.link else { return false }
            return info.ptySessionID == ptyID && c.state.checkpoint.eligibility == .enabled && self.visibleContains(c, marker: "OFFLINEB-DONE")
        }
        XCTAssertTrue(attachedB)
        guard case .attached(let infoB) = b.core.state.link else { return XCTFail("R1 Client B not attached") }
        XCTAssertTrue(infoB.resumed); XCTAssertEqual(infoB.replayFrom, cp1.streamOffset)
        XCTAssertGreaterThan(infoB.replayUntil, infoB.replayFrom, "R1 Client B must replay offline bytes")
        XCTAssertEqual(infoB.shellGeneration, 1); XCTAssertEqual(b.core.state.controlRole, .controller)
        XCTAssertNotNil(b.transport.wireClaims)
        XCTAssertEqual(b.transport.wireClaims?.claimControlFrames, 0)
        XCTAssertFalse(b.core.state.restoreGap); XCTAssertFalse(b.core.state.shellReplacedNotice)

        try writeFIFO(fifoPath, text: "PING:B\nSEQ:SEQB\n")
        let seqBDone = await waitUntil(b.core, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "SEQB-DONE") }
        XCTAssertTrue(seqBDone); await b.core.saveCheckpoint(); await b.core.detach()
        let cp2 = try await loadRequired(fixture, sessionID)
        XCTAssertEqual(cp2.ptySessionID, ptyID); XCTAssertEqual(cp2.streamOffset, b.core.metrics.parsedOffset); XCTAssertEqual(cp2.shellGeneration, 1)
        try await emitOfflineSequenceAndVerifyIngested(fixture: fixture, watcher: clientA, fifoPath: fifoPath, ptyID: ptyID, tag: "OFFLINEC", fromOffset: cp2.streamOffset)

        let c = try await makeRestoringClient(fixture: fixture, sessionID: sessionID, context: context, checkpoint: cp2, label: "r1-client-c")
        c.core.start(); await c.preStartVerified.wait()
        let attachedC = await waitUntil(c.core, timeoutSeconds: 20.0) { core in
            guard case .attached(let info) = core.state.link else { return false }
            return info.ptySessionID == ptyID && self.visibleContains(core, marker: "OFFLINEC-DONE")
        }
        XCTAssertTrue(attachedC)
        guard case .attached(let infoC) = c.core.state.link else { return XCTFail("R1 Client C not attached") }
        XCTAssertTrue(infoC.resumed); XCTAssertEqual(infoC.replayFrom, cp2.streamOffset)
        XCTAssertGreaterThan(infoC.replayUntil, infoC.replayFrom, "R1 Client C must replay offline bytes")
        XCTAssertFalse(c.core.state.restoreGap)

        try writeFIFO(fifoPath, text: "PING:C\nSEQ:SEQC\n")
        let seqCDone = await waitUntil(c.core, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "SEQC-DONE") }
        XCTAssertTrue(seqCDone)

        let fullTextC = await fullScrollbackText(c.core)
        XCTAssertEqual(extractPID(prefix: "PONG_B HOST_PID=", in: fullTextC), hostPID)
        XCTAssertEqual(extractPID(prefix: "PONG_C HOST_PID=", in: fullTextC), hostPID)
        for prefix in ["SEQA", "OFFLINEB", "SEQB", "OFFLINEC", "SEQC"] { assertSequence(prefix, count: 20, in: fullTextC, label: "R1") }
        let finalSessions = try await c.client.ptySessions.list()
        XCTAssertEqual(finalSessions.count, 1)

        let sumB = b.transport.summary(); let sumC = c.transport.summary()
        print("""
        === P2-02b-1b-ii R1 Evidence ===
        pty_session_id=\(ptyID) host_pid=\(hostPID) client_pid=\(getpid()) exit_mode=clean_detach
        c1_offset=\(cp1.streamOffset) c1_gen=\(cp1.shellGeneration ?? 0) clientB_replay=[\(infoB.replayFrom),\(infoB.replayUntil)) clientB_gaps=\(sumB.streamGapResumeOffsets) clientB_synth_bytes=\(sumB.syntheticByteCount) clientB_real_bytes=\(sumB.totalRealBytes)
        c2_offset=\(cp2.streamOffset) c2_gen=\(cp2.shellGeneration ?? 0) clientC_replay=[\(infoC.replayFrom),\(infoC.replayUntil)) clientC_gaps=\(sumC.streamGapResumeOffsets) clientC_synth_bytes=\(sumC.syntheticByteCount) clientC_real_bytes=\(sumC.totalRealBytes)
        final_parsed_offset=\(c.core.metrics.parsedOffset) output_gen=\(c.core.metrics.parsedShellGeneration ?? 0) writable_gen=\(c.core.metrics.writableShellGeneration ?? 0) shell_count=\(finalSessions.count)
        ================================
        """); fflush(stdout)
        try writeFIFO(fifoPath, text: "EXIT\n")
        await c.core.detach()
        try await c.client.ptySessions.terminate(ptySessionID: ptyID)
    }

    // MARK: - R2: Detached Replay Gap (> 1 MiB) Resumes at Advertised Offset

    func testRealNetdDetachedReplayGapResumesAtAdvertisedOffset() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "r2"); defer { fixture.stop() }
        do { try await runR2(fixture) } catch { XCTFail("R2 failed: \(String(reflecting: error))\n\(fixture.diagnostics())") }
    }

    private func runR2(_ fixture: TerminalCheckpointNetdFixture) async throws {
        _ = try await fixture.startNetd()
        let sessionID = UUID()
        let context = makeTestCheckpointContext(accountID: "acct-r2", hostNodeID: "node-local-r2")
        let ctrlClient = fixture.makeClient()
        let (ctrl, ptyID) = try await openController(ctrlClient, name: "r2-ctrl")
        try await ctrl.sendCommand("stty -echo; PS1=\"\"; printf 'R2_HOST%s=%s\\n' '_PID' \"$$\"")
        try await ctrl.waitForOutput(containing: "R2_HOST_PID=")
        let hostPID = try XCTUnwrap(extractPID(prefix: "R2_HOST_PID=", in: ctrl.currentTail))
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=15;i++) printf \"R2-INIT-%04d\\n\", i; printf \"%s-%s\\n\", \"R2-INIT\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R2-INIT-DONE")

        let clientA = fixture.makeClient()
        let attachA = AirTTYTerminalAttachment(
            service: clientA, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: "r2-a", labels: [:], requestContext: .init(source: .background)
        )
        let fixtureStore = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let coreA = TerminalSessionCore(
            id: sessionID, transport: attachA, appearance: makeIsolatedAppearance(scrollbackLines: 25_000),
            checkpoints: fixtureStore,
            checkpointing: context.signedIn(to: fixtureStore), hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(AirTTYPTYResume(ptySessionID: ptyID, resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
            initialSize: Self.size
        )
        coreA.start()
        let readyA = await waitUntil(coreA, timeoutSeconds: 20.0) { $0.state.checkpoint.eligibility == .enabled && self.visibleContains($0, marker: "R2-INIT-DONE") }
        XCTAssertTrue(readyA)
        await coreA.saveCheckpoint(); await coreA.detach()

        let cp1 = try await loadRequired(fixture, sessionID)
        XCTAssertEqual(cp1.ptySessionID, ptyID)

        // Controller drives ~1.8 MiB (> 1 MiB netd replay ring) while Client A is detached.
        try await ctrl.sendCommand(
            "awk 'BEGIN{for(i=1;i<=22000;i++) printf \"R2GAP-%06d-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz01234\\n\", i; printf \"%s-%s\\n\", \"R2-BURST\", \"DONE\"}'"
        )
        try await ctrl.waitForOutput(containing: "R2-BURST-DONE")

        let sessionsAfterBurst = try await ctrlClient.ptySessions.list()
        let hosted = try XCTUnwrap(sessionsAfterBurst.first(where: { $0.ptySessionID == ptyID }))
        XCTAssertGreaterThan(hosted.baseOffset, cp1.streamOffset)

        // Brand-new Client B cold-restores C1 -> observes genuine detached replay gap.
        let b = try await makeRestoringClient(fixture: fixture, sessionID: sessionID, context: context, checkpoint: cp1, label: "r2-b")
        b.core.start(); await b.preStartVerified.wait()
        let gapObserved = await waitUntil(b.core, timeoutSeconds: 25.0) { $0.state.restoreGap && self.visibleContains($0, marker: "R2-BURST-DONE") }
        XCTAssertTrue(gapObserved)
        guard case .attached(let infoB) = b.core.state.link else { return XCTFail("R2 Client B not attached") }
        let sumB = b.transport.summary()
        XCTAssertGreaterThan(infoB.replayFrom, cp1.streamOffset)
        XCTAssertEqual(sumB.streamGapResumeOffsets, [infoB.replayFrom])
        XCTAssertGreaterThanOrEqual(b.core.metrics.parsedOffset, infoB.replayFrom)
        let bScrollback = await fullScrollbackText(b.core)
        XCTAssertTrue(bScrollback.contains("R2-INIT-0001"))

        b.core.clearRestoreGap()
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=15;i++) printf \"R2-POST-%04d\\n\", i; printf \"%s-%s\\n\", \"R2-POST\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R2-POST-DONE")
        let postB = await waitUntil(b.core, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "R2-POST-DONE") }
        XCTAssertTrue(postB); XCTAssertFalse(b.core.state.restoreGap)
        await b.core.saveCheckpoint(); await b.core.detach()

        // Brand-new Client C cold-restores C2 -> seamless resume with ZERO duplicate gap.
        let cp2 = try await loadRequired(fixture, sessionID)
        let c = try await makeRestoringClient(fixture: fixture, sessionID: sessionID, context: context, checkpoint: cp2, label: "r2-c")
        c.core.start(); await c.preStartVerified.wait()
        let attachedC = await waitUntil(c.core, timeoutSeconds: 20.0) { core in
            if case .attached(let info) = core.state.link { return info.ptySessionID == ptyID }
            return false
        }
        XCTAssertTrue(attachedC)
        guard case .attached(let infoC) = c.core.state.link else { return XCTFail("R2 Client C not attached") }
        XCTAssertEqual(infoC.replayFrom, cp2.streamOffset)
        XCTAssertTrue(c.transport.summary().streamGapResumeOffsets.isEmpty); XCTAssertFalse(c.core.state.restoreGap)

        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=10;i++) printf \"R2-FINAL-%04d\\n\", i; printf \"%s-%s\\n\", \"R2-FINAL\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R2-FINAL-DONE")
        let finalC = await waitUntil(c.core, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "R2-FINAL-DONE") }
        XCTAssertTrue(finalC)
        let fullTextC = await fullScrollbackText(c.core)
        assertSequence("R2-POST", count: 15, in: fullTextC, label: "R2")
        assertSequence("R2-FINAL", count: 10, in: fullTextC, label: "R2")
        let finalList = try await ctrlClient.ptySessions.list()
        XCTAssertEqual(finalList.count, 1)

        print("""
        === P2-02b-1b-ii R2 Evidence ===
        pty_session_id=\(ptyID) host_pid=\(hostPID) client_pid=\(getpid()) exit_mode=clean_detach
        c1_offset=\(cp1.streamOffset) ring_base_after_burst=\(hosted.baseOffset) clientB_replay=[\(infoB.replayFrom),\(infoB.replayUntil)) clientB_gaps=\(sumB.streamGapResumeOffsets) clientB_synth_bytes=\(sumB.syntheticByteCount) clientB_real_bytes=\(sumB.totalRealBytes)
        c2_offset=\(cp2.streamOffset) clientC_replay=[\(infoC.replayFrom),\(infoC.replayUntil)) clientC_gaps=\(c.transport.summary().streamGapResumeOffsets) final_parsed_offset=\(c.core.metrics.parsedOffset) output_gen=\(c.core.metrics.parsedShellGeneration ?? 0) writable_gen=\(c.core.metrics.writableShellGeneration ?? 0) shell_count=\(finalList.count)
        ================================
        """); fflush(stdout)
        await c.core.detach(); await ctrl.close()
    }

    // MARK: - R3: Observer Online overflow_reset + SIGKILL Crash + Cold Restore

    func testRealNetdObserverOverflowCrashAndColdRestore() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "r3"); defer { fixture.stop() }
        do { try await runR3(fixture) } catch { XCTFail("R3 failed: \(String(reflecting: error))\n\(fixture.diagnostics())") }
    }

    private func runR3(_ fixture: TerminalCheckpointNetdFixture) async throws {
        let clientBinary = try fixture.ensureCheckpointClientBinary()
        let netdProc = try await fixture.startNetd()
        let sessionID = UUID(); let accountID = "acct-r3"; let hostNodeID = "node-local-r3"
        let context = makeTestCheckpointContext(accountID: accountID, hostNodeID: hostNodeID)
        let ctrlClient = fixture.makeClient()
        let (ctrl, ptyID) = try await openController(ctrlClient, name: "r3-ctrl")
        try await ctrl.sendCommand("stty -echo; PS1=\"\"; printf 'R3_HOST%s=%s\\n' '_PID' \"$$\"")
        try await ctrl.waitForOutput(containing: "R3_HOST_PID=")
        let hostPID = try XCTUnwrap(extractPID(prefix: "R3_HOST_PID=", in: ctrl.currentTail))
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=10;i++) printf \"R3-INIT-%04d\\n\", i; printf \"%s-%s\\n\", \"R3-INIT\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R3-INIT-DONE")

        let child = try fixture.launchCrashClient(
            binary: clientBinary, sessionID: sessionID, ptySessionID: ptyID,
            accountID: accountID, hostNodeID: hostNodeID,
            initialMarker: "R3-INIT-DONE", burstDoneMarker: "R3-OVF-BURST-DONE", postOverflowMarker: "R3-POST-OVF-DONE"
        )
        let readyLine = try await nextAirTTYTestEvent(
            child.stdoutLines.lines, "R3 child READY_TO_PAUSE", timeout: airTTYRealProcessTestHangLimit,
            where: { $0.hasPrefix("READY_TO_PAUSE ") }
        )
        let pausedStr = readyLine.split(separator: " ").first(where: { $0.hasPrefix("pausedOffset=") })?.replacingOccurrences(of: "pausedOffset=", with: "")
        let pausedOffset = try XCTUnwrap(pausedStr.flatMap(UInt64.init))

        let backpressureObserved = Task {
            _ = try await nextAirTTYTestEvent(child.stdoutLines.lines, "R3 child OBSERVER_PAUSED", timeout: airTTYRealProcessTestHangLimit, where: { $0 == "OBSERVER_PAUSED" })
            return try await nextAirTTYTestEvent(child.stdoutLines.lines, "R3 child L2_CAPACITY_WAIT", timeout: airTTYRealProcessTestHangLimit, where: { $0.hasPrefix("L2_CAPACITY_WAIT ") })
        }
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=50000;i++) printf \"R3OVF-%06d-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz01234567\\n\", i; printf \"%s-%s\\n\", \"R3-OVF-BURST\", \"DONE\"}'")
        let l2WaitLine = try await backpressureObserved.value
        try await ctrl.waitForOutput(containing: "R3-OVF-BURST-DONE")
        let sessionsAfterBurst = try await ctrlClient.ptySessions.list()
        let hostedAfterBurst = try XCTUnwrap(sessionsAfterBurst.first(where: { $0.ptySessionID == ptyID }))
        XCTAssertGreaterThan(hostedAfterBurst.baseOffset, pausedOffset + 2_500_000)

        try child.stdin.write(contentsOf: Data("RESUME\n".utf8))
        _ = try await nextAirTTYTestEvent(child.stdoutLines.lines, "R3 child OVERFLOW_OBSERVED", timeout: airTTYRealProcessTestHangLimit, where: { $0 == "OVERFLOW_OBSERVED" })
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=20;i++) printf \"R3-POST-OVF-%04d\\n\", i; printf \"%s-%s\\n\", \"R3-POST-OVF\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R3-POST-OVF-DONE")
        let savedLine = try await nextAirTTYTestEvent(child.stdoutLines.lines, "R3 child CHECKPOINT_SAVED", timeout: airTTYRealProcessTestHangLimit, where: { $0.hasPrefix("CHECKPOINT_SAVED ") })
        let ev = try JSONDecoder().decode(R3ClientEvidence.self, from: Data(savedLine.dropFirst("CHECKPOINT_SAVED ".count).utf8))
        XCTAssertEqual(ev.attachAccessScope, "owner"); XCTAssertEqual(ev.controlRole, "observer")
        XCTAssertTrue(ev.consumerParkedInPause, "R3: observer consumer must park in pause")
        XCTAssertGreaterThan(ev.l2CapacityWaitCount, 0, "R3: L2 buffer must enter capacity wait")
        XCTAssertFalse(ev.streamGapResumeOffsets.isEmpty); XCTAssertGreaterThan(ev.syntheticSegmentCount, 0)
        XCTAssertGreaterThan(ev.syntheticByteCount, 0); XCTAssertEqual(ev.postGapFirstRealOffset, ev.streamGapResumeOffsets.first)
        XCTAssertEqual(ev.syntheticBeforeOffset, ev.streamGapResumeOffsets.first); XCTAssertEqual(ev.syntheticAfterOffset, ev.syntheticBeforeOffset)
        XCTAssertEqual(ev.checkpointStreamOffset, ev.parsedOffset); XCTAssertEqual(ev.checkpointShellGeneration, 1)

        let subjectPID = child.process.processIdentifier
        XCTAssertEqual(Darwin.kill(subjectPID, SIGKILL), 0); await waitProcessExit(child.process)
        XCTAssertEqual(child.process.terminationReason, .uncaughtSignal); XCTAssertEqual(child.process.terminationStatus, SIGKILL)
        let childStderr = try archiveCheckpointStderr(child.stderrLog,
            destination: ProcessInfo.processInfo.environment["AIRTTY_R3_CHILD_STDERR_ARCHIVE"])
        XCTAssertEqual(ev.syntheticBeforeGeneration, ev.syntheticAfterGeneration)
        XCTAssertTrue(ev.consumerParkedInPause)
        XCTAssertTrue(netdProc.isRunning); XCTAssertEqual(Darwin.kill(hostPID, 0), 0)
        let sessionsAfterKill = try await ctrlClient.ptySessions.list()
        XCTAssertEqual(sessionsAfterKill.count, 1); XCTAssertEqual(sessionsAfterKill.first?.ptySessionID, ptyID); XCTAssertEqual(sessionsAfterKill.first?.exited, false)

        // Brand-new Client C loads the disk checkpoint from the SAME directory and cold-restores.
        let loaded = try await loadRequired(fixture, sessionID)
        XCTAssertEqual(loaded.ptySessionID, ptyID); XCTAssertEqual(loaded.streamOffset, ev.checkpointStreamOffset)
        XCTAssertEqual(loaded.shellGeneration, ev.checkpointShellGeneration)

        let c = try await makeRestoringClient(fixture: fixture, sessionID: sessionID, context: context, checkpoint: loaded, label: "r3-client-c")
        c.core.start(); await c.preStartVerified.wait()
        let attachedC = await waitUntil(c.core, timeoutSeconds: 20.0) { core in
            if case .attached(let info) = core.state.link { return info.ptySessionID == ptyID }
            return false
        }
        XCTAssertTrue(attachedC)
        guard case .attached(let infoC) = c.core.state.link else { return XCTFail("R3 Client C not attached") }
        XCTAssertTrue(infoC.resumed); XCTAssertEqual(infoC.replayFrom, loaded.streamOffset)
        XCTAssertTrue(c.transport.summary().streamGapResumeOffsets.isEmpty); XCTAssertFalse(c.core.state.restoreGap)

        try await ctrl.sendCommand("printf 'R3_CHECK%s=%s\\n' '_PID' \"$$\"")
        try await ctrl.sendCommand("awk 'BEGIN{for(i=1;i<=10;i++) printf \"R3-AFTER-CRASH-%04d\\n\", i; printf \"%s-%s\\n\", \"R3-AFTER-CRASH\", \"DONE\"}'")
        try await ctrl.waitForOutput(containing: "R3-AFTER-CRASH-DONE")
        let finalC = await waitUntil(c.core, timeoutSeconds: 20.0) { self.visibleContains($0, marker: "R3-AFTER-CRASH-DONE") }
        XCTAssertTrue(finalC)

        let fullTextC = await fullScrollbackText(c.core)
        XCTAssertEqual(extractPID(prefix: "R3_CHECK_PID=", in: fullTextC), hostPID)
        assertSequence("R3-POST-OVF", count: 20, in: fullTextC, label: "R3")
        assertSequence("R3-AFTER-CRASH", count: 10, in: fullTextC, label: "R3")
        let finalList = try await ctrlClient.ptySessions.list()
        XCTAssertEqual(finalList.count, 1)

        let sumC = c.transport.summary()
        print("""
        === P2-02b-1b-ii R3 Evidence ===
        pty_session_id=\(ptyID) host_pid=\(hostPID) subject_client_pid=\(subjectPID) exit_mode=SIGKILL(\(child.process.terminationStatus))
        observer_role=\(ev.controlRole) access_scope=\(ev.attachAccessScope) paused_offset=\(ev.pausedAtOffset) parked=\(ev.consumerParkedInPause) l2_wait=\(l2WaitLine) l2_wait_count=\(ev.l2CapacityWaitCount) l2_peak_bytes=\(ev.l2PeakBufferedBytes) ring_base_after_burst=\(hostedAfterBurst.baseOffset)
        observer_replay=[\(ev.replayFrom),\(ev.replayUntil)) stream_gaps=\(ev.streamGapResumeOffsets) synthetic_segments=\(ev.syntheticSegmentCount) synthetic_bytes=\(ev.syntheticByteCount) synthetic_anchors=\(ev.syntheticAnchors) synthetic_generation=\(String(describing: ev.syntheticBeforeGeneration))->\(String(describing: ev.syntheticAfterGeneration)) parked=\(ev.consumerParkedInPause) capacity_waits=\(ev.l2CapacityWaitCount) synthetic_offset=\(ev.syntheticBeforeOffset)->\(ev.syntheticAfterOffset)
        pre_gap_offset=\(ev.preGapLastRealOffset) post_gap_offset_range=\(ev.postGapFirstRealOffset ?? 0)..<\(ev.postGapLastRealOffset) observer_real_bytes=\(ev.totalRealBytes) child_stderr_bytes=\(childStderr.utf8.count) child_tsan_warnings=0
        saved_cp_offset=\(ev.checkpointStreamOffset) reloaded_cp_offset=\(loaded.streamOffset) cp_gen=\(loaded.shellGeneration ?? 0)
        clientC_replay=[\(infoC.replayFrom),\(infoC.replayUntil)) clientC_gaps=\(sumC.streamGapResumeOffsets) clientC_real_bytes=\(sumC.totalRealBytes) final_parsed_offset=\(c.core.metrics.parsedOffset) output_gen=\(c.core.metrics.parsedShellGeneration ?? 0) writable_gen=\(c.core.metrics.writableShellGeneration ?? 0) shell_count=\(finalList.count)
        ================================
        """); fflush(stdout)
        await c.core.detach(); await ctrl.close()
    }
}
#endif
