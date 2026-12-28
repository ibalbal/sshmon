#if os(macOS)
import Darwin
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointControlLeaseNetdTests: XCTestCase {
    private static let size = TerminalSize(cols: 80, rows: 24)
    private static let localTarget = AirTTYConnectionTarget(serverID: "local-lease", local: true, host: "", port: 0, username: "")

    func testColdRestoreOfControllerWritesTheSameShell() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "lease-ctrl")
        defer { fixture.stop() }
        let context = makeTestCheckpointContext(accountID: "acct-lease", hostNodeID: "node-lease")
        let sessionID = UUID()
        let first = try await openEchoShell(fixture, sessionID: sessionID, context: context, name: "lease-a")
        await first.core.saveCheckpoint()
        let saved = try await loadRequired(fixture, sessionID)
        let lease = try XCTUnwrap(saved.controlLease)
        XCTAssertFalse(lease.isEmpty)
        let readyText = await fullText(first.core)
        let pid = try XCTUnwrap(extractPID(prefix: "READY PID=", in: readyText))
        await first.core.detach()

        let restored = try await restoringClient(fixture, sessionID: sessionID, context: context, checkpoint: saved, name: "lease-b")
        restored.core.start()
        await restored.verified.wait()
        let attached = await waitUntil(restored.core, timeoutSeconds: 20) {
            $0.state.controlRole == .controller && $0.state.controlState?.controlLease?.isEmpty == false
        }
        XCTAssertTrue(attached)
        XCTAssertNotEqual(restored.core.state.controlState?.controlLease, lease)
        assertNoClaimFrames(restored.transport)
        restored.core.send(.text("MARK\n"))
        let echoed = await waitUntil(restored.core, timeoutSeconds: 20) { self.visibleContains($0, marker: "ECHO:MARK PID=\(pid)") }
        XCTAssertTrue(echoed)
        await restored.core.detach()
        try await first.client.ptySessions.terminate(ptySessionID: first.ptyID)
    }

    func testTakeoverLeavesOriginalColdRestoreAsObserver() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "lease-take")
        defer { fixture.stop() }
        let context = makeTestCheckpointContext(accountID: "acct-take", hostNodeID: "node-take")
        let sessionID = UUID()
        let first = try await openEchoShell(fixture, sessionID: sessionID, context: context, name: "take-a")
        await first.core.saveCheckpoint()
        let saved = try await loadRequired(fixture, sessionID)
        let stale = try XCTUnwrap(saved.controlLease)
        await first.core.detach()

        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let takerClient = fixture.makeClient()
        let takerAttachment = AirTTYTerminalAttachment(
            service: takerClient, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: "take-holder", labels: [:], requestContext: .init(source: .background)
        )
        let taker = TerminalSessionCore(
            id: UUID(), transport: RecordingAttachmentTransport(inner: takerAttachment),
            appearance: makeIsolatedAppearance(scrollbackLines: 2_000), checkpoints: store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(AirTTYPTYResume(ptySessionID: first.ptyID, resumeOffset: saved.streamOffset, attachIntent: .observe, controlLease: nil)),
            initialSize: Self.size
        )
        taker.start()
        let watching = await waitUntil(taker, timeoutSeconds: 20) {
            if case .attached = $0.state.link {
                return $0.state.controlState != nil && $0.state.controlRole == .observer
            }
            return false
        }
        XCTAssertTrue(watching)
        let claim = await taker.requestControl()
        XCTAssertEqual(claim, .submitted)
        let holding = await waitUntil(taker, timeoutSeconds: 20) {
            $0.state.controlRole == .controller && $0.state.controlState?.controlLease?.isEmpty == false
                && $0.state.controlState?.controlLease != stale
        }
        XCTAssertTrue(holding)

        let restored = try await restoringClient(fixture, sessionID: sessionID, context: context, checkpoint: saved, name: "take-b")
        restored.core.start()
        await restored.verified.wait()
        let demoted = await waitUntil(restored.core, timeoutSeconds: 20) {
            $0.state.controlState != nil && $0.state.controlRole == .observer
        }
        XCTAssertTrue(demoted)
        await assertExclusiveObserverRejectsInput(restored.core)
        assertNoClaimFrames(restored.transport)
        XCTAssertEqual(taker.state.controlRole, .controller)
        taker.send(.text("HELD\n"))
        let echoed = await waitUntil(taker, timeoutSeconds: 20) { self.visibleContains($0, marker: "ECHO:HELD ") }
        XCTAssertTrue(echoed)
        let listed = try await takerClient.ptySessions.list()
        let hosted = try XCTUnwrap(listed.first { $0.ptySessionID == first.ptyID })
        XCTAssertEqual(hosted.attachments.filter(\.isController).count, 1)
        await restored.core.detach()
        await taker.detach()
        try await first.client.ptySessions.terminate(ptySessionID: first.ptyID)
    }

    func testObserverArchiveRestoresObserver() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "lease-obs")
        defer { fixture.stop() }
        _ = try await fixture.startNetd()
        let context = makeTestCheckpointContext(accountID: "acct-obs", hostNodeID: "node-obs")
        let holderClient = fixture.makeClient()
        let (holder, ptyID) = try await openController(holderClient, name: "obs-holder")
        try await holder.sendCommand("stty -echo; PS1=\"\"; printf '%s PID=%s\\n' READY \"$$\"")
        try await holder.waitForOutput(containing: "READY PID=")
        let sessionID = UUID()
        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let attachment = AirTTYTerminalAttachment(
            service: fixture.makeClient(), target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: "obs-a", labels: [:], requestContext: .init(source: .background)
        )
        let core = TerminalSessionCore(
            id: sessionID, transport: RecordingAttachmentTransport(inner: attachment),
            appearance: makeIsolatedAppearance(scrollbackLines: 2_000), checkpoints: store,
            checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(AirTTYPTYResume(ptySessionID: ptyID, resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
            initialSize: Self.size
        )
        core.start()
        let watching = await waitUntil(core, timeoutSeconds: 20) {
            $0.state.checkpoint.eligibility == .enabled && $0.state.controlState != nil
                && $0.state.controlRole == .observer && self.visibleContains($0, marker: "READY PID=")
        }
        XCTAssertTrue(watching)
        await core.saveCheckpoint()
        let saved = try await loadRequired(fixture, sessionID)
        XCTAssertNil(saved.controlLease)
        await core.detach()

        let restored = try await restoringClient(fixture, sessionID: sessionID, context: context, checkpoint: saved, name: "obs-b")
        restored.core.start()
        await restored.verified.wait()
        let stillWatching = await waitUntil(restored.core, timeoutSeconds: 20) {
            $0.state.controlState != nil && $0.state.controlRole == .observer
        }
        XCTAssertTrue(stillWatching)
        await assertExclusiveObserverRejectsInput(restored.core)
        assertNoClaimFrames(restored.transport)
        let holderHandshake = try XCTUnwrap(holder.handle as? any AirTTYPTYHandshake)
        let holderRole = await holderHandshake.latestControlState.role
        XCTAssertEqual(holderRole, .controller)
        try await holder.sendCommand("printf 'STILL\\n'")
        try await holder.waitForOutput(containing: "STILL")
        await restored.core.detach()
        await holder.close()
    }

    func testSecondRestartWithoutOutputKeepsTheReissuedLease() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "lease-quiet")
        defer { fixture.stop() }
        let context = makeTestCheckpointContext(accountID: "acct-quiet", hostNodeID: "node-quiet")
        let sessionID = UUID()
        let first = try await openEchoShell(fixture, sessionID: sessionID, context: context, name: "quiet-a")
        await first.core.saveCheckpoint()
        let saved = try await loadRequired(fixture, sessionID)
        let original = try XCTUnwrap(saved.controlLease)
        await first.core.detach()

        let second = try await restoringClient(fixture, sessionID: sessionID, context: context, checkpoint: saved, name: "quiet-b")
        second.core.start()
        await second.verified.wait()
        let controlling = await waitUntil(second.core, timeoutSeconds: 20) {
            $0.state.checkpoint.eligibility == .enabled && $0.state.controlRole == .controller
                && $0.state.controlState?.controlLease?.isEmpty == false
                && $0.state.controlState?.controlLease != original
        }
        XCTAssertTrue(controlling)
        let reissued = try XCTUnwrap(second.core.state.controlState?.controlLease)
        assertNoClaimFrames(second.transport)
        // Restore publishes the archive timestamp before the reissued lease is saved.
        let publishedAt = second.core.state.checkpoint.lastSavedAt
        let persisted = await waitUntil(second.core, timeoutSeconds: 12) { $0.state.checkpoint.lastSavedAt != publishedAt }
        XCTAssertTrue(persisted, "control change must schedule a checkpoint without new output")
        let quiet = try await loadRequired(fixture, sessionID)
        XCTAssertEqual(quiet.controlLease, reissued)
        XCTAssertNotEqual(quiet.controlLease, original)
        await second.core.detach()

        let third = try await restoringClient(fixture, sessionID: sessionID, context: context, checkpoint: quiet, name: "quiet-c")
        third.core.start()
        await third.verified.wait()
        let still = await waitUntil(third.core, timeoutSeconds: 20) { $0.state.controlRole == .controller }
        XCTAssertTrue(still)
        assertNoClaimFrames(third.transport)
        let againText = await fullText(third.core)
        let pid = try XCTUnwrap(extractPID(prefix: "READY PID=", in: againText))
        third.core.send(.text("AGAIN\n"))
        let echoed = await waitUntil(third.core, timeoutSeconds: 20) { self.visibleContains($0, marker: "ECHO:AGAIN PID=\(pid)") }
        XCTAssertTrue(echoed)
        await third.core.detach()
        try await first.client.ptySessions.terminate(ptySessionID: first.ptyID)
    }

    func testDisconnectedTabReattachesAsController() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "lease-reattach")
        defer { fixture.stop() }
        let sessionID = UUID()
        let context = makeTestCheckpointContext(accountID: "acct-reattach", hostNodeID: "node-reattach")
        let first = try await openEchoShell(fixture, sessionID: sessionID, context: context, name: "reattach-a")
        let control = try XCTUnwrap(first.core.state.controlState)
        let readyText = await fullText(first.core)
        let pid = try XCTUnwrap(extractPID(prefix: "READY PID=", in: readyText))
        let decision = AirTTYPTYControlState.resume(
            ptySessionID: first.ptyID, resumeOffset: 0, archive: nil,
            confirmed: AirTTYConfirmedControl(delivered: control, latest: control)
        )
        XCTAssertEqual(decision.resume.attachIntent, .auto)
        XCTAssertEqual(decision.resume.controlLease, control.controlLease)
        await first.core.detach()

        let client = fixture.makeClient()
        let wire = AirTTYWireClaimLog()
        client.setPTYReadHooks(wire.hooks)
        let attachment = AirTTYTerminalAttachment(
            service: client, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: "reattach-b", labels: [:], requestContext: .init(source: .background)
        )
        let verified = TestAsyncGate()
        let transport = RecordingAttachmentTransport(inner: attachment, wireClaims: wire, onStart: { intent in
            await MainActor.run {
                XCTAssertEqual(intent, .restore(decision.resume))
                verified.signal()
            }
        })
        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let core = TerminalSessionCore(
            id: UUID(), transport: transport, appearance: makeIsolatedAppearance(scrollbackLines: 2_000),
            checkpoints: store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon),
            opening: .restore(decision.resume), initialSize: Self.size
        )
        core.start()
        await verified.wait()
        let controlling = await waitUntil(core, timeoutSeconds: 20) {
            $0.state.controlState != nil && $0.state.controlRole == .controller
        }
        XCTAssertTrue(controlling)
        XCTAssertNotNil(transport.wireClaims)
        XCTAssertEqual(wire.claimControlFrames, 0)
        core.send(.text("BACK\n"))
        let echoed = await waitUntil(core, timeoutSeconds: 20) { self.visibleContains($0, marker: "ECHO:BACK PID=\(pid)") }
        XCTAssertTrue(echoed)
        await core.detach()
        try await first.client.ptySessions.terminate(ptySessionID: first.ptyID)
    }

    private struct EchoShell {
        let client: ConnectionClient
        let core: TerminalSessionCore
        let ptyID: String
    }

    private struct RestoredShell {
        let transport: RecordingAttachmentTransport
        let core: TerminalSessionCore
        let verified: TestAsyncGate
    }

    private func openEchoShell(
        _ fixture: TerminalCheckpointNetdFixture, sessionID: UUID, context: TestCheckpointSpec, name: String
    ) async throws -> EchoShell {
        _ = try await fixture.startNetd()
        let scriptPath = fixture.scratch.appendingPathComponent("\(name).sh").path
        let script = """
        stty -echo; PS1=""
        printf 'READY PID=%s\\n' "$$"
        while IFS= read -r line; do
          case "$line" in
            EXIT) break ;;
            *) printf 'ECHO:%s PID=%s\\n' "$line" "$$" ;;
          esac
        done
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        let client = fixture.makeClient()
        let attachment = AirTTYTerminalAttachment(
            service: client, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: name, labels: [:], requestContext: .init(source: .background)
        )
        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let core = TerminalSessionCore(
            id: sessionID, transport: RecordingAttachmentTransport(inner: attachment),
            appearance: makeIsolatedAppearance(scrollbackLines: 2_000), checkpoints: store,
            checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new, initialSize: Self.size
        )
        core.start()
        let ready = await waitUntil(core, timeoutSeconds: 20) {
            if case .attached(let info) = $0.state.link {
                return info.ptySessionID != nil && $0.state.controlRole == .controller
                    && $0.state.controlState?.controlLease?.isEmpty == false
                    && $0.state.checkpoint.eligibility == .enabled
            }
            return false
        }
        XCTAssertTrue(ready)
        guard case .attached(let info) = core.state.link, let ptyID = info.ptySessionID else {
            XCTFail("echo shell did not attach")
            throw POSIXError(.ENOENT)
        }
        core.send(.text(". \(scriptPath)\n"))
        let announced = await waitUntil(core, timeoutSeconds: 20) { self.visibleContains($0, marker: "READY PID=") }
        XCTAssertTrue(announced)
        return EchoShell(client: client, core: core, ptyID: ptyID)
    }

    private func restoringClient(
        _ fixture: TerminalCheckpointNetdFixture, sessionID: UUID, context: TestCheckpointSpec,
        checkpoint: TerminalCheckpoint, name: String
    ) async throws -> RestoredShell {
        let client = fixture.makeClient()
        let wire = AirTTYWireClaimLog()
        client.setPTYReadHooks(wire.hooks)
        let attachment = AirTTYTerminalAttachment(
            service: client, target: Self.localTarget, size: Self.size, term: "xterm-256color",
            name: name, labels: [:], requestContext: .init(source: .background)
        )
        let store = TerminalCheckpointStore(directory: fixture.checkpointDirectory)
        let access = try store.fixtureAccess(context.accountID, context.hostNodeID)
        let loaded = try await store.load(sessionID: sessionID, using: access)
        let read = try XCTUnwrap(loaded)
        let expected = try archivedResume(try XCTUnwrap(read.checkpoint), name: name)
        let callerResume = try archivedResume(checkpoint, name: name)
        XCTAssertEqual(expected, callerResume, "\(name): disk archive drifted from the loaded snapshot")
        let verified = TestAsyncGate()
        let transport = RecordingAttachmentTransport(inner: attachment, wireClaims: wire, onStart: { intent in
            await MainActor.run {
                XCTAssertEqual(intent, .restore(expected))
                verified.signal()
            }
        })
        let core = TerminalSessionCore(
            id: sessionID, transport: transport, appearance: makeIsolatedAppearance(scrollbackLines: 2_000),
            checkpoints: store, checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read, restorationMode: .automatic, opening: .new, initialSize: Self.size
        )
        return RestoredShell(transport: transport, core: core, verified: verified)
    }

    private func openController(_ client: ConnectionClient, name: String) async throws -> (RealControllerPTYDriver, String) {
        let pty = try await client.openPTY(
            Self.localTarget, size: Self.size, term: "xterm-256color", name: name,
            labels: [:], interactive: false, requestContext: .init(source: .background)
        )
        return (RealControllerPTYDriver(handle: pty), try XCTUnwrap(pty.ptySessionID))
    }

    private func archivedResume(_ checkpoint: TerminalCheckpoint, name: String) throws -> AirTTYPTYResume {
        let target = try XCTUnwrap(
            AirTTYPTYControlState.coldRestoreTarget(archive: checkpoint, layoutPTY: nil),
            "\(name): archive has no hosted resume"
        )
        return AirTTYPTYControlState.resume(
            ptySessionID: target, resumeOffset: 0, archive: checkpoint, confirmed: nil
        ).resume
    }

    private func assertNoClaimFrames(_ transport: RecordingAttachmentTransport, file: StaticString = #filePath, line: UInt = #line) {
        let wire = transport.wireClaims
        XCTAssertNotNil(wire, file: file, line: line)
        XCTAssertEqual(wire?.claimControlFrames, 0, file: file, line: line)
    }

    private func assertExclusiveObserverRejectsInput(_ core: TerminalSessionCore) async {
        core.send(.text("NOPE\n"))
        let denied = await waitUntil(core, timeoutSeconds: 20) { session in
            if case .denied = session.state.inputNotice { return true }
            return session.recentFeedbackEvents.contains { event in
                if case .inputNotice(.denied) = event.kind { return true }
                return false
            }
        }
        XCTAssertTrue(denied, "exclusive observer input must be rejected")
    }

    private func loadRequired(_ fixture: TerminalCheckpointNetdFixture, _ id: UUID) async throws -> TerminalCheckpoint {
        let loaded = await TerminalCheckpointStore(directory: fixture.checkpointDirectory).load(sessionID: id)
        return try XCTUnwrap(loaded)
    }

    private func visibleContains(_ core: TerminalSessionCore, marker: String) -> Bool {
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        return renderFrameLines(frame).contains { $0.contains(marker) }
    }

    private func fullText(_ core: TerminalSessionCore) async -> String {
        await core.waitUntilParserIdle()
        return await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Self.size.cols))
    }

    private func extractPID(prefix: String, in text: String) -> Int32? {
        guard let range = text.range(of: prefix) else { return nil }
        return Int32(text[range.upperBound...].prefix(while: \.isNumber))
    }
}
#endif
