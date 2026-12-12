import XCTest
@testable import SSHMonCore

final class TerminalPluginTests: XCTestCase {
    private var screen = FakeTerminalScreenReader()
    private var state = TerminalSessionState()

    // Exercise the protocol's optional-of-optional distinction without a parser or scheduler.
    @discardableResult
    private func send<P: TerminalSessionPlugin>(_ signal: TerminalSignal, to plugin: inout P) -> Bool {
        guard let result = plugin.handle(signal, screen: screen, now: .now) else { return false }
        state[keyPath: plugin.stateKey] = result
        return true
    }

    func testStandardPluginsHaveUniqueWritableFieldsAndFourHzBudget() {
        func key<P: TerminalSessionPlugin>(_ plugin: P) -> AnyKeyPath { plugin.stateKey }
        let plugins = TerminalSessionPlugins.standard
        XCTAssertEqual(plugins.count, 5)
        XCTAssertEqual(Set(plugins.map { key($0) }), [
            \TerminalSessionState.activity, \TerminalSessionState.title, \TerminalSessionState.workingDirectory,
            \TerminalSessionState.approvalHint, \TerminalSessionState.quotaHint
        ])
        for plugin in plugins { XCTAssertEqual(plugin.screenProbeInterval, .milliseconds(250)) }
    }

    func testApprovalRequiresAStableWidgetAndClearsWhenItDisappears() {
        var plugin = ApprovalHint()
        screen.visibleLines = ["Would you like to run the following command?", "› 1. Yes", "  2. No"]
        XCTAssertFalse(send(.outputBatch(byteCount: 60), to: &plugin))
        XCTAssertTrue(send(.probeTick, to: &plugin))
        XCTAssertEqual(state.approvalHint?.summary, "Would you like to run the following command?")
        XCTAssertFalse(send(.probeTick, to: &plugin))
        send(.synchronizedOutput(true), to: &plugin)
        screen.visibleLines = []
        XCTAssertFalse(send(.probeTick, to: &plugin))
        XCTAssertNotNil(state.approvalHint)
        send(.synchronizedOutput(false), to: &plugin)
        XCTAssertTrue(send(.probeTick, to: &plugin))
        XCTAssertNil(state.approvalHint)
        screen.visibleLines = ["Do you want to proceed?", "• Working (1s • esc to interrupt)"]
        XCTAssertFalse(send(.probeTick, to: &plugin))
        screen.visibleLines = ["Permission required"]
        XCTAssertTrue(send(.probeTick, to: &plugin))
        XCTAssertTrue(send(.link(.ended(exitCode: 0)), to: &plugin))
        XCTAssertNil(state.approvalHint)
        XCTAssertFalse(send(.probeTick, to: &plugin))
    }

    // WorkbenchV3RedesignTests.testRemainingPercentQuotaFormattingAndExhaustionRouting
    func testQuotaPrefilterAndStableScreenLifecycle() {
        var plugin = QuotaHint()
        XCTAssertFalse(QuotaHint.containsQuotaHint("ls -la /srv/app && echo ok"))
        let limit = "You've hit your limit · resets 4pm"
        XCTAssertTrue(QuotaHint.containsQuotaHint(limit))
        XCTAssertTrue(QuotaHint.containsQuotaHint("HTTP 429"))
        XCTAssertTrue(QuotaHint.containsQuotaHint("USAGE REMAINING"))
        screen.visibleLines = ["old quota", limit, "unrelated"]
        send(.synchronizedOutput(true), to: &plugin)
        XCTAssertFalse(send(.probeTick, to: &plugin))
        send(.synchronizedOutput(false), to: &plugin)
        XCTAssertTrue(send(.probeTick, to: &plugin))
        XCTAssertEqual(state.quotaHint?.text, limit)
        XCTAssertFalse(send(.probeTick, to: &plugin))
        XCTAssertTrue(send(.link(.shellReplaced), to: &plugin))
        XCTAssertNil(state.quotaHint)
        XCTAssertFalse(send(.probeTick, to: &plugin))
        send(.outputBatch(byteCount: 32), to: &plugin)
        XCTAssertTrue(send(.probeTick, to: &plugin))
        screen.visibleLines = ["normal prompt"]
        XCTAssertTrue(send(.probeTick, to: &plugin))
        XCTAssertNil(state.quotaHint)
        XCTAssertFalse(send(.probeTick, to: &plugin))
    }
}
