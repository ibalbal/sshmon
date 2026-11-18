import Foundation
import XCTest
@testable import ServerMonitorShared

final class SharedTests: XCTestCase {
    private let host = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    func testHistoryMissingValuesAndNonFiniteAreNotZero() throws {
        let sample = BasicHistorySample(hostID: host, sampledAt: base, cpuPercent: .nan,
                                        receiveBytesPerSecond: -.infinity, temperatureCelsius: 9_999)
        XCTAssertNil(sample.cpuPercent); XCTAssertNil(sample.memoryPercent)
        XCTAssertNil(sample.receiveBytesPerSecond); XCTAssertNil(sample.temperatureCelsius)
        let data = try JSONEncoder().encode(sample)
        XCTAssertEqual(try JSONDecoder().decode(BasicHistorySample.self, from: data), sample)
    }

    func testSnapshotIsBoundedAndContainsOnlyDisplayData() throws {
        let points = (0..<500).map { SnapshotPoint(sampledAt: base.addingTimeInterval(Double($0)), value: Double($0 % 100)) }
        let snapshot = HostSnapshot(hostID: host, name: "prod\nserver", status: .connected, sampledAt: base,
                                    cpuPercent: 12, cpuHistory: points)
        XCTAssertEqual(snapshot.cpuHistory.count, 120); XCTAssertEqual(snapshot.name, "prodserver")
        XCTAssertTrue(snapshot.isValid)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertFalse(object.keys.contains("password")); XCTAssertFalse(object.keys.contains("host"))
        XCTAssertFalse(object.keys.contains("username")); XCTAssertFalse(object.keys.contains("privateKeyPath"))
    }

    func testSnapshotFreshnessUsesCaptureTimeAndConnectionState() {
        var snapshot = HostSnapshot(hostID: host, name: "prod", status: .connected, sampledAt: base)
        XCTAssertFalse(snapshot.isStale(at: base.addingTimeInterval(10)))
        XCTAssertTrue(snapshot.isStale(at: base.addingTimeInterval(31)))
        XCTAssertTrue(snapshot.isStale(at: base.addingTimeInterval(-10)))
        snapshot.status = .disconnected
        XCTAssertTrue(snapshot.isStale(at: base))
        snapshot.sampledAt = nil
        XCTAssertTrue(snapshot.isStale(at: base))
    }

    func testAlertsRequireFreshConsecutiveSamplesAndHysteresis() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .cpu, threshold: 90, recoveryThreshold: 80, consecutiveSamples: 3)])
        func sample(_ second: Int, _ value: Double?) -> BasicHistorySample {
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(Double(second)), cpuPercent: value)
        }
        for second in 0..<2 { XCTAssertTrue(evaluator.evaluate(sample(second, 95), now: sample(second, 95).sampledAt).isEmpty) }
        let triggered = evaluator.evaluate(sample(2, 95), now: sample(2, 95).sampledAt)
        XCTAssertEqual(triggered.map(\.kind), [.triggered])
        XCTAssertTrue(evaluator.evaluate(sample(2, 95), now: sample(2, 95).sampledAt).isEmpty)
        XCTAssertTrue(evaluator.evaluate(sample(3, 85), now: sample(3, 85).sampledAt).isEmpty)
        for second in 4..<6 { XCTAssertTrue(evaluator.evaluate(sample(second, 70), now: sample(second, 70).sampledAt).isEmpty) }
        XCTAssertEqual(evaluator.evaluate(sample(6, 70), now: sample(6, 70).sampledAt).map(\.kind), [.recovered])
        for second in 7..<12 { XCTAssertTrue(evaluator.evaluate(sample(second, 95), now: sample(second, 95).sampledAt).isEmpty) }
    }

    func testAlertStreakDoesNotCrossMissingStaleGapOrSession() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .memory, consecutiveSamples: 3)])
        let first = UUID(); let second = UUID()
        func sample(_ time: Double, _ value: Double?, _ session: UUID) -> BasicHistorySample {
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(time), sessionID: session, memoryPercent: value)
        }
        for t in 0..<2 { let s = sample(Double(t), 95, first); XCTAssertTrue(evaluator.evaluate(s, now: s.sampledAt).isEmpty) }
        let missing = sample(2, nil, first); XCTAssertTrue(evaluator.evaluate(missing, now: missing.sampledAt).isEmpty)
        let stale = sample(3, 95, first); XCTAssertTrue(evaluator.evaluate(stale, now: base.addingTimeInterval(100)).isEmpty)
        let gap = sample(100, 95, first); XCTAssertTrue(evaluator.evaluate(gap, now: gap.sampledAt).isEmpty)
        let session = sample(101, 95, second); XCTAssertTrue(evaluator.evaluate(session, now: session.sampledAt).isEmpty)
        let next = sample(102, 95, second); XCTAssertTrue(evaluator.evaluate(next, now: next.sampledAt).isEmpty)
        let final = sample(103, 95, second); XCTAssertEqual(evaluator.evaluate(final, now: final.sampledAt).count, 1)
    }

    func testAlertHostsAreIndependentAndInvalidRulesIgnored() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .cpu, consecutiveSamples: 2), AlertRule(metric: .memory, threshold: .nan)])
        let other = UUID()
        for (h, second) in [(host, 0), (other, 1)] {
            let s = BasicHistorySample(hostID: h, sampledAt: base.addingTimeInterval(Double(second)), cpuPercent: 99)
            XCTAssertTrue(evaluator.evaluate(s, now: s.sampledAt).isEmpty)
        }
        let s = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(2), cpuPercent: 99)
        XCTAssertEqual(evaluator.evaluate(s, now: s.sampledAt).map(\.hostID), [host])
    }

    func testDisconnectResetsStreakButCannotBypassCooldown() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .cpu, consecutiveSamples: 2, cooldown: 300)])
        let first = UUID(); let second = UUID()
        func sample(_ time: Double, session: UUID) -> BasicHistorySample {
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(time), sessionID: session, cpuPercent: 99)
        }
        let a = sample(0, session: first); let b = sample(1, session: first)
        XCTAssertTrue(evaluator.evaluate(a, now: a.sampledAt).isEmpty)
        XCTAssertEqual(evaluator.evaluate(b, now: b.sampledAt).map(\.kind), [.triggered])
        evaluator.disconnect(hostID: host)
        for time in 2..<10 {
            let s = sample(Double(time), session: second)
            XCTAssertTrue(evaluator.evaluate(s, now: s.sampledAt).isEmpty)
        }
        let late = sample(301, session: second)
        XCTAssertTrue(evaluator.evaluate(late, now: late.sampledAt).isEmpty) // a gap starts a new streak
        let next = sample(302, session: second)
        XCTAssertEqual(evaluator.evaluate(next, now: next.sampledAt).map(\.kind), [.triggered])
    }

    func testFutureSampleCannotSuppressLaterValidSamples() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .cpu, consecutiveSamples: 2)])
        let future = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(3_600), cpuPercent: 99)
        XCTAssertTrue(evaluator.evaluate(future, now: base).isEmpty)
        let first = BasicHistorySample(hostID: host, sampledAt: base, cpuPercent: 99)
        let second = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(1), cpuPercent: 99)
        XCTAssertTrue(evaluator.evaluate(first, now: first.sampledAt).isEmpty)
        XCTAssertEqual(evaluator.evaluate(second, now: second.sampledAt).map(\.kind), [.triggered])
    }

    func testDiskCapacityAlertTriggersAndRecoversWithHysteresis() {
        var evaluator = AlertEvaluator(rules: [AlertRule(metric: .disk, threshold: 90, consecutiveSamples: 2, cooldown: 60)])
        let s1 = BasicHistorySample(hostID: host, sampledAt: base, volumePercent: 93)
        let s2 = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(1), volumePercent: 94)
        XCTAssertTrue(evaluator.evaluate(s1, now: s1.sampledAt).isEmpty)
        let triggered = evaluator.evaluate(s2, now: s2.sampledAt)
        XCTAssertEqual(triggered.map(\.metric), [.disk])
        XCTAssertEqual(triggered.map(\.kind), [.triggered])

        // 87% is below 90% but above hysteresis recoveryThreshold (85%), so must not recover yet.
        let s3 = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(2), volumePercent: 87)
        XCTAssertTrue(evaluator.evaluate(s3, now: s3.sampledAt).isEmpty)

        // Two consecutive samples <= 85% recover cleanly.
        let s4 = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(3), volumePercent: 84)
        let s5 = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(4), volumePercent: 82)
        XCTAssertTrue(evaluator.evaluate(s4, now: s4.sampledAt).isEmpty)
        XCTAssertEqual(evaluator.evaluate(s5, now: s5.sampledAt).map(\.kind), [.recovered])
    }
}
