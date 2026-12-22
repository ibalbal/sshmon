import XCTest
@testable import SwiftTerm

final class TerminalProgressReportEventTests: XCTestCase {
    private func assertSendableEquatable<T: Sendable & Equatable>(_ value: T) {
        XCTAssertEqual(value, value)
    }

    private func parseEvents(_ bytes: [UInt8], maxSlice: Int = 0) -> [TerminalParseEvent] {
        let guardState = TerminalStateGuard(options: .init(cols: 80, rows: 24, scrollback: 50))
        var events: [TerminalParseEvent] = []
        if maxSlice == 0 {
            guardState.withLock { $0.feed(byteArray: bytes) }
            events = guardState.drainEvents()
        } else {
            var seed: UInt64 = 0x5EED_94
            var remaining = bytes[...]
            while !remaining.isEmpty {
                seed = seed &* 6364136223846793005 &+ 1
                let sliceSize = 1 + Int((seed >> 32) % UInt64(maxSlice))
                let consumed = guardState.feed(remaining, budget: .init(bytes: sliceSize))
                XCTAssertGreaterThan(consumed, 0)
                events += guardState.drainEvents()
                remaining = remaining.dropFirst(consumed)
            }
        }
        XCTAssertTrue(guardState.drainEvents().isEmpty)
        return events
    }

    private func parseEvents(_ text: String, maxSlice: Int = 0) -> [TerminalParseEvent] {
        parseEvents(Array(text.utf8), maxSlice: maxSlice)
    }

    func testProgressReportTypesConformToSendableAndEquatable() {
        let allStates: [Terminal.ProgressReportState] = [.remove, .set, .error, .indeterminate, .pause]
        XCTAssertEqual(allStates.map(\.rawValue), [0, 1, 2, 3, 4])
        for state in allStates {
            assertSendableEquatable(state)
            let report = Terminal.ProgressReport(state: state, progress: state == .remove ? nil : 42)
            assertSendableEquatable(report)
            assertSendableEquatable(TerminalParseEvent.progress(report))
        }
        XCTAssertNotEqual(
            Terminal.ProgressReport(state: .set, progress: 10),
            Terminal.ProgressReport(state: .set, progress: 20)
        )
        XCTAssertNotEqual(
            Terminal.ProgressReport(state: .set, progress: 10),
            Terminal.ProgressReport(state: .pause, progress: 10)
        )
    }

    func testAllFiveStatesRoundTripWithBELAndSTTerminators() {
        let belInput =
            "\u{1b}]9;4;1;42\u{07}"
            + "\u{1b}]9;4;3\u{07}"
            + "\u{1b}]9;4;3;60\u{07}"
            + "\u{1b}]9;4;4\u{07}"
            + "\u{1b}]9;4;4;33\u{07}"
            + "\u{1b}]9;4;2\u{07}"
            + "\u{1b}]9;4;2;75\u{07}"
            + "\u{1b}]9;4;0\u{07}"
            + "\u{1b}]9;4;0;88\u{07}"

        let expected: [TerminalParseEvent] = [
            .progress(.init(state: .set, progress: 42)),
            .progress(.init(state: .indeterminate, progress: nil)),
            .progress(.init(state: .indeterminate, progress: 60)),
            .progress(.init(state: .pause, progress: nil)),
            .progress(.init(state: .pause, progress: 33)),
            .progress(.init(state: .error, progress: nil)),
            .progress(.init(state: .error, progress: 75)),
            .progress(.init(state: .remove, progress: nil)),
            .progress(.init(state: .remove, progress: nil))
        ]
        XCTAssertEqual(parseEvents(belInput), expected)

        let stInput =
            "\u{1b}]9;4;1;42\u{1b}\\"
            + "\u{1b}]9;4;3\u{1b}\\"
            + "\u{1b}]9;4;4;33\u{1b}\\"
            + "\u{1b}]9;4;2;75\u{1b}\\"
            + "\u{1b}]9;4;0\u{1b}\\"
        XCTAssertEqual(parseEvents(stInput), [
            .progress(.init(state: .set, progress: 42)),
            .progress(.init(state: .indeterminate, progress: nil)),
            .progress(.init(state: .pause, progress: 33)),
            .progress(.init(state: .error, progress: 75)),
            .progress(.init(state: .remove, progress: nil))
        ])

        let c1Bytes = Array("\u{1b}]9;4;1;99".utf8) + [0x9c]
        XCTAssertEqual(parseEvents(c1Bytes), [.progress(.init(state: .set, progress: 99))])
    }

    func testDefaultsPercentClampingAndInvalidInputs() {
        let validBoundaryInput =
            "\u{1b}]9;4;1\u{07}"          // default 0 for .set
            + "\u{1b}]9;4;1;\u{07}"       // empty percent -> default 0 for .set
            + "\u{1b}]9;4;1;0\u{07}"      // lower bound
            + "\u{1b}]9;4;1;100\u{07}"    // upper bound
            + "\u{1b}]9;4;1;-1\u{07}"     // clamped to 0
            + "\u{1b}]9;4;1;-999\u{07}"   // clamped to 0
            + "\u{1b}]9;4;1;101\u{07}"    // clamped to 100
            + "\u{1b}]9;4;1;9999\u{07}"   // clamped to 100
            + "\u{1b}]9;4;2;250\u{07}"    // clamped to 100 on .error
            + "\u{1b}]9;4;4;-42\u{07}"    // clamped to 0 on .pause

        XCTAssertEqual(parseEvents(validBoundaryInput), [
            .progress(.init(state: .set, progress: 0)),
            .progress(.init(state: .set, progress: 0)),
            .progress(.init(state: .set, progress: 0)),
            .progress(.init(state: .set, progress: 100)),
            .progress(.init(state: .set, progress: 0)),
            .progress(.init(state: .set, progress: 0)),
            .progress(.init(state: .set, progress: 100)),
            .progress(.init(state: .set, progress: 100)),
            .progress(.init(state: .error, progress: 100)),
            .progress(.init(state: .pause, progress: 0))
        ])

        let invalidPayloads: [String] = [
            "4",          // missing state
            "4;",         // empty state
            "4;5",        // out-of-range state
            "4;9;50",     // out-of-range state with percent
            "4;10;50",    // multi-digit state
            "4;x;50",     // non-numeric state
            "4;1;abc",    // non-numeric percent
            "4;1;50%",    // trailing garbage in percent
            "4;0;nan",    // invalid percent on remove
            "hello"       // regular OSC 9 notification
        ]
        for payload in invalidPayloads {
            let events = parseEvents("\u{1b}]9;\(payload)\u{07}")
            XCTAssertFalse(
                events.contains { if case .progress = $0 { return true }; return false },
                "Invalid OSC 9 payload '\(payload)' must not emit .progress"
            )
            XCTAssertEqual(
                events,
                [.notification(title: "", body: payload)],
                "Invalid OSC 9 payload '\(payload)' should preserve existing OSC 9 notification fallback"
            )
        }

        // Non-ASCII byte inside OSC 9;4 must fail ASCII progress parsing and never emit .progress.
        let nonASCII = Array("\u{1b}]9;4;1;".utf8) + [0xFF, 0x07]
        let nonASCIIEvents = parseEvents(nonASCII)
        XCTAssertFalse(nonASCIIEvents.contains { if case .progress = $0 { return true }; return false })
    }

    func testChunkedSplitAtEveryByteCutAndSeededSlices() {
        let sequence = "\u{1b}]9;4;1;73\u{07}\u{1b}]9;4;3\u{1b}\\\u{1b}]9;4;0\u{07}"
        let bytes = Array(sequence.utf8)
        let expected: [TerminalParseEvent] = [
            .progress(.init(state: .set, progress: 73)),
            .progress(.init(state: .indeterminate, progress: nil)),
            .progress(.init(state: .remove, progress: nil))
        ]

        for cut in 0...bytes.count {
            let guardState = TerminalStateGuard()
            if cut > 0 {
                XCTAssertEqual(guardState.feed(bytes.prefix(cut)), cut)
            }
            let firstHalf = guardState.drainEvents()
            if cut < bytes.count {
                XCTAssertEqual(guardState.feed(bytes.dropFirst(cut)), bytes.count - cut)
            }
            let combined = firstHalf + guardState.drainEvents()
            XCTAssertEqual(combined, expected, "Mismatch at split cut \(cut)")
        }

        for maxSlice in [1, 2, 5, 13] {
            XCTAssertEqual(parseEvents(bytes, maxSlice: maxSlice), expected, "Mismatch at maxSlice \(maxSlice)")
        }
    }

    func testOrderedCombinationWithTitleOSC133AndDEC2026() {
        let input =
            "\u{1b}]2;Build\u{07}"
            + "\u{1b}]133;A\u{07}$ "
            + "\u{1b}]133;B\u{07}cargo build"
            + "\u{1b}]133;C\u{07}\r\n"
            + "\u{1b}[?2026h"
            + "\u{1b}]9;4;1;25\u{07}"
            + "\u{1b}]9;4;3\u{07}"
            + "\u{1b}]2;Compiling\u{07}"
            + "\u{1b}]9;4;4;60\u{07}"
            + "\u{1b}[?2026l"
            + "\u{1b}]9;4;2;60\u{07}"
            + "\u{1b}]9;4;0\u{07}"
            + "\u{1b}]133;D;0\u{07}"

        let expected: [TerminalParseEvent] = [
            .title("Build"),
            .semanticMark(.promptStart),
            .semanticMark(.commandStart),
            .semanticMark(.commandExecuted),
            .synchronizedOutput(true),
            .progress(.init(state: .set, progress: 25)),
            .progress(.init(state: .indeterminate, progress: nil)),
            .title("Compiling"),
            .progress(.init(state: .pause, progress: 60)),
            .synchronizedOutput(false),
            .progress(.init(state: .error, progress: 60)),
            .progress(.init(state: .remove, progress: nil)),
            .semanticMark(.commandFinished(exitCode: 0)),
            .semanticCommandFinished(.init(blockID: 1, command: "cargo build", exitCode: 0))
        ]

        XCTAssertEqual(parseEvents(input, maxSlice: 0), expected)
        for maxSlice in [1, 3, 11] {
            XCTAssertEqual(parseEvents(input, maxSlice: maxSlice), expected, "Ordering mismatch for maxSlice \(maxSlice)")
        }
    }

    func testResetParserStateDiscardsPartialProgressSequence() {
        let guardState = TerminalStateGuard()
        let partial = Array("\u{1b}]9;4;1;".utf8)
        XCTAssertEqual(guardState.feed(partial[...]), partial.count)
        XCTAssertTrue(guardState.drainEvents().isEmpty)

        guardState.resetParserState()
        let remainder = Array("50\u{07}".utf8)
        XCTAssertEqual(guardState.feed(remainder[...]), remainder.count)
        // Parser returned to ground state: BEL rings .bell and does NOT complete the discarded OSC 9;4.
        XCTAssertEqual(guardState.drainEvents(), [.bell])

        let fresh = Array("\u{1b}]9;4;1;42\u{07}".utf8)
        XCTAssertEqual(guardState.feed(fresh[...]), fresh.count)
        XCTAssertEqual(guardState.drainEvents(), [.progress(.init(state: .set, progress: 42))])
    }

    func testCrossConcurrencyBoundarySendableDelivery() async {
        let guardState = TerminalStateGuard()
        let drained: [TerminalParseEvent] = await Task.detached {
            let payload = Array("\u{1b}]9;4;1;55\u{07}\u{1b}]9;4;0\u{07}".utf8)
            var remaining = payload[...]
            var collected: [TerminalParseEvent] = []
            while !remaining.isEmpty {
                let consumed = guardState.feed(remaining, budget: .init(bytes: 4))
                collected += guardState.drainEvents()
                remaining = remaining.dropFirst(consumed)
            }
            return collected
        }.value

        XCTAssertEqual(drained, [
            .progress(.init(state: .set, progress: 55)),
            .progress(.init(state: .remove, progress: nil))
        ])
    }
}
