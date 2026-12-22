#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionFocusReportingTests: XCTestCase {
    private let size = TerminalSize(cols: 40, rows: 10)

    func testCoreFocusInputEncodesWhenDEC1004EnabledAndSkipsWhenDisabledWithoutInputFollow() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let appearance = makeIsolatedAppearance()
        appearance.scrollToBottomOnInput = true
        let transport = FakeTerminalPTYTransport()
        let followCount = OSAllocatedUnfairLock(initialState: 0)
        let callbacks = TerminalSessionPlatformCallbacks(
            inputFollowRequested: { followCount.withLock { $0 += 1 } }
        )
        let core = TerminalSessionCore(
            transport: transport,
            appearance: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: size,
            platformCallbacks: callbacks
        )
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(accessScope: .owner)))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: nil)))

        // Populate scrollback without enabling DEC 1004.
        let history = (1...25).map { "line-\($0)" }.joined(separator: "\r\n")
        let historyBytes = Data(history.utf8)
        await transport.inject(.output(makeOutputSegment(history, at: 0, shellGeneration: 1)))
        let loaded = await waitUntil(core) { $0.metrics.parsedOffset == UInt64(historyBytes.count) }
        XCTAssertTrue(loaded)

        // DEC 1004 off: focus events must not write anything.
        core.send(.focus(true))
        core.send(.focus(false))
        await core.waitUntilParserIdle()
        let beforeEnableWrites = await transport.acceptedWrites
        XCTAssertTrue(beforeEnableWrites.isEmpty, "Focus events must not be written when DEC 1004 is disabled")

        // Scroll up into history so we verify focus reporting never triggers input follow.
        core.scroll(.lines(-8))
        XCTAssertTrue(core.state.scroll.isUserScrolling)

        // Enable DEC 1004 (CSI ? 1004 h).
        let enableSeq = "\u{1b}[?1004h"
        let enableOffset = UInt64(historyBytes.count)
        await transport.inject(.output(makeOutputSegment(enableSeq, at: enableOffset, shellGeneration: 1)))
        let enabledOffset = enableOffset + UInt64(enableSeq.utf8.count)
        let enabledParsed = await waitUntil(core) { $0.metrics.parsedOffset == enabledOffset }
        XCTAssertTrue(enabledParsed)

        core.send(.focus(true))
        core.send(.focus(false))
        await core.waitUntilParserIdle()

        let afterEnableWrites = await transport.acceptedWrites
        XCTAssertEqual(afterEnableWrites, [
            Data("\u{1b}[I".utf8),
            Data("\u{1b}[O".utf8),
        ])
        XCTAssertEqual(followCount.withLock { $0 }, 0, "Focus events must not trigger input follow")
        XCTAssertTrue(core.state.scroll.isUserScrolling, "Focus events must not snap scrollback to bottom")

        // Disable DEC 1004 (CSI ? 1004 l): focus events stop writing.
        let disableSeq = "\u{1b}[?1004l"
        await transport.inject(.output(makeOutputSegment(disableSeq, at: enabledOffset, shellGeneration: 1)))
        let disabledOffset = enabledOffset + UInt64(disableSeq.utf8.count)
        let disabledParsed = await waitUntil(core) { $0.metrics.parsedOffset == disabledOffset }
        XCTAssertTrue(disabledParsed)

        core.send(.focus(true))
        core.send(.focus(false))
        await core.waitUntilParserIdle()
        let afterDisableWrites = await transport.acceptedWrites
        XCTAssertEqual(afterDisableWrites.count, 2, "Focus events must not be written after DEC 1004 is disabled")

        // Re-enable DEC 1004, then resetTerminalModes(): focus reporting clears and writes nothing.
        await transport.inject(.output(makeOutputSegment(enableSeq, at: disabledOffset, shellGeneration: 1)))
        let reEnabledOffset = disabledOffset + UInt64(enableSeq.utf8.count)
        let reEnabledParsed = await waitUntil(core) { $0.metrics.parsedOffset == reEnabledOffset }
        XCTAssertTrue(reEnabledParsed)

        core.resetTerminalModes()
        core.send(.focus(true))
        await core.waitUntilParserIdle()
        let afterResetWrites = await transport.acceptedWrites
        XCTAssertEqual(afterResetWrites.count, 2, "resetTerminalModes must disable DEC 1004 focus reporting")

        // Observer sending focus when DEC 1004 is disabled must not emit a spurious denied notice.
        await transport.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac")))
        let becameObserver = await waitUntil(core) { !$0.state.canWrite }
        XCTAssertTrue(becameObserver)
        core.clearInputNotice()
        core.send(.focus(true))
        await core.waitUntilParserIdle()
        XCTAssertNil(core.state.inputNotice, "Disabled focus report must not emit denied notice for observer")

        await transport.finishStream()
    }
}
#endif
