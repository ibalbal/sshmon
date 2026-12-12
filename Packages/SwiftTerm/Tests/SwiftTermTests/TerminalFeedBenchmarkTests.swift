import XCTest
@testable import SwiftTerm

/// AIRTTY_P203_BENCH=1 swift test -c release --filter TerminalFeedBenchmarkTests
final class TerminalFeedBenchmarkTests: XCTestCase {
    /// Only the display queue touches frame and samples. Read samples via
    /// queue.sync after cancelling the display source to include any last tick.
    private final class Display: @unchecked Sendable {
        let source: TerminalRenderSource
        var frame = TerminalRenderFrame()
        var samples: [UInt64] = []
        var locked: [UInt64] = []

        init(_ state: TerminalStateGuard) { source = TerminalRenderSource(state: state) }

        func tick() {
            let start = DispatchTime.now().uptimeNanoseconds
            var acquired = start
            _ = source.copyFrame(into: &frame) { acquired = DispatchTime.now().uptimeNanoseconds }
            let end = DispatchTime.now().uptimeNanoseconds
            samples.append(end - start)
            locked.append(end - acquired)
        }
    }

    func testFiftyMiBWith120HzDisplay() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["AIRTTY_P203_BENCH"] == "1", "Opt-in release benchmark")
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let log = root.appendingPathComponent("docs/refactor/phase-1-evidence/p1-06-test-all.log")
        let url = env["AIRTTY_P203_LOG"].map { URL(fileURLWithPath: $0) } ?? log
        let corpus = try Data(contentsOf: url)
        guard !corpus.isEmpty else { return XCTFail("Empty log") }
        let total = 50 * 1024 * 1024
        var input: [UInt8] = []
        input.reserveCapacity(total)
        while input.count < total { input.append(contentsOf: corpus.prefix(total - input.count)) }

        let state = TerminalStateGuard(options: .init(cols: 120, rows: 40, convertEol: true, scrollback: 100_000))
        let display = Display(state)
        let queue = DispatchQueue(label: "SwiftTerm.benchmark.display", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 120))
        timer.setEventHandler { display.tick() }
        var holds: [UInt64] = []
        let budget = TerminalParseBudget()
        var offset = 0
        let start = DispatchTime.now().uptimeNanoseconds
        timer.activate()
        defer { timer.cancel() }
        while offset < total {
            let (n, hold) = state.withLock { terminal in
                let entry = DispatchTime.now().uptimeNanoseconds
                let consumed = terminal.feed(input[offset...], budget: budget)
                return (consumed, DispatchTime.now().uptimeNanoseconds - entry)
            }
            guard n > 0 else { return XCTFail("No progress") }
            offset += n
            holds.append(hold)
            _ = state.drainEvents()
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        timer.cancel()
        let (copies, locked) = queue.sync { (display.samples.sorted(), display.locked.sorted()) }
        XCTAssertEqual(offset, total)
        guard !copies.isEmpty else { return XCTFail("No display ticks") }
        holds.sort()
        func p99(_ values: [UInt64]) -> Double {
            Double(values[(99 * values.count - 1) / 100]) / 1e6
        }
        print("P2-03 log=\(url.lastPathComponent) corpusBytes=\(corpus.count) bytes=\(offset) cols=120 rows=40 history=100000")
        print("P2-03 elapsed_s=\(seconds) throughput_MiB_s=\(50 / seconds) slices=\(holds.count)")
        print("P2-03 hold_max_ms=\(Double(holds.last!) / 1e6) hold_p99_ms=\(p99(holds)) holds_over_2ms=\(holds.filter { $0 > 2_000_000 }.count)")
        print("P2-03 copy_locked_p99_ms=\(p99(locked)) copy_locked_max_ms=\(Double(locked.last!) / 1e6)")
        print("P2-03 ticks=\(copies.count) copy_including_wait_p99_ms=\(p99(copies))")
    }
}
