#if DEBUG
import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Deterministic regression suite for P2-02b-1b-ii Rework 1 Group C:
/// B6 (save status vs disk consistency under out-of-order settlement & post-commit revocation),
/// B9 (cross-segment `.synthetic` recovery sequence mid-slice checkpoint & cold restore).
@MainActor
final class TerminalCheckpointReworkGroupCTests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_300_000)

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-r1-gc-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            do { try FileManager.default.removeItem(at: dir) } catch {
                if !TerminalCheckpointStore.isNotFoundError(error) {
                    XCTFail("Cleanup failed: \(error)")
                }
            }
        }
        return dir
    }

    private func screenLines(of core: TerminalSessionCore) -> [String] {
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        return renderFrameLines(frame)
    }

    // MARK: - B6: Save Status vs Disk Consistency

    func testB6OldSuccessAfterNewFailureUpdatesLastSavedAtWhileKeepingNewerFailure() async throws {
        let dir = makeTempDir()
        let pausedA = TestAsyncGate()
        let releaseA = TestAsyncGate()
        let store = TerminalCheckpointStore(
            directory: dir,
            beforeCommit: { checkpoint, _ in
                if checkpoint.streamOffset == 5 {
                    pausedA.signal()
                    await releaseA.wait()
                }
            }
        )
        let sessionID = UUID()
        let clock = ManualCheckpointDateClock(Self.t0)
        let shouldFailEncode = OSAllocatedUnfairLock(initialState: false)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            id: sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext(accountID: "acct-b6", hostNodeID: "node-b6").signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), dateProvider: clock.provider,
            framePublishInterval: .zero,
            serializeStateOverride: {
                if shouldFailEncode.withLock({ $0 }) {
                    throw TerminalCheckpointStoreError.invalidCheckpoint
                }
                let g = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 100))
                return try g.serializeState()
            }
        )
        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-b6", accessScope: .owner)))
        await demand.wait(count: 2)
        await fake.inject(.output(makeOutputSegment("AAAAA", at: 0, shellGeneration: 1)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // Save A (order=1, offset=5, tA) pauses in beforeCommit.
        let tA = Self.t0
        let saveATask = Task { await core.saveCheckpoint() }
        await pausedA.wait()

        // New output arrives -> Save B (order=2, offset=10) fails encoding -> settles failure=.encoding.
        clock.advance(by: 10)
        await fake.inject(.output(makeOutputSegment("BBBBB", at: 5, shellGeneration: 1)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        shouldFailEncode.withLock { $0 = true }
        await core.saveCheckpoint()
        XCTAssertEqual(core.state.checkpoint.failure, .encoding)
        XCTAssertNil(core.state.checkpoint.lastSavedAt)

        // Release Save A: A legally commits to disk!
        // Disk now has A (`savedAt == tA`), while newer screen B failed encoding.
        // Status MUST update `lastSavedAt == tA` AND keep `failure == .encoding`!
        releaseA.signal()
        await saveATask.value
        let onDisk = await store.load(sessionID: sessionID)
        XCTAssertEqual(onDisk?.savedAt, tA)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, tA, "B6: disk has Save A so lastSavedAt must equal tA")
        XCTAssertEqual(core.state.checkpoint.failure, .encoding, "B6: older Save A committing must NOT clear newer Save B's .encoding failure")

        // Now test old failure arriving AFTER new success: newer success must keep lastSavedAt and failure == nil.
        let pausedOldFail = TestAsyncGate()
        let releaseOldFail = TestAsyncGate()
        let dir2 = makeTempDir()
        let store2 = TerminalCheckpointStore(
            directory: dir2,
            renameFile: { src, dst in
                // Fail rename ONLY for the older commit when flag is active.
                if shouldFailEncode.withLock({ $0 }) { errno = EIO; return -1 }
                return Darwin.rename(src, dst)
            },
            beforeCommit: { checkpoint, _ in
                if checkpoint.streamOffset == 5 {
                    pausedOldFail.signal()
                    await releaseOldFail.wait()
                }
            }
        )
        shouldFailEncode.withLock { $0 = false }
        let id2 = UUID()
        let clock2 = ManualCheckpointDateClock(Self.t0)
        let demand2 = DemandLatch()
        let fake2 = FakeTerminalPTYTransport(onDemand: { demand2.signal() })
        let core2 = TerminalSessionCore(
            id: id2, transport: fake2, appearance: makeIsolatedAppearance(),
            checkpoints: store2, checkpointing: makeTestCheckpointContext(accountID: "acct-b6-2", hostNodeID: "node-b6").signedIn(to: store2),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), dateProvider: clock2.provider,
            framePublishInterval: .zero
        )
        core2.start()
        await demand2.wait(count: 1)
        await fake2.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-b6-2", accessScope: .owner)))
        await demand2.wait(count: 2)
        await fake2.inject(.output(makeOutputSegment("11111", at: 0, shellGeneration: 1)))
        await demand2.wait(count: 3)
        await core2.waitUntilParserIdle()

        let oldFailTask = Task { await core2.saveCheckpoint() }
        await pausedOldFail.wait()

        clock2.advance(by: 20)
        let tB = clock2.now
        await fake2.inject(.output(makeOutputSegment("22222", at: 5, shellGeneration: 1)))
        await demand2.wait(count: 4)
        await core2.waitUntilParserIdle()
        await core2.saveCheckpoint()
        XCTAssertEqual(core2.state.checkpoint.lastSavedAt, tB)
        XCTAssertNil(core2.state.checkpoint.failure)

        shouldFailEncode.withLock { $0 = true }
        releaseOldFail.signal()
        await oldFailTask.value
        XCTAssertEqual(core2.state.checkpoint.lastSavedAt, tB, "B6: older failure must not overwrite newer lastSavedAt")
        XCTAssertNil(core2.state.checkpoint.failure, "B6: older failure arriving after newer success must not re-introduce failure")

        await core.detach()
        await core2.detach()
    }

    func testB6PostCommitDowngradeRevocationStillReflectsCommittedDiskTimestamp() async throws {
        // 1. Save commits to disk BEFORE guest downgrade, settlement runs AFTER downgrade:
        //    `lastSavedAt` MUST still reflect the committed disk timestamp while `eligibility == .disabled, failure == nil`.
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let id = UUID()
        let clock = ManualCheckpointDateClock(Self.t0)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext(accountID: "acct-b6-3", hostNodeID: "node-b6").signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), dateProvider: clock.provider,
            framePublishInterval: .zero
        )
        let committedBeforeSettle = TestAsyncGate()
        let releaseSettle = TestAsyncGate()
        core.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting {
            committedBeforeSettle.signal()
            await releaseSettle.wait()
        }
        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "r1", ptySessionID: "pty-b6-3", accessScope: .owner)))
        await demand.wait(count: 2)
        await fake.inject(.output(makeOutputSegment("HELLO", at: 0, shellGeneration: 1)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        let saveTask = Task { await core.saveCheckpoint() }
        await committedBeforeSettle.wait()

        // Downgrade to guest BEFORE save settlement executes on parserQueue!
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "r2", ptySessionID: "pty-b6-3", resumed: true, replayFrom: 5, replayUntil: 5, accessScope: .guest)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        XCTAssertNil(core.state.checkpoint.lastSavedAt)

        releaseSettle.signal()
        await saveTask.value
        let disk = await store.load(sessionID: id)
        XCTAssertEqual(disk?.savedAt, Self.t0)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, Self.t0, "B6: post-commit guest downgrade must still reflect committed disk savedAt")
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        XCTAssertNil(core.state.checkpoint.failure)

        // 2. Save commits to disk, then forget(false) revokes & deletes BEFORE settlement executes:
        //    settlement must NOT resurrect `lastSavedAt` or re-enable eligibility.
        let dir2 = makeTempDir()
        let store2 = TerminalCheckpointStore(directory: dir2)
        let id2 = UUID()
        let demand2 = DemandLatch()
        let fake2 = FakeTerminalPTYTransport(onDemand: { demand2.signal() })
        let core2 = TerminalSessionCore(
            id: id2, transport: fake2, appearance: makeIsolatedAppearance(),
            checkpoints: store2, checkpointing: makeTestCheckpointContext(accountID: "acct-b6-4", hostNodeID: "node-b6").signedIn(to: store2),
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), dateProvider: clock.provider,
            framePublishInterval: .zero
        )
        let committed2 = TestAsyncGate()
        let release2 = TestAsyncGate()
        core2.driver.checkpointController.setAfterCommitBeforeSettleHookForTesting {
            committed2.signal()
            await release2.wait()
        }
        core2.start()
        await demand2.wait(count: 1)
        await fake2.inject(.attached(makeTestAttachedInfo(sessionID: "f1", ptySessionID: "pty-b6-4", accessScope: .owner)))
        await demand2.wait(count: 2)
        await fake2.inject(.output(makeOutputSegment("FORGET_ME", at: 0, shellGeneration: 1)))
        await demand2.wait(count: 3)
        await core2.waitUntilParserIdle()

        let saveTask2 = Task { await core2.saveCheckpoint() }
        await committed2.wait()
        let forgetOutcome = await core2.forget(terminating: false)
        XCTAssertEqual(forgetOutcome, .forgotten)
        release2.signal()
        await saveTask2.value
        XCTAssertEqual(core2.state.checkpoint.eligibility, .disabled)
        XCTAssertNil(core2.state.checkpoint.lastSavedAt, "B6: post-forget settlement must not publish deleted savedAt")
        XCTAssertNil(core2.state.checkpoint.failure)

        await core.detach()
    }

    // MARK: - B9: Cross-Segment Synthetic Recovery Mid-Slice Save & Cold Restore

    func testB9MidSyntheticRecoveryCheckpointRestoresCleanlyForSubsequentRealOutput() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let sessionID = UUID()
        let ctx = makeTestCheckpointContext(accountID: "acct-b9", hostNodeID: "node-b9")

        // Real OverflowRecoverySequence from mesh/ptyhost/budget.go:
        // "\x18\x1b[?2026l\x1b[?25h\x1b[0m" split across two `.synthetic` segments mid-CSI!
        let synthPart1 = "\u{18}\u{1B}[?2026"
        let synthPart2 = "l\u{1B}[?25h\u{1B}[0m"

        let demandA = DemandLatch()
        let fakeA = FakeTerminalPTYTransport(onDemand: { demandA.signal() })
        let coreA = TerminalSessionCore(
            id: sessionID, transport: fakeA, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler(),
            dateProvider: ManualCheckpointDateClock(Self.t0).provider, framePublishInterval: .zero
        )
        coreA.start()
        await demandA.wait(count: 1)
        await fakeA.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-b9", accessScope: .owner)))
        await demandA.wait(count: 2)
        await fakeA.inject(.output(makeOutputSegment("BEFORE_GAP\r\n", at: 0, shellGeneration: 1)))
        await demandA.wait(count: 3)
        await fakeA.inject(.streamGap(resumeAt: 100))
        await demandA.wait(count: 4)
        // Deliver ONLY the first half of the synthetic recovery CSI sequence, then save immediately!
        await fakeA.inject(.output(makeSyntheticSegment(synthPart1, at: 100, shellGeneration: 99)))
        await demandA.wait(count: 5)
        await coreA.waitUntilParserIdle()
        await coreA.saveCheckpoint()

        let loadedMidSynth = await store.load(sessionID: sessionID)
        let midSynthCP = try XCTUnwrap(loadedMidSynth)
        XCTAssertEqual(midSynthCP.streamOffset, 100, "B9: mid-synthetic checkpoint offset must stay at streamGap resumeAt")
        XCTAssertEqual(midSynthCP.shellGeneration, 1, "B9: mid-synthetic checkpoint must not adopt synthetic shellGeneration")

        // Verify live Core A itself still completes synthPart2 cleanly without losing its live CSI continuation!
        await fakeA.inject(.output(makeSyntheticSegment(synthPart2, at: 100, shellGeneration: 99)))
        await demandA.wait(count: 6)
        await fakeA.inject(.output(makeOutputSegment("LIVE_AFTER_SYNTH\r\n", at: 100, shellGeneration: 1)))
        await demandA.wait(count: 7)
        await coreA.waitUntilParserIdle()
        XCTAssertTrue(
            screenLines(of: coreA).contains("LIVE_AFTER_SYNTH"),
            "B9: live Core A must complete synthPart2 without printing stray 'l', got \(screenLines(of: coreA).prefix(4))"
        )

        // Now cold-restore a BRAND-NEW Core B from midSynthCP (simulating crash right after mid-synthetic save).
        // The host replays real bytes starting at offset 100 ("HELLO_WORLD\r\n") WITHOUT resending synthPart2!
        let demandB = DemandLatch()
        let fakeB = FakeTerminalPTYTransport(onDemand: { demandB.signal() })
        let coreB = TerminalSessionCore(
            id: sessionID, transport: fakeB, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: midSynthCP, initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), dateProvider: ManualCheckpointDateClock(Self.t0).provider,
            framePublishInterval: .zero
        )
        coreB.start()
        await demandB.wait(count: 1)
        await fakeB.inject(.attached(makeTestAttachedInfo(
            ptySessionID: "pty-b9", resumed: true, replayFrom: 100, replayUntil: 100, shellGeneration: 1, accessScope: .owner
        )))
        await demandB.wait(count: 2)
        await fakeB.inject(.output(makeOutputSegment("HELLO_WORLD\r\n", kind: .live, at: 100, shellGeneration: 1)))
        await demandB.wait(count: 3)
        await coreB.waitUntilParserIdle()

        let linesB = screenLines(of: coreB)
        XCTAssertTrue(linesB.contains("BEFORE_GAP"), "B9: restored Core B must preserve pre-gap screen")
        XCTAssertTrue(
            linesB.contains("HELLO_WORLD"),
            "B9: mid-synthetic CSI must NOT eat 'H' from subsequent real text after cold restore, got \(linesB.prefix(5))"
        )
        XCTAssertEqual(coreB.metrics.parsedOffset, 113)
        XCTAssertEqual(coreB.metrics.parsedShellGeneration, 1)

        await coreA.detach()
        await coreB.detach()
    }
}
#endif
