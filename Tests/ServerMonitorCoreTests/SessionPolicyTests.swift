import XCTest
@testable import ServerMonitorCore

final class SessionPolicyTests: XCTestCase {
    func testHostCancellationPreservesOtherHostsFIFOAndRejectsLateCompletion() {
        let a = UUID(), b = UUID(), a1 = UUID(), b1 = UUID(), a2 = UUID(), b2 = UUID()
        var queue = AuthenticationQueuePolicy()
        queue.enqueue(id: a1, hostID: a); queue.enqueue(id: b1, hostID: b)
        queue.enqueue(id: a2, hostID: a); queue.enqueue(id: b2, hostID: b)
        XCTAssertEqual(queue.cancel(hostID: a), [a1, a2])
        XCTAssertEqual(queue.active?.id, b1)
        XCTAssertNil(queue.remove(id: a1))
        queue.remove(id: b1)
        XCTAssertEqual(queue.active?.id, b2)
    }
    func testTransportRetryBudgetIsBoundedAndManualStopPreventsWakeReconnect() {
        var policy = ReconnectPolicy(); policy.startManually()
        XCTAssertEqual((0..<5).compactMap { _ in policy.nextDelay(for: .connectionFailed) }, [1, 2, 4, 8, 16])
        XCTAssertNil(policy.nextDelay(for: .timedOut))
        policy.startManually(); policy.suspend()
        XCTAssertNil(policy.nextDelay(for: .connectionFailed))
        policy.stopManually(); policy.resume()
        XCTAssertFalse(policy.desired)
        XCTAssertNil(policy.nextDelay(for: .connectionFailed))
    }
    func testAuthenticationAndHostIdentityFailuresNeverRetry() {
        for error in [SSHError.authenticationFailed, .hostKeyChanged, .hostTrustFailed, .cancelled, .invalidMetrics] {
            var policy = ReconnectPolicy(); policy.startManually()
            XCTAssertNil(policy.nextDelay(for: error)); XCTAssertFalse(policy.desired)
        }
    }
    func testLegacyLayoutPreservesPreferencesAndAddsNewModulesOnce() throws {
        let data = Data(#"{"compact":true,"width":300,"opacity":0.8}"#.utf8)
        let preferences = try JSONDecoder().decode(PanelPreferences.self, from: data)
        XCTAssertTrue(preferences.compact); XCTAssertEqual(preferences.width, 300)
        XCTAssertEqual(Set(preferences.moduleOrder), Set(PanelModule.allCases))
        XCTAssertEqual(preferences.moduleOrder.count, PanelModule.allCases.count)
        XCTAssertEqual(preferences.appearance, .dark)
    }

    func testLayoutSanitizesDuplicateModulesAndPersistsTheme() throws {
        let data = Data(#"{"appearance":"light","width":900,"opacity":0.1,"moduleOrder":["network","cpu","network"],"hiddenModules":["memory"]}"#.utf8)
        let preferences = try JSONDecoder().decode(PanelPreferences.self, from: data)
        XCTAssertEqual(preferences.appearance, .light)
        XCTAssertEqual(preferences.width, 440)
        XCTAssertEqual(preferences.opacity, 0.75)
        XCTAssertEqual(Array(preferences.moduleOrder.prefix(2)), [.network, .cpu])
        XCTAssertEqual(preferences.moduleOrder.count, PanelModule.allCases.count)
        XCTAssertEqual(preferences.hiddenModules, [.memory])
        XCTAssertEqual(try JSONDecoder().decode(PanelPreferences.self, from: JSONEncoder().encode(preferences)), preferences)
    }

    func testCancellingQueuedHostKeepsActivePromptAndFIFO() {
        let a = UUID(), b = UUID(), a1 = UUID(), b1 = UUID(), a2 = UUID()
        var queue = AuthenticationQueuePolicy()
        XCTAssertTrue(queue.enqueue(id: a1, hostID: a))
        XCTAssertFalse(queue.enqueue(id: a1, hostID: a))
        queue.enqueue(id: b1, hostID: b); queue.enqueue(id: a2, hostID: a)
        XCTAssertEqual(queue.cancel(hostID: b), [b1])
        XCTAssertEqual(queue.active?.id, a1)
        queue.remove(id: a1)
        XCTAssertEqual(queue.active?.id, a2)
    }

    func testStableConnectionRestartsRetryBudgetWithoutResumingManualStop() {
        var policy = ReconnectPolicy(); policy.startManually()
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 1)
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 2)
        policy.stableConnection()
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 1)
        policy.stopManually(); policy.stableConnection(); policy.resume()
        XCTAssertNil(policy.nextDelay(for: .timedOut))
    }
}
