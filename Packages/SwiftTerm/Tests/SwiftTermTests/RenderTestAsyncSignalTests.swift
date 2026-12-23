import Dispatch
import XCTest
import os

final class RenderTestAsyncSignalTests: XCTestCase {
    func testImmediateAndConcurrentSignals() async {
        let signal = RenderTestAsyncSignal()
        for iteration in 0..<10_000 {
            let immediate = await signal.wait(timeout: 1) { true }
            XCTAssertTrue(immediate)

            // Model readiness changing between the fast check and registration.
            let ready = OSAllocatedUnfairLock(initialState: false)
            let becameReady = await signal.wait(timeout: 1) {
                ready.withLock { value in
                    defer { value = true }
                    return value
                }
            }
            XCTAssertTrue(becameReady)

            let completed = OSAllocatedUnfairLock(initialState: false)
            DispatchQueue.global().async {
                completed.withLock { $0 = true }
                signal.signal()
            }
            let signalled = await signal.wait(timeout: 1) { completed.withLock { $0 } }
            guard signalled else { return XCTFail("Signal timed out at iteration \(iteration)") }
        }
    }
}
