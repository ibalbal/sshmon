#if os(iOS)
import QuartzCore
import UIKit
import XCTest
@testable import SwiftTerm

@MainActor
private final class DisplayFrames: NSObject {
    let ticks = AsyncStream<TerminalDisplayCadenceTick>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var index: UInt64 = 0

    @objc func frame(_ link: CADisplayLink) {
        index &+= 1
        ticks.continuation.yield(.init(timestamp: link.timestamp, targetTimestamp: link.targetTimestamp,
                                      duration: link.duration, tickIndex: index))
    }
}

extension MobileTerminalMetalHostTests {
    // Sample presentation on the display clock. The watchdog still fires on
    // a suspended display, where a CADisplayLink alone cannot make progress.
    func waitForDisplayFrame(driving thread: TerminalWindowRenderThread? = nil,
                             file: StaticString = #filePath, line: UInt = #line,
                             _ ready: @MainActor () -> Bool) async -> Bool {
        if ready() { return true }
        let frames = DisplayFrames()
        let link = CADisplayLink(target: frames, selector: #selector(DisplayFrames.frame(_:)))
        link.add(to: .main, forMode: .common)
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(90)) } catch is CancellationError { return }
            frames.ticks.continuation.finish()
        }
        defer { watchdog.cancel(); link.invalidate(); frames.ticks.continuation.finish() }
        var last: UInt64 = 0
        for await tick in frames.ticks.stream {
            last = tick.tickIndex
            if let thread { _ = thread.deliverCadenceTickSync(tick) }
            if ready() { return true }
        }
        XCTFail("Display condition timed out at tick \(last), attached panes \(String(describing: thread?.attachedPaneCount))",
                file: file, line: line)
        return false
    }
}
#endif
