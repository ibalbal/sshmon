#if DEBUG
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalScrollPublicationTests: XCTestCase {
    @MainActor private final class Stream {
        let appearance = makeIsolatedAppearance(scrollbackLines: 1000)
        let clock = ManualTerminalSessionScheduler()
        let core: TerminalSessionCore
        let transport: FakeTerminalPTYTransport
        let demand = DemandLatch()
        var offset: UInt64 = 0
        var demands = 3

        init() {
            let transport = FakeTerminalPTYTransport(onDemand: { [demand] in demand.signal() })
            self.transport = transport
            core = TerminalSessionCore(
                transport: transport, appearance: appearance, checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon),
                initialSize: .init(cols: 40, rows: 3), scheduler: clock
            )
        }

        func start(lines: Int = 10) async {
            core.start()
            await transport.inject(.attached(makeTestAttachedInfo()))
            await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive")))
            await output((1...lines).map { "row-\($0)\r\n" }.joined())
            core.scroll(.lines(-4))
        }

        func output(_ text: String) async {
            await transport.inject(.output(makeOutputSegment(text, at: offset)))
            offset += UInt64(text.utf8.count)
            demands += 1
            await demand.wait(count: demands)
            await core.waitUntilParserIdle()
        }
    }

    func testKittyReportAllLockKeysLeaveHistoryInPlace() async {
        for key in [TerminalFunctionalKey.capsLock, .numLock, .scrollLock] {
            let s = Stream()
            await s.start()
            await s.output("\u{1b}[>8u")
            let reading = s.core.state.scroll
            XCTAssertTrue(reading.isUserScrolling)
            s.core.send(.key(.init(key: .functional(key))))
            await s.core.waitUntilParserIdle()
            let writes = await s.transport.acceptedWrites
            XCTAssertEqual(writes.count, 1, "\(key) must still reach Kitty")
            XCTAssertEqual(s.core.state.scroll, reading, "\(key)")
            await s.core.detach()
        }
    }

    func testKittyReleaseDoesNotFollowButPressAndRepeatDo() async {
        let s = Stream()
        await s.start()
        await s.output("\u{1b}[>11u")
        for type in [TerminalKeyEventType.press, .repeatPress, .release] {
            if !s.core.state.scroll.isUserScrolling { s.core.scroll(.lines(-4)) }
            let reading = s.core.state.scroll
            XCTAssertTrue(reading.isUserScrolling)
            s.core.send(.key(.init(key: .unicode(97), eventType: type, text: "a")))
            await s.core.waitUntilParserIdle()
            if type == .release {
                XCTAssertEqual(s.core.state.scroll, reading)
            } else {
                XCTAssertFalse(s.core.state.scroll.isUserScrolling)
            }
        }
        let writes = await s.transport.acceptedWrites
        XCTAssertEqual(writes.count, 3)
        await s.core.detach()
    }

    func testLeadingAndTrailingCountNeverDelayPositionOrResurrectHint() async {
        let s = Stream()
        await s.start()
        let top = s.core.state.scroll.topLine
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 0)
        await s.output("a\r\n")
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 1)
        for _ in 0..<4 {
            await s.clock.advance(by: .milliseconds(50))
            await s.output("b\r\n")
        }
        XCTAssertEqual(s.core.state.scroll.topLine, top)
        XCTAssertEqual(s.core.state.scroll.bottomLine, top + 9)
        s.core.scroll(.lines(-1))
        XCTAssertEqual(s.core.state.scroll.topLine, top - 1)
        await s.clock.advance(by: .milliseconds(49))
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 1)
        await s.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 5)
        await s.output("c\r\n")
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 5)
        s.core.scroll(.lines(100))
        XCTAssertFalse(s.core.state.scroll.isUserScrolling)
        await s.clock.advance(by: .seconds(1))
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 0)
        await s.core.detach()
    }

    func testContinuousOutputPublishesFourCountsPerSecond() async {
        let s = Stream()
        await s.start()
        var counts: [Int] = []
        for _ in 0..<20 {
            await s.output("line\r\n")
            let displayed = s.core.state.scroll.unseenLinesBelow
            if counts.last != displayed { counts.append(displayed) }
            await s.clock.advance(by: .milliseconds(50))
        }
        XCTAssertEqual(counts, [1, 5, 10, 15])
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 20)
        await s.core.detach()
    }

    func testFullBufferTranslationAlternateAndFinallyTrimmedAnchor() async {
        let s = Stream()
        await s.start(lines: 1010)
        let start = s.core.state.scroll
        XCTAssertTrue(start.isUserScrolling)
        await s.output("a\r\nb\r\n")
        let before = s.core.state.scroll
        XCTAssertEqual(before.topLine, start.topLine - 2)
        XCTAssertEqual(before.bottomLine, start.bottomLine)
        await s.output("\u{1b}[?1049hvim\r\n")
        XCTAssertFalse(s.core.state.scroll.isUserScrolling)
        XCTAssertEqual(s.core.state.scroll.unseenLinesBelow, 0)
        await s.output("\u{1b}[?1049l")
        XCTAssertEqual(s.core.state.scroll, before)
        await s.output(String(repeating: "x\r\n", count: 1010))
        XCTAssertEqual(s.core.state.scroll.topLine, 0)
        XCTAssertTrue(s.core.state.scroll.isUserScrolling)
        await s.core.detach()
    }

    func testOnlyAdmittedTypingAndPasteFollowLivePreference() async {
        let s = Stream()
        await s.start()
        let reading = s.core.state.scroll
        s.core.send(.key(.init(key: .functional(.leftShift))))
        s.core.select(.range(.init(startRow: 1, startCol: 0, endRow: 1, endCol: 3)))
        let copied = await s.core.selectedText()
        XCTAssertEqual(copied, "row")
        XCTAssertEqual(s.core.state.scroll, reading)
        s.core.select(.clear)
        await s.core.waitUntilParserIdle()
        XCTAssertEqual(s.core.state.scroll, reading)
        XCTAssertTrue(s.appearance.scrollToBottomOnInput)
        s.core.send(.text("A"))
        await s.core.waitUntilParserIdle()
        XCTAssertFalse(s.core.state.scroll.isUserScrolling)
        s.core.scroll(.lines(-4))
        s.appearance.scrollToBottomOnInput = false
        XCTAssertFalse(TerminalAppearanceStore(defaults: s.appearance.defaults).scrollToBottomOnInput)
        s.core.send(.text("B"))
        s.core.paste("C")
        await s.core.waitUntilParserIdle()
        XCTAssertEqual(s.core.state.scroll, reading)
        s.appearance.scrollToBottomOnInput = true
        s.core.paste("D")
        await s.core.waitUntilParserIdle()
        XCTAssertFalse(s.core.state.scroll.isUserScrolling)
        let writes = await s.transport.acceptedWrites
        XCTAssertEqual(String(decoding: writes.joined(), as: UTF8.self), "ABCD")
        await s.core.detach()
    }
}
#endif
