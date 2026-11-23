import XCTest
@testable import SSHMonCore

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

    func testInfiniteExponentialBackoffCapsAt60SecondsWithJitterAndManualStopPreventsWakeReconnect() {
        var deterministic = ReconnectPolicy(v2Enabled: true, jitterProvider: { _ in 1.0 })
        deterministic.startManually()
        let firstTen = (0..<10).compactMap { _ in deterministic.nextDelay(for: .connectionFailed) }
        XCTAssertEqual(firstTen, [1, 2, 4, 8, 16, 32, 60, 60, 60, 60])
        XCTAssertTrue(deterministic.desired)

        // Verify ±20% jitter stays within [0.8 * base, 1.2 * base] across 25 retries
        var jittered = ReconnectPolicy(v2Enabled: true)
        jittered.startManually()
        for step in 0..<25 {
            let expectedBase = min(60.0, pow(2.0, Double(min(step, 6))))
            guard let delay = jittered.nextDelay(for: .timedOut) else {
                return XCTFail("Expected infinite retry at step \(step)")
            }
            XCTAssertGreaterThanOrEqual(delay, expectedBase * 0.8 - 1e-9)
            XCTAssertLessThanOrEqual(delay, expectedBase * 1.2 + 1e-9)
        }

        // Suspend pauses retries; resumeAfterNetworkOrWake delays 1–2s and resets backoff
        jittered.suspend()
        XCTAssertNil(jittered.nextDelay(for: .connectionFailed))
        let wakeDelay = jittered.resumeAfterNetworkOrWake()
        XCTAssertNotNil(wakeDelay)
        XCTAssertGreaterThanOrEqual(wakeDelay ?? 0, 1.0)
        XCTAssertLessThanOrEqual(wakeDelay ?? 99, 2.0)
        XCTAssertEqual(jittered.attempts, 0)

        // Manual stop never auto-resumes on wake
        jittered.stopManually()
        XCTAssertNil(jittered.resumeAfterNetworkOrWake())
        XCTAssertFalse(jittered.desired)
        XCTAssertNil(jittered.nextDelay(for: .connectionFailed))
    }

    func testLegacyV1SwitchPreservesFiveAttemptBound() {
        var legacy = ReconnectPolicy(v2Enabled: false, jitterProvider: { _ in 1.0 })
        legacy.startManually()
        XCTAssertEqual((0..<5).compactMap { _ in legacy.nextDelay(for: .connectionFailed) }, [1, 2, 4, 8, 16])
        XCTAssertNil(legacy.nextDelay(for: .timedOut))
        XCTAssertFalse(legacy.desired)
    }

    func testAuthenticationHostIdentityAndInvalidConfigurationFailuresNeverRetry() {
        let terminalErrors: [SSHError] = [
            .authenticationFailed,
            .authenticationRequired,
            .hostKeyChanged,
            .hostTrustFailed,
            .invalidConfiguration("bad host"),
            .cancelled,
            .invalidMetrics
        ]
        for error in terminalErrors {
            var policy = ReconnectPolicy(v2Enabled: true, jitterProvider: { _ in 1.0 })
            policy.startManually()
            XCTAssertNil(policy.nextDelay(for: error), "Error \(error) must not retry")
            XCTAssertFalse(policy.desired)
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
        var policy = ReconnectPolicy(v2Enabled: true, jitterProvider: { _ in 1.0 }); policy.startManually()
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 1)
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 2)
        policy.stableConnection()
        XCTAssertEqual(policy.nextDelay(for: .timedOut), 1)
        policy.stopManually(); policy.stableConnection(); policy.resume()
        XCTAssertNil(policy.nextDelay(for: .timedOut))
    }
}
