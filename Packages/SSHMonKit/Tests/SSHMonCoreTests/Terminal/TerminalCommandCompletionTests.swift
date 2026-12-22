#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCommandCompletionTests: XCTestCase {
    private static let observerState = AirTTYPTYControlState(
        role: .observer, writeMode: "exclusive", controllerDeviceName: "OwnerMac"
    )

    private func makeCore(
        transport: any TerminalPTYTransport, callbacks: TerminalSessionPlatformCallbacks,
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        checkpoints: TerminalCheckpointStore = makeIsolatedCheckpointStore().store,
        checkpointing: TerminalCheckpointContext? = nil, restoring read: AirTTYCheckpointRead? = nil
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(scrollbackLines: 200),
            checkpoints: checkpoints, checkpointing: checkpointing, hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read?.value, read: read, opening: .new, initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks, scheduler: scheduler, framePublishInterval: .zero
        )
    }

    private func recordCompletions() -> (storage: OSAllocatedUnfairLock<[TerminalCommandCompletion]>, callbacks: TerminalSessionPlatformCallbacks) {
        let storage = OSAllocatedUnfairLock(initialState: [TerminalCommandCompletion]())
        let callbacks = TerminalSessionPlatformCallbacks(commandFinished: { c in storage.withLock { $0.append(c) } })
        return (storage, callbacks)
    }

    func testMultipleCommandsInSingleSliceDeliverInOrderWithReadableSliceEndRevision() async throws {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-multi"))],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()

        // Three commands finishing in a single live slice.
        let batch =
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo one\r\n\u{1b}]133;C\u{07}ONE\r\n\u{1b}]133;D;0\u{07}"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}false\r\n\u{1b}]133;C\u{07}ERR\r\n\u{1b}]133;D;1\u{07}"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo three\r\n\u{1b}]133;C\u{07}THREE\r\n\u{1b}]133;D;0\u{07}"
        await fake.inject(.output(makeOutputSegment(batch, at: 0)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        let received = completions.withLock { $0 }
        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received.map(\.sessionID), [core.id, core.id, core.id])
        XCTAssertEqual(received.map(\.command), ["echo one", "false", "echo three"])
        XCTAssertEqual(received.map(\.exitCode), [0, 1, 0])
        XCTAssertTrue(received[0].blockID < received[1].blockID && received[1].blockID < received[2].blockID)

        // All three completions in the same slice carry the slice-end readable revision.
        XCTAssertEqual(received[0].revision, core.state.semanticRevision)
        XCTAssertEqual(received[1].revision, core.state.semanticRevision)
        XCTAssertEqual(received[2].revision, core.state.semanticRevision)

        let out0 = try await core.commandOutput(blockID: received[0].blockID, revision: received[0].revision, includeCommand: false)
        let out1 = try await core.commandOutput(blockID: received[1].blockID, revision: received[1].revision, includeCommand: false)
        let out2 = try await core.commandOutput(blockID: received[2].blockID, revision: received[2].revision, includeCommand: false)
        XCTAssertEqual(out0, "ONE")
        XCTAssertEqual(out1, "ERR")
        XCTAssertEqual(out2, "THREE")

        await core.detach()
    }

    func testImplicitFinishViaPromptAAndDuplicateOrphanAndPlainOutputSuppression() async {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-implicit"))],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()

        // 1. Plain shell prompt output without OSC 133 never fabricates completion.
        var offset: UInt64 = 0
        let plain = makeOutputSegment("user@host:~$ ls\r\nfile.txt\r\nuser@host:~$ ", at: offset)
        offset = plain.offsets.upperBound
        await fake.inject(.output(plain))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        XCTAssertTrue(completions.withLock { $0.isEmpty })

        // 2. Orphan D without active block -> 0 completions.
        let orphanD = makeOutputSegment("\u{1b}]133;D;9\u{07}", at: offset)
        offset = orphanD.offsets.upperBound
        await fake.inject(.output(orphanD))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        XCTAssertTrue(completions.withLock { $0.isEmpty })

        // 3. Running block implicitly finished by next OSC 133;A -> 1 completion with exitCode == nil.
        let runningThenA = makeOutputSegment(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}sleep 1\r\n\u{1b}]133;C\u{07}partial\r\n\u{1b}]133;A\u{07}$ ",
            at: offset
        )
        offset = runningThenA.offsets.upperBound
        await fake.inject(.output(runningThenA))
        await demand.wait(count: 5)
        await core.waitUntilParserIdle()
        let afterImplicit = completions.withLock { $0 }
        XCTAssertEqual(afterImplicit.count, 1)
        XCTAssertEqual(afterImplicit[0].command, "sleep 1")
        XCTAssertNil(afterImplicit[0].exitCode)

        // 4. Prompt/commandInput superseded by another A (never ran) -> 0 completions.
        let cancelledPrompt = makeOutputSegment("\u{1b}]133;B\u{07}echo nope^C\r\n\u{1b}]133;A\u{07}$ ", at: offset)
        offset = cancelledPrompt.offsets.upperBound
        await fake.inject(.output(cancelledPrompt))
        await demand.wait(count: 6)
        await core.waitUntilParserIdle()
        XCTAssertEqual(completions.withLock { $0.count }, 1)

        // 5. Explicit D followed by duplicate D -> delivers exactly once.
        let dupD = makeOutputSegment(
            "\u{1b}]133;B\u{07}pwd\r\n\u{1b}]133;C\u{07}/tmp\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;D;0\u{07}\u{1b}]133;D;2\u{07}",
            at: offset
        )
        offset = dupD.offsets.upperBound
        await fake.inject(.output(dupD))
        await demand.wait(count: 7)
        await core.waitUntilParserIdle()
        let finalList = completions.withLock { $0 }
        XCTAssertEqual(finalList.count, 2)
        XCTAssertEqual(finalList[1].command, "pwd")
        XCTAssertEqual(finalList[1].exitCode, 0)

        await core.detach()
    }

    func testReplayRestoreSyntheticLocalResizeAndLateProbeDeliverZeroCompletions() async throws {
        let (completions, callbacks) = recordCompletions()
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let store = makeIsolatedCheckpointStore().store
        let ctx = makeTestCheckpointContext(accountID: "acct-comp").signedIn(to: store)

        // Build and save a checkpoint containing a finished command block (high-water nextBlockID = 2).
        let seedTransport = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(sessionID: "sess-seed", ptySessionID: "pty-cp", shellGeneration: 1)),
            .output(makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}seed\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}", at: 0))
        ])
        let seedCore = makeCore(transport: seedTransport, callbacks: .init(), checkpoints: store, checkpointing: ctx)
        seedCore.start()
        let seedDone = await waitUntil(seedCore) { $0.metrics.parsedOffset > 0 }
        XCTAssertTrue(seedDone)
        let seedSnap = await seedCore.semanticSnapshot()
        XCTAssertEqual(seedSnap.blocks.count, 1)
        let seedBlockID = seedSnap.blocks[0].id
        await seedCore.saveCheckpoint()
        await seedCore.detach()

        let access = try XCTUnwrap(seedCore.checkpointAccess)
        let loadedRead = try await store.load(sessionID: seedCore.id, using: access)
        let loaded = try XCTUnwrap(loadedRead)
        let baseOffset = loaded.value.streamOffset

        let replayPayload = "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}replayed\r\n\u{1b}]133;C\u{07}rep\r\n\u{1b}]133;D;0\u{07}"
        let replaySeg = makeOutputSegment(replayPayload, kind: .replay, at: baseOffset, shellGeneration: 1)
        let afterReplayOffset = replaySeg.offsets.upperBound
        let synthSeg = makeSyntheticSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}synth\r\n\u{1b}]133;C\u{07}syn\r\n\u{1b}]133;D;0\u{07}", at: afterReplayOffset, shellGeneration: 1)
        let fake = FakeTerminalPTYTransport(
            script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-restored", ptySessionID: "pty-cp", resumed: true, replayFrom: baseOffset, replayUntil: afterReplayOffset, shellGeneration: 1)),
                .output(replaySeg), .replayEnded(at: afterReplayOffset), .output(synthSeg)
            ],
            onDemand: { demand.signal() }
        )
        let restored = TerminalSessionCore(
            id: seedCore.id, transport: fake, appearance: makeIsolatedAppearance(scrollbackLines: 200),
            checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
            restoring: loaded.value, read: loaded, opening: .new, initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks, scheduler: scheduler, framePublishInterval: .zero
        )
        restored.start(); await demand.wait(count: 5); await restored.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: restored, by: .seconds(1))

        // Local resize/reflow and duplicate live D after replayed/synthetic finish -> still 0 completions.
        let layout = TerminalLayoutSnapshot(
            revision: 1, drawableSize: TerminalPixelSize(width: 800, height: 768), scale: 2,
            cellMetrics: TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2, baselinePoints: 12), columns: 50, rows: 24
        )
        let palette = TerminalEnginePalette(
            ansi16: Array(repeating: TerminalFrameColor(red: 0, green: 0, blue: 0), count: 16),
            foreground: TerminalFrameColor(red: 65535, green: 65535, blue: 65535), background: TerminalFrameColor(red: 0, green: 0, blue: 0)
        )
        _ = await restored.applyConfiguration(TerminalEngineConfiguration(
            revision: 1, layout: layout, palette: palette, scrollbackLines: 1_000, cursorStyle: .blinkBlock, osc52Policy: .allow
        ))
        let dupLiveD = makeOutputSegment("\u{1b}]133;D;0\u{07}", kind: .live, at: afterReplayOffset, shellGeneration: 1)
        await fake.inject(.output(dupLiveD)); await demand.wait(count: 6); await restored.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: restored, by: .seconds(1))
        XCTAssertTrue(completions.withLock { $0.isEmpty }, "Restore/replay/synthetic/reflow/late probe/dup D must deliver 0 completions")

        // Next live command must allocate a blockID strictly greater than checkpoint's high-water mark!
        let liveCmd = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}after-restore\r\n\u{1b}]133;C\u{07}live\r\n\u{1b}]133;D;0\u{07}", kind: .live, at: dupLiveD.offsets.upperBound, shellGeneration: 1)
        await fake.inject(.output(liveCmd)); await demand.wait(count: 7); await restored.waitUntilParserIdle()
        let finalCompletions = completions.withLock { $0 }
        XCTAssertEqual(finalCompletions.count, 1); XCTAssertGreaterThan(finalCompletions[0].blockID, seedBlockID); XCTAssertEqual(finalCompletions[0].command, "after-restore")
        await restored.detach()
    }

    func testOldGenerationReplayFollowedByNewGenerationOrphanDDeliversZeroCompletions() async {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        // Gen 1 replay leaves block 1 running (A B C without D).
        let gen1Replay = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}old-gen-cmd\r\n\u{1b}]133;C\u{07}running...\r\n", kind: .replay, at: 0, shellGeneration: 1)
        let afterGen1 = gen1Replay.offsets.upperBound
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-gen", replayFrom: 0, replayUntil: afterGen1, shellGeneration: 2)), .output(gen1Replay), .replayEnded(at: afterGen1)],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start(); await demand.wait(count: 4); await core.waitUntilParserIdle()

        // New generation 2 delivers an orphan live D -> output generation switched (1 -> 2), so active block was detached!
        let orphanGen2D = makeOutputSegment("\u{1b}]133;D;0\u{07}", kind: .live, at: afterGen1, shellGeneration: 2)
        await fake.inject(.output(orphanGen2D)); await demand.wait(count: 5); await core.waitUntilParserIdle()
        XCTAssertTrue(completions.withLock { $0.isEmpty }, "Orphan D from new shell generation must never finish old generation's block")

        // Screen content from old generation is preserved, and new gen 2 command gets a strictly higher blockID.
        let gen2Cmd = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}gen2-cmd\r\n\u{1b}]133;C\u{07}ok2\r\n\u{1b}]133;D;0\u{07}", kind: .live, at: orphanGen2D.offsets.upperBound, shellGeneration: 2)
        await fake.inject(.output(gen2Cmd)); await demand.wait(count: 6); await core.waitUntilParserIdle()

        let snap = await core.semanticSnapshot()
        XCTAssertEqual(snap.blocks.count, 2); XCTAssertEqual(snap.blocks[0].commandText, "old-gen-cmd"); XCTAssertEqual(snap.blocks[0].phase, .running)
        XCTAssertEqual(snap.blocks[1].commandText, "gen2-cmd"); XCTAssertGreaterThan(snap.blocks[1].id, snap.blocks[0].id)
        let delivered = completions.withLock { $0 }
        XCTAssertEqual(delivered.count, 1); XCTAssertEqual(delivered[0].blockID, snap.blocks[1].id); XCTAssertEqual(delivered[0].command, "gen2-cmd")
        await core.detach()
    }

    func testSamePTYReattachPreservesActiveBlockWhileReplacedPTYAndRISDoNotReuseID() async throws {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-1", ptySessionID: "pty-A", shellGeneration: 1))],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()

        // Start running command on pty-A gen 1.
        var offset: UInt64 = 0
        let startSeg = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}long-job\r\n\u{1b}]133;C\u{07}step1\r\n", at: offset, shellGeneration: 1)
        offset = startSeg.offsets.upperBound
        await fake.inject(.output(startSeg))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // Same PTY, same generation reconnect/reattach preserves active block & finished output readability!
        await fake.inject(.attached(makeTestAttachedInfo(
            sessionID: "sess-2", ptySessionID: "pty-A", resumed: true, replayFrom: offset, replayUntil: offset, shellGeneration: 1
        )))
        let finishSame = makeOutputSegment("step2\r\n\u{1b}]133;D;0\u{07}", at: offset, shellGeneration: 1)
        offset = finishSame.offsets.upperBound
        await fake.inject(.output(finishSame))
        await demand.wait(count: 5)
        await core.waitUntilParserIdle()

        let firstList = completions.withLock { $0 }
        XCTAssertEqual(firstList.count, 1)
        XCTAssertEqual(firstList[0].command, "long-job")
        let firstID = firstList[0].blockID
        let samePTYSnap = await core.semanticSnapshot()
        let samePTYOut = try await core.commandOutput(blockID: firstID, revision: samePTYSnap.revision, includeCommand: false)
        XCTAssertEqual(samePTYOut, "step1\nstep2")

        // Start block 2 running, then replace PTY (pty-B) -> invalidates old generation (both finished block 1 & running block 2)!
        let start2 = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}abandoned\r\n\u{1b}]133;C\u{07}old\r\n", at: offset, shellGeneration: 1)
        offset = start2.offsets.upperBound
        await fake.inject(.output(start2))
        await demand.wait(count: 6)
        await core.waitUntilParserIdle()

        await fake.inject(.attached(makeTestAttachedInfo(
            sessionID: "sess-3", ptySessionID: "pty-B", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: true
        )))
        let newPtyOrphan = makeOutputSegment("\u{1b}[2;1H\u{1b}[2Knew-shell\u{1b}[6;1H\u{1b}]133;D;0\u{07}", at: 0, shellGeneration: 1)
        await fake.inject(.output(newPtyOrphan))
        await demand.wait(count: 8)
        await core.waitUntilParserIdle()
        XCTAssertEqual(completions.withLock { $0.count }, 1, "Orphan D on new PTY must not finish old PTY's running block")
        let replacedSnap = await core.semanticSnapshot()
        for oldID in [firstID, firstID + 1] {
            do {
                _ = try await core.commandOutput(blockID: oldID, revision: replacedSnap.revision, includeCommand: false)
                XCTFail("Old-generation block \(oldID) must throw .unavailable")
            } catch let error as TerminalSemanticReadError {
                XCTAssertEqual(error, .unavailable)
            }
        }

        // RIS (buffer rebuild) + new command on pty-B must NOT regress blockID!
        let risAndCmd = makeOutputSegment(
            "\u{1b}c\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}fresh\r\n\u{1b}]133;C\u{07}hi\r\n\u{1b}]133;D;0\u{07}",
            at: newPtyOrphan.offsets.upperBound,
            shellGeneration: 1
        )
        await fake.inject(.output(risAndCmd))
        await demand.wait(count: 9)
        await core.waitUntilParserIdle()

        let secondList = completions.withLock { $0 }
        XCTAssertEqual(secondList.count, 2)
        XCTAssertGreaterThan(secondList[1].blockID, firstID + 1)
        XCTAssertEqual(secondList[1].command, "fresh")
        let freshID = secondList[1].blockID

        // replacedSession: true even with the same ptySessionID is a distinct host: valid until first byte, invalidated on feed.
        await fake.inject(.attached(makeTestAttachedInfo(
            sessionID: "sess-4", ptySessionID: "pty-B", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: true
        )))
        await demand.wait(count: 10); await core.waitUntilParserIdle()
        let beforeReplacedBytes = await core.semanticSnapshot()
        let stillFresh = try await core.commandOutput(blockID: freshID, revision: beforeReplacedBytes.revision, includeCommand: false)
        XCTAssertEqual(stillFresh, "hi")
        let sameIDNewHostSeg = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}reborn\r\n\u{1b}]133;C\u{07}ok4\r\n\u{1b}]133;D;0\u{07}", at: 0, shellGeneration: 1)
        await fake.inject(.output(sameIDNewHostSeg))
        await demand.wait(count: 11); await core.waitUntilParserIdle()
        let afterReplacedBytes = await core.semanticSnapshot()
        do {
            _ = try await core.commandOutput(blockID: freshID, revision: afterReplacedBytes.revision, includeCommand: false)
            XCTFail("Old host block \(freshID) must throw .unavailable after replacedSession bytes feed")
        } catch let error as TerminalSemanticReadError { XCTAssertEqual(error, .unavailable) }
        let rebornID = try XCTUnwrap(afterReplacedBytes.blocks.last?.id)
        let rebornOut = try await core.commandOutput(blockID: rebornID, revision: afterReplacedBytes.revision, includeCommand: false)
        XCTAssertEqual(rebornOut, "ok4")

        // Subsequent normal reattach to the replaced PTY keeps its output readable.
        await fake.inject(.attached(makeTestAttachedInfo(
            sessionID: "sess-5", ptySessionID: "pty-B", resumed: true,
            replayFrom: sameIDNewHostSeg.offsets.upperBound, replayUntil: sameIDNewHostSeg.offsets.upperBound, shellGeneration: 1
        )))
        let afterReattachSeg = makeOutputSegment("still-same\r\n", at: sameIDNewHostSeg.offsets.upperBound, shellGeneration: 1)
        await fake.inject(.output(afterReattachSeg))
        await demand.wait(count: 13); await core.waitUntilParserIdle()
        let afterReattachSnap = await core.semanticSnapshot()
        let rebornStill = try await core.commandOutput(blockID: rebornID, revision: afterReattachSnap.revision, includeCommand: false)
        XCTAssertEqual(rebornStill, "ok4")

        await core.detach()
    }

    func testExclusiveObserverReceivesCompletionsAndDeliveredEndPreservesQueuedLiveCompletion() async {
        let (completions, callbacks) = recordCompletions()
        let cmd = "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}observed\r\n\u{1b}]133;C\u{07}done\r\n\u{1b}]133;D;0\u{07}"
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(sessionID: "sess-obs")),
            .controlChanged(Self.observerState),
            .output(makeOutputSegment(cmd, kind: .live, at: 0)),
            .ended(exitCode: 0, error: nil)
        ])
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        let ended = await waitUntil(core) {
            if case .ended = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertFalse(core.state.canWrite, "Exclusive observer must not have write permission")
        let delivered = completions.withLock { $0 }
        XCTAssertEqual(delivered.count, 1, "Completion notification must not require write permission and must survive ordered .ended barrier")
        XCTAssertEqual(delivered[0].command, "observed")
        XCTAssertEqual(delivered[0].exitCode, 0)
    }

    func testUnExecutedPromptToDUpdatesSnapshotWithoutDeliveringCompletionCallback() async {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-no-c"))],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        await demand.wait(count: 2)
        await core.waitUntilParserIdle()

        // Empty Enter (A -> D;0) and Ctrl-C at prompt (A -> B -> D;130) never reached OSC 133;C.
        let payload =
            "\u{1b}]133;A\u{07}$ \u{1b}]133;D;0\u{07}\r\n"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}partial^C\r\n\u{1b}]133;D;130\u{07}"
        let seg1 = makeOutputSegment(payload, at: 0)
        await fake.inject(.output(seg1))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        XCTAssertTrue(completions.withLock { $0.isEmpty }, "A->D without C must never deliver commandFinished")
        let snap = await core.semanticSnapshot()
        XCTAssertEqual(snap.blocks.count, 2)
        XCTAssertEqual(snap.blocks[0].phase, .finished)
        XCTAssertEqual(snap.blocks[0].exitCode, 0)
        XCTAssertEqual(snap.blocks[1].phase, .finished)
        XCTAssertEqual(snap.blocks[1].exitCode, 130)

        // Real executed command (A -> B -> C -> D) delivers exactly once.
        let seg2 = makeOutputSegment(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}uname\r\n\u{1b}]133;C\u{07}Darwin\r\n\u{1b}]133;D;0\u{07}",
            at: seg1.offsets.upperBound
        )
        await fake.inject(.output(seg2))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        let delivered = completions.withLock { $0 }
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered[0].command, "uname")
        XCTAssertEqual(delivered[0].exitCode, 0)
        await core.detach()
    }

    func testShellReplacedBeforeLateG1FinishCompletesOnceAndInvalidatesOnFirstG2Byte() async throws {
        let (completions, callbacks) = recordCompletions()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-p1", ptySessionID: "pty-p1", shellGeneration: 1))],
            onDemand: { demand.signal() }
        )
        let core = makeCore(transport: fake, callbacks: callbacks)
        core.start()
        var dc = 2; var offset: UInt64 = 0
        await demand.wait(count: dc); await core.waitUntilParserIdle()

        // 1. G1 C parsed (block 1 running).
        let g1Start = makeOutputSegment("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}build\r\n\u{1b}]133;C\u{07}step1\r\n", at: offset, shellGeneration: 1)
        offset = g1Start.offsets.upperBound; dc += 1
        await fake.inject(.output(g1Start)); await demand.wait(count: dc); await core.waitUntilParserIdle()

        // 2. Control frame shellReplaced(G2) + empty G2 + synthetic G2 arrive before G1 finishes.
        let emptyG2 = AirTTYTerminalOutput(bytes: Data(), kind: .live, offsets: offset..<offset, shellGeneration: 2)
        let synthG2 = makeSyntheticSegment("\u{1b}[0m", at: offset, shellGeneration: 2)
        dc += 3
        await fake.inject(.shellReplaced(generation: 2))
        await fake.inject(.output(emptyG2))
        await fake.inject(.output(synthG2))
        await demand.wait(count: dc); await core.waitUntilParserIdle()
        XCTAssertEqual(core.metrics.writableShellGeneration, 2, "Input safety writable generation must still advance on shellReplaced")
        XCTAssertTrue(completions.withLock { $0.isEmpty })

        // 3. Late live D still belonging to G1 arrives -> G1 completes normally, delivers once, output readable!
        let g1Finish = makeOutputSegment("step2\r\n\u{1b}]133;D;0\u{07}", at: offset, shellGeneration: 1)
        offset = g1Finish.offsets.upperBound; dc += 1
        await fake.inject(.output(g1Finish)); await demand.wait(count: dc); await core.waitUntilParserIdle()

        let delivered = completions.withLock { $0 }
        XCTAssertEqual(delivered.count, 1)
        let completion = try XCTUnwrap(delivered.first)
        XCTAssertEqual(completion.command, "build"); XCTAssertEqual(completion.exitCode, 0)
        let doneSnap = await core.semanticSnapshot()
        XCTAssertEqual(doneSnap.blocks.count, 1); XCTAssertEqual(doneSnap.blocks[0].phase, .finished); XCTAssertEqual(doneSnap.blocks[0].exitCode, 0)
        let outByEvent = try await core.commandOutput(blockID: completion.blockID, revision: completion.revision, includeCommand: false)
        XCTAssertEqual(outByEvent, "step1\nstep2")
        let outBySnap = try await core.commandOutput(blockID: doneSnap.blocks[0].id, revision: doneSnap.revision, includeCommand: false)
        XCTAssertEqual(outBySnap, "step1\nstep2")

        // 4. First non-empty non-synthetic G2 segment invalidates G1 output without duplicate completion.
        let g2First = makeOutputSegment("new-shell\r\n", at: offset, shellGeneration: 2)
        offset = g2First.offsets.upperBound; dc += 1
        await fake.inject(.output(g2First)); await demand.wait(count: dc); await core.waitUntilParserIdle()
        XCTAssertEqual(completions.withLock { $0.count }, 1)
        let afterG2Snap = await core.semanticSnapshot()
        XCTAssertGreaterThan(afterG2Snap.revision, doneSnap.revision)
        do {
            _ = try await core.commandOutput(blockID: doneSnap.blocks[0].id, revision: afterG2Snap.revision, includeCommand: false)
            XCTFail("G1 block must throw .unavailable once G2 bytes are fed")
        } catch let error as TerminalSemanticReadError { XCTAssertEqual(error, .unavailable) }
        await core.detach()
    }
}
#endif
