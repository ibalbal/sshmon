import Foundation
import os
import XCTest
@testable import SwiftTerm

final class TerminalSemanticSnapshotTests: XCTestCase {
    private final class NullDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private func feedAll(_ text: String, into guardState: TerminalStateGuard) -> [TerminalParseEvent] {
        var remaining = Array(text.utf8)[...]
        var events: [TerminalParseEvent] = []
        while !remaining.isEmpty {
            let consumed = guardState.feed(remaining)
            XCTAssertGreaterThan(consumed, 0)
            events.append(contentsOf: guardState.drainEvents())
            remaining = remaining.dropFirst(consumed)
        }
        return events
    }

    func testExistingEngineSemanticDefectsFixed() {
        let terminal = Terminal(delegate: NullDelegate(), options: TerminalOptions(cols: 5, rows: 6, scrollback: 10))
        terminal.feed(text: "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}w\r\n\u{1b}]133;C\u{07}abcd中\r\n\u{1b}]133;D;0\u{07}")
        let beforeReset = terminal.semanticCommandBlocks
        XCTAssertEqual(beforeReset.count, 1)
        XCTAssertEqual(terminal.extractCommandOutput(for: beforeReset[0]), "abcd中")

        terminal.feed(text: "\u{1b}[2J\u{1b}[HNEW0\r\nNEW1\r\nNEW2\r\n")
        XCTAssertTrue(terminal.semanticCommandBlocks.isEmpty, "ED 2 must invalidate erased block markers")

        terminal.resetToInitialState()
        terminal.feed(text: "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}x\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}")
        let afterReset = terminal.semanticCommandBlocks
        XCTAssertEqual(afterReset.count, 1)
        XCTAssertGreaterThan(afterReset[0].id, beforeReset[0].id)
    }

    func testSingleCompletionTransitionForExplicitDImplicitAAndDuplicateOrphanSuppression() {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 12, scrollback: 50))
        let events = feedAll(
            "\u{1b}]133;D;9\u{07}"                                                        // orphan D -> no completion
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}run1\r\n\u{1b}]133;C\u{07}out1\r\n"  // running block 1
            + "\u{1b}]133;A\u{07}$ "                                                       // implicit finish block 1 (exitCode nil) + start block 2
            + "\u{1b}]133;B\u{07}cancelled\r\n\u{1b}]133;A\u{07}$ "                        // commandInput superseded -> no completion; starts block 3
            + "\u{1b}]133;B\u{07}run3\r\n\u{1b}]133;C\u{07}out3\r\n"
            + "\u{1b}]133;D;42\u{07}\u{1b}]133;D;0\u{07}",                                 // explicit D once + duplicate D ignored
            into: guardState
        )

        let completions = events.compactMap { event -> TerminalSemanticCommandFinished? in
            if case .semanticCommandFinished(let c) = event { return c }
            return nil
        }
        XCTAssertEqual(completions, [
            TerminalSemanticCommandFinished(blockID: 1, command: "run1", exitCode: nil),
            TerminalSemanticCommandFinished(blockID: 3, command: "run3", exitCode: 42)
        ])

        // Existing raw semanticMark events remain intact for plugins.
        let marks = events.compactMap { event -> TerminalSemanticMark? in
            if case .semanticMark(let m) = event { return m }
            return nil
        }
        XCTAssertEqual(marks, [
            .commandFinished(exitCode: 9),
            .promptStart, .commandStart, .commandExecuted,
            .promptStart, .commandStart, .promptStart,
            .commandStart, .commandExecuted,
            .commandFinished(exitCode: 42), .commandFinished(exitCode: 0)
        ])
    }

    func testMonotonicBlockIDAcrossCheckpointRestoreAndBufferRebuild() throws {
        let source = TerminalStateGuard(options: TerminalOptions(cols: 60, rows: 10, scrollback: 40))
        _ = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c1\r\n\u{1b}]133;C\u{07}o1\r\n\u{1b}]133;D;0\u{07}"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c2\r\n\u{1b}]133;C\u{07}o2\r\n\u{1b}]133;D;0\u{07}",
            into: source
        )
        let sourceSnap = source.semanticSnapshot()
        XCTAssertEqual(sourceSnap.blocks.map(\.id), [1, 2])
        let archived = try source.serializeState()

        // Cold restore into a brand new guard must preserve high-water nextBlockID (3).
        let restored = TerminalStateGuard(options: TerminalOptions(cols: 60, rows: 10, scrollback: 40))
        let beforeRestoreRev = restored.semanticStateSummary().revision
        try restored.restoreState(archived)
        let afterRestoreRev = restored.semanticStateSummary().revision
        XCTAssertGreaterThan(afterRestoreRev, beforeRestoreRev)
        XCTAssertNotEqual(afterRestoreRev, sourceSnap.revision)

        _ = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c3\r\n\u{1b}]133;C\u{07}o3\r\n\u{1b}]133;D;0\u{07}",
            into: restored
        )
        let afterNewCmdSnap = restored.semanticSnapshot()
        XCTAssertEqual(afterNewCmdSnap.blocks.map(\.id), [1, 2, 3])
        // Cold-restored finished blocks 1 & 2 are old-generation -> .unavailable; new block 3 is readable.
        XCTAssertThrowsError(
            try restored.extractCommandOutput(blockID: 1, revision: afterNewCmdSnap.revision, includeCommand: false)
        ) { error in
            XCTAssertEqual(error as? TerminalGuardSemanticReadError, .unavailable)
        }
        XCTAssertEqual(
            try restored.extractCommandOutput(blockID: 3, revision: afterNewCmdSnap.revision, includeCommand: false),
            "o3"
        )

        // RIS / resetNormalBuffer must NEVER regress nextBlockID below 4.
        _ = feedAll("\u{1b}c\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c4\r\n\u{1b}]133;C\u{07}o4\r\n\u{1b}]133;D;0\u{07}", into: restored)
        XCTAssertEqual(restored.semanticSnapshot().blocks.map(\.id), [4])

        // Both buffers share Terminal's unique allocator, and restoring an older checkpoint
        // with a lower nextID (3) into a terminal already at 5 must raise-only and never regress.
        restored.readContent { terminal in
            XCTAssertEqual(terminal.normalBuffer.semanticTracker.nextBlockID, 5)
            XCTAssertEqual(terminal.altBuffer.semanticTracker.nextBlockID, 5)
        }
        try restored.restoreState(archived)
        restored.readContent { terminal in
            XCTAssertEqual(terminal.normalBuffer.semanticTracker.nextBlockID, 5)
            XCTAssertEqual(terminal.altBuffer.semanticTracker.nextBlockID, 5)
        }
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c5\r\n\u{1b}]133;C\u{07}o5\r\n\u{1b}]133;D;0\u{07}", into: restored)
        XCTAssertEqual(restored.semanticSnapshot().blocks.last?.id, 5)
    }

    func testSemanticRevisionProcessUniqueAndAdvancementRules() throws {
        let guardA = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 5, scrollback: 4))
        let guardB = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 5, scrollback: 4))

        let revA0 = guardA.semanticStateSummary().revision
        let revB0 = guardB.semanticStateSummary().revision
        XCTAssertNotEqual(revA0, revB0, "Revisions must be process-unique across guards")

        // Plain terminal with no OSC 133 does not churn semanticRevision even across scroll/alt-screen.
        _ = feedAll("line1\r\nline2\r\nline3\r\nline4\r\nline5\r\nline6\r\n\u{1b}[?1049hALT\u{1b}[?1049l", into: guardA)
        XCTAssertEqual(guardA.semanticStateSummary().revision, revA0)

        // Running command advances revision on C and when live output rows grow.
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}live\r\n\u{1b}]133;C\u{07}", into: guardA)
        let revC = guardA.semanticStateSummary().revision
        XCTAssertGreaterThan(revC, revA0)

        _ = feedAll("out-1\r\n", into: guardA)
        let revOut1 = guardA.semanticStateSummary().revision
        XCTAssertGreaterThan(revOut1, revC)

        _ = feedAll("out-2\r\n", into: guardA)
        let revOut2 = guardA.semanticStateSummary().revision
        XCTAssertGreaterThan(revOut2, revOut1)

        _ = feedAll("\u{1b}]133;D;0\u{07}", into: guardA)
        let revDone = guardA.semanticStateSummary().revision
        XCTAssertGreaterThan(revDone, revOut2)

        // Duplicate D and orphan D do NOT advance revision.
        _ = feedAll("\u{1b}]133;D;0\u{07}", into: guardA)
        XCTAssertEqual(guardA.semanticStateSummary().revision, revDone)

        // Alternate screen switch bumps revision and hides normal blocks without mixing linesTop.
        _ = feedAll("\u{1b}[?1049hVIM", into: guardA)
        let altSnap = guardA.semanticSnapshot()
        XCTAssertGreaterThan(altSnap.revision, revDone)
        XCTAssertEqual(altSnap.historyTrimBaseline, 0)
        XCTAssertTrue(altSnap.blocks.isEmpty)
        XCTAssertTrue(guardA.semanticStateSummary().modes.alternateScreen)

        _ = feedAll("\u{1b}[?1049l", into: guardA)
        let backSnap = guardA.semanticSnapshot()
        XCTAssertGreaterThan(backSnap.revision, altSnap.revision)
        XCTAssertEqual(backSnap.blocks.count, 1)

        // Reflow bumps revision and reflowGeneration.
        guardA.resize(cols: 12, rows: 5)
        let reflowSnap = guardA.semanticSnapshot()
        XCTAssertGreaterThan(reflowSnap.revision, backSnap.revision)
        XCTAssertGreaterThan(reflowSnap.reflowGeneration, backSnap.reflowGeneration)

        // Cross-guard revision is rejected as .stale.
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}b1\r\n\u{1b}]133;C\u{07}ob\r\n\u{1b}]133;D;0\u{07}", into: guardB)
        let snapB = guardB.semanticSnapshot()
        XCTAssertThrowsError(
            try guardA.extractCommandOutput(blockID: snapB.blocks[0].id, revision: snapB.revision, includeCommand: false)
        ) { error in
            XCTAssertEqual(error as? TerminalGuardSemanticReadError, .stale)
        }
    }

    func testNoNewlineDToASameRowAndImplicitARemainReadableAndSyncReflowPreservesOutput() throws {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 20))
        // 1. printf foo (no trailing newline) -> D;0 -> same-row A prompt.
        let events1 = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}printf foo\r\n\u{1b}]133;C\u{07}foo\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}$ ",
            into: guardState
        )
        XCTAssertEqual(
            events1.compactMap { if case .semanticCommandFinished(let c) = $0 { return c }; return nil },
            [TerminalSemanticCommandFinished(blockID: 1, command: "printf foo", exitCode: 0)]
        )
        let snap1 = guardState.semanticSnapshot()
        XCTAssertEqual(
            try guardState.extractCommandOutput(blockID: 1, revision: snap1.revision, includeCommand: false),
            "foo",
            "Same-row OSC 133;A after no-newline D must keep finished output readable"
        )

        // 2. printf bar (no trailing newline) -> implicit finish via same-row OSC 133;A (exitCode == nil).
        let events2 = feedAll(
            "\u{1b}]133;B\u{07}printf bar\r\n\u{1b}]133;C\u{07}bar\u{1b}]133;A\u{07}$ ",
            into: guardState
        )
        XCTAssertEqual(
            events2.compactMap { if case .semanticCommandFinished(let c) = $0 { return c }; return nil },
            [TerminalSemanticCommandFinished(blockID: 2, command: "printf bar", exitCode: nil)]
        )
        let snap2 = guardState.semanticSnapshot()
        XCTAssertEqual(
            try guardState.extractCommandOutput(blockID: 2, revision: snap2.revision, includeCommand: false),
            "bar",
            "Implicit A completion on same row must remain readable"
        )

        // 3. Synchronized output (DEC 2026) snapshot + width reflow keep outputs readable.
        _ = feedAll("\u{1b}[?2026h\u{1b}]133;B\u{07}echo sync\r\n\u{1b}]133;C\u{07}synced-output-line\r\n\u{1b}]133;D;0\u{07}\u{1b}[?2026l", into: guardState)
        let snapSync = guardState.semanticSnapshot()
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 1, revision: snapSync.revision, includeCommand: false), "foo")
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 3, revision: snapSync.revision, includeCommand: false), "synced-output-line")

        guardState.resize(cols: 12, rows: 10)
        let snapNarrow = guardState.semanticSnapshot()
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 1, revision: snapNarrow.revision, includeCommand: false), "foo")
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 2, revision: snapNarrow.revision, includeCommand: false), "bar")
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 3, revision: snapNarrow.revision, includeCommand: false), "synced-output-line")
    }

    func testSamePTYRewriteReturnsDisplayedTextWhileGenerationAdvanceInvalidatesOldFinishedAndRunningBlocks() throws {
        // 1. Same PTY rewriting lines between C and D returns currently displayed text (including after reflow).
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 20))
        _ = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}multi\r\n\u{1b}]133;C\u{07}line1\r\nline2\r\nline3\r\n\u{1b}]133;D;0\u{07}",
            into: guardState
        )
        _ = feedAll("\u{1b}[3;1H\u{1b}[2Krewritten", into: guardState)
        let snapRewritten = guardState.semanticSnapshot()
        XCTAssertEqual(
            try guardState.extractCommandOutput(blockID: 1, revision: snapRewritten.revision, includeCommand: false),
            "line1\nrewritten\nline3"
        )
        guardState.resize(cols: 20, rows: 10)
        let snapReflowed = guardState.semanticSnapshot()
        XCTAssertEqual(
            try guardState.extractCommandOutput(blockID: 1, revision: snapReflowed.revision, includeCommand: false),
            "line1\nrewritten\nline3"
        )

        // Cold restore after rewrite must NOT resurrect old finished block (Codex P0).
        let archived = try guardState.serializeState()
        let restored = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 10, scrollback: 20))
        try restored.restoreState(archived)
        let restoredSnap = restored.semanticSnapshot()
        XCTAssertEqual(restoredSnap.blocks.count, 1)
        XCTAssertEqual(restoredSnap.blocks[0].commandText, "multi")
        XCTAssertEqual(restoredSnap.blocks[0].exitCode, 0)
        XCTAssertThrowsError(
            try restored.extractCommandOutput(blockID: 1, revision: restoredSnap.revision, includeCommand: false)
        ) { error in
            XCTAssertEqual(error as? TerminalGuardSemanticReadError, .unavailable)
        }

        // 2. Generation advance invalidates old finished & running blocks even when new shell edits old lines or sends A/D.
        let genGuard = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 20))
        _ = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}done\r\n\u{1b}]133;C\u{07}a1\r\na2\r\na3\r\n\u{1b}]133;D;0\u{07}"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}run\r\n\u{1b}]133;C\u{07}part\r\n",
            into: genGuard
        )
        let revBefore = genGuard.semanticStateSummary().revision
        genGuard.advanceSemanticOutputGeneration()
        XCTAssertGreaterThan(genGuard.semanticStateSummary().revision, revBefore)

        // New shell overwrites old finished row 2, sends orphan D, and starts a new block with A.
        let newShellEvents = feedAll(
            "\u{1b}[3;1H\u{1b}[2Khacked\u{1b}[8;1Hbanner\r\n\u{1b}]133;D;0\u{07}"
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}fresh\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}",
            into: genGuard
        )
        let completions = newShellEvents.compactMap { event -> TerminalSemanticCommandFinished? in
            if case .semanticCommandFinished(let c) = event { return c }; return nil
        }
        XCTAssertEqual(completions, [TerminalSemanticCommandFinished(blockID: 3, command: "fresh", exitCode: 0)])

        let genSnap = genGuard.semanticSnapshot()
        XCTAssertEqual(genSnap.blocks.map(\.id), [1, 2, 3])
        XCTAssertEqual(genSnap.blocks[0].commandText, "done")
        XCTAssertEqual(genSnap.blocks[0].exitCode, 0)
        XCTAssertNotNil(genSnap.blocks[0].duration)
        XCTAssertThrowsError(try genGuard.extractCommandOutput(blockID: 1, revision: genSnap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .unavailable)
        }
        XCTAssertThrowsError(try genGuard.extractCommandOutput(blockID: 2, revision: genSnap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .unavailable)
        }
        XCTAssertEqual(try genGuard.extractCommandOutput(blockID: 3, revision: genSnap.revision, includeCommand: false), "ok")
    }

    func testAlternateScreenDuringRunningBlockAndUnlocatableEndpointReturnUnavailableWhileMissingCOrDReturnsNotFound() throws {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 20))
        // Block 1 finishes normally before vim runs.
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo hi\r\n\u{1b}]133;C\u{07}hi\r\n\u{1b}]133;D;0\u{07}", into: guardState)
        // Block 2 enters alternate screen while running, exits, and finishes.
        let vimEvents = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}vim\r\n\u{1b}]133;C\u{07}\u{1b}[?1049hVIM BUFFER\u{1b}[?1049l\u{1b}]133;D;0\u{07}",
            into: guardState
        )
        XCTAssertEqual(
            vimEvents.compactMap { if case .semanticCommandFinished(let c) = $0 { return c }; return nil },
            [TerminalSemanticCommandFinished(blockID: 2, command: "vim", exitCode: 0)]
        )
        let snap = guardState.semanticSnapshot()
        XCTAssertEqual(try guardState.extractCommandOutput(blockID: 1, revision: snap.revision, includeCommand: false), "hi")
        XCTAssertThrowsError(try guardState.extractCommandOutput(blockID: 2, revision: snap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .unavailable)
        }

        // Running block whose cursor jumps above C has unlocatable endpoint -> .unavailable.
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}up\r\n\u{1b}]133;C\u{07}mid\u{1b}[1;1H", into: guardState)
        let upSnap = guardState.semanticSnapshot()
        XCTAssertThrowsError(try guardState.extractCommandOutput(blockID: 3, revision: upSnap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .unavailable)
        }

        // Trimming C out of scrollback returns .notFound; clearing viewport D while C remains in scrollback also returns .notFound.
        let trimGuard = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 4, scrollback: 4))
        _ = feedAll("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}t\r\n\u{1b}]133;C\u{07}v1\r\nv2\r\nv3\r\nv4\r\n\u{1b}]133;D;0\u{07}", into: trimGuard)
        _ = feedAll("\u{1b}[2J", into: trimGuard)
        let erasedDSnap = trimGuard.semanticSnapshot()
        XCTAssertThrowsError(try trimGuard.extractCommandOutput(blockID: 1, revision: erasedDSnap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .notFound)
        }
        _ = feedAll((0..<8).map { "pad\($0)\r\n" }.joined(), into: trimGuard)
        let trimSnap = trimGuard.semanticSnapshot()
        XCTAssertThrowsError(try trimGuard.extractCommandOutput(blockID: 1, revision: trimSnap.revision, includeCommand: false)) {
            XCTAssertEqual($0 as? TerminalGuardSemanticReadError, .notFound)
        }
    }

    func testPromptToDWithoutExecutedUpdatesSnapshotWithoutDeliveringCompletion() {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 60, rows: 10, scrollback: 20))
        let events = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;D;0\u{07}\r\n"                                // A -> D (empty Enter)
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}echo^C\r\n\u{1b}]133;D;130\u{07}"    // A -> B -> D (Ctrl-C at prompt)
            + "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}real\r\n\u{1b}]133;C\u{07}ok\r\n\u{1b}]133;D;0\u{07}",
            into: guardState
        )

        let completions = events.compactMap { event -> TerminalSemanticCommandFinished? in
            if case .semanticCommandFinished(let c) = event { return c }
            return nil
        }
        XCTAssertEqual(completions, [
            TerminalSemanticCommandFinished(blockID: 3, command: "real", exitCode: 0)
        ])

        let snap = guardState.semanticSnapshot()
        XCTAssertEqual(snap.blocks.count, 3)
        XCTAssertEqual(snap.blocks[0].phase, .finished)
        XCTAssertEqual(snap.blocks[0].exitCode, 0)
        XCTAssertEqual(snap.blocks[1].phase, .finished)
        XCTAssertEqual(snap.blocks[1].exitCode, 130)
        XCTAssertEqual(snap.blocks[2].phase, .finished)
        XCTAssertEqual(snap.blocks[2].exitCode, 0)
    }

    func testExtractCommandOutputSoftWrapWideCharSignificantSpacesAndReusedLineRejection() throws {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 5, rows: 6, scrollback: 3))
        _ = feedAll(
            "\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}fmt\r\n\u{1b}]133;C\u{07}"
            + "abcd Z\r\n\r\nabcd中\r\n  hi\r\n"
            + "\u{1b}]133;D;0\u{07}",
            into: guardState
        )
        let snap = guardState.semanticSnapshot()
        XCTAssertEqual(snap.blocks.count, 1)
        let text = try guardState.extractCommandOutput(blockID: snap.blocks[0].id, revision: snap.revision, includeCommand: false)
        XCTAssertEqual(text, "abcd Z\n\nabcd中\n  hi")
        let withCmd = try guardState.extractCommandOutput(blockID: snap.blocks[0].id, revision: snap.revision, includeCommand: true)
        XCTAssertEqual(withCmd, "$ fmt\nabcd Z\n\nabcd中\n  hi")

        // Rotating scrollback trims/recycles block 1's lines -> old revision .stale, new revision .notFound.
        _ = feedAll((0..<12).map { "r\($0)\r\n" }.joined(), into: guardState)
        let rotated = guardState.semanticSnapshot()
        XCTAssertGreaterThan(rotated.revision, snap.revision)
        XCTAssertThrowsError(
            try guardState.extractCommandOutput(blockID: snap.blocks[0].id, revision: snap.revision, includeCommand: false)
        ) { error in
            XCTAssertEqual(error as? TerminalGuardSemanticReadError, .stale)
        }
        XCTAssertThrowsError(
            try guardState.extractCommandOutput(blockID: snap.blocks[0].id, revision: rotated.revision, includeCommand: false)
        ) { error in
            XCTAssertEqual(error as? TerminalGuardSemanticReadError, .notFound)
        }
    }

    func testConcurrentFeedRenderAndSemanticSummaryTSan() async {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 100))
        let renderSource = TerminalRenderSource(state: guardState)
        let parserQueue = DispatchQueue(label: "test.swiftterm.semantic.tsan")
        let stop = OSAllocatedUnfairLock(initialState: false)

        let reader = Task.detached {
            var frame = TerminalRenderFrame()
            while !stop.withLock({ $0 }) {
                _ = renderSource.copyFrame(into: &frame)
                _ = guardState.semanticStateSummary()
            }
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            parserQueue.async {
                for i in 0..<50 {
                    let bytes = Array("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}c\(i)\r\n\u{1b}]133;C\u{07}out\(i)\r\n\u{1b}]133;D;0\u{07}".utf8)
                    var slice = bytes[...]
                    while !slice.isEmpty {
                        let n = guardState.feed(slice)
                        _ = guardState.drainEvents()
                        slice = slice.dropFirst(n)
                    }
                    let snap = guardState.semanticSnapshot()
                    if let last = snap.blocks.last {
                        do {
                            let extracted = try guardState.extractCommandOutput(
                                blockID: last.id, revision: snap.revision, includeCommand: false
                            )
                            XCTAssertEqual(extracted, "out\(i)")
                        } catch {
                            XCTFail("Unexpected extractCommandOutput error: \(error)")
                        }
                    }
                }
                cont.resume()
            }
        }

        stop.withLock { $0 = true }
        await reader.value
    }
}
