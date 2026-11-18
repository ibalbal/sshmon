import Foundation
import XCTest
@testable import ServerMonitorCore

final class MonitorDockSupplementTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private func sensor(_ value: Double = 56, cpu: Bool = true) -> LinuxTemperature {
        LinuxTemperature(id: "cpu", device: "coretemp", label: "Package", celsius: value, isCPUCandidate: cpu)
    }
    private func resolve(sampleAge: Double = 1, sensorAge: Double? = 5,
                         temperature: LinuxTemperature? = nil, availability: LinuxAvailability = .available,
                         monitoring: Bool = true, connecting: Bool = false) -> MonitorDockSupplement {
        .resolve(isMonitoring: monitoring, connecting: connecting,
                 lastSampleAt: now.addingTimeInterval(-sampleAge), temperature: temperature,
                 temperatureStatus: LinuxModuleStatus(availability, sampledAt: sensorAge.map { now.addingTimeInterval(-$0) }), now: now)
    }
    func testFreshCPUTemperatureIsShown() {
        XCTAssertEqual(resolve(temperature: sensor()), .temperature(56))
        XCTAssertEqual(resolve(sensorAge: 20, temperature: sensor(0)), .temperature(0))
    }
    func testAbsentNonCPUOrInvalidSensorFallsBackToSampleAge() {
        XCTAssertEqual(resolve(sampleAge: 2), .sampled(seconds: 2))
        XCTAssertEqual(resolve(temperature: sensor(cpu: false)), .sampled(seconds: 1))
        XCTAssertEqual(resolve(temperature: sensor(.nan)), .sampled(seconds: 1))
        XCTAssertEqual(resolve(temperature: sensor(.infinity)), .sampled(seconds: 1))
    }
    func testOldUnavailableAndUndatedTemperatureDoNotAppearFresh() {
        XCTAssertEqual(resolve(sensorAge: 20.01, temperature: sensor()), .sampled(seconds: 1))
        XCTAssertEqual(resolve(temperature: sensor(), availability: .stale), .sampled(seconds: 1))
        XCTAssertEqual(resolve(temperature: sensor(), availability: .permissionDenied), .sampled(seconds: 1))
        XCTAssertEqual(resolve(sensorAge: nil, temperature: sensor()), .sampled(seconds: 1))
    }
    func testConnectionAndBasicStalenessTakePriorityOverTemperature() {
        XCTAssertEqual(resolve(temperature: sensor(), monitoring: false), .disconnected)
        XCTAssertEqual(resolve(temperature: sensor(), connecting: true), .connecting)
        XCTAssertEqual(resolve(sampleAge: 6.01, temperature: sensor()), .stale)
        XCTAssertEqual(resolve(sampleAge: 6, temperature: sensor()), .temperature(56))
    }
    func testMissingBasicSampleShowsWaiting() {
        XCTAssertEqual(MonitorDockSupplement.resolve(isMonitoring: true, connecting: false,
            lastSampleAt: nil, temperature: sensor(), temperatureStatus: .init(.available, sampledAt: now), now: now), .waiting)
    }
    func testTimelineGraceDoesNotFlickerAndFutureClockIsNotFresh() {
        XCTAssertEqual(resolve(sampleAge: -1), .sampled(seconds: 0))
        XCTAssertEqual(resolve(sampleAge: -2.01), .waiting)
        XCTAssertEqual(resolve(sensorAge: -3, temperature: sensor()), .sampled(seconds: 1))
        XCTAssertEqual(resolve(sampleAge: .infinity), .waiting)
    }
}
