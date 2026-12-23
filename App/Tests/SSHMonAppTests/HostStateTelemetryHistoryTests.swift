import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class HostStateTelemetryHistoryTests: XCTestCase {

    func testApplyPopulatesCPUAndMemoryHistoryAcrossSamplesAndSkipsDuplicateTimestamps() throws {
        let server = ServerDefinition(name: "mac-studio", host: "10.0.0.20", username: "ops")
        let state = HostState(server: server, defaults: .init())
        let t0 = Date(timeIntervalSince1970: 1_732_360_000)

        // Warm-up sample: CPU delta nil, Memory 25%
        state.apply(makeSnapshot(
            sampledAt: t0,
            serverUptime: 500,
            sequence: 1,
            cpuPercent: nil,
            memoryUsedBytes: 4_000,
            memoryTotalBytes: 16_000
        ))
        XCTAssertEqual(state.cpuHistory.count, 1)
        XCTAssertNil(state.cpuHistory[0].value)
        XCTAssertEqual(state.memoryHistory.count, 1)
        XCTAssertEqual(try XCTUnwrap(state.memoryHistory[0].value), 25.0, accuracy: 0.001)

        // Second sample (+2s): CPU 32.5%, Memory 40%
        let t1 = t0.addingTimeInterval(2)
        state.apply(makeSnapshot(
            sampledAt: t1,
            serverUptime: 502,
            sequence: 2,
            cpuPercent: 32.5,
            memoryUsedBytes: 6_400,
            memoryTotalBytes: 16_000
        ))
        XCTAssertEqual(state.cpuHistory.count, 2)
        XCTAssertEqual(try XCTUnwrap(state.cpuHistory[1].value), 32.5, accuracy: 0.001)
        XCTAssertEqual(state.memoryHistory.count, 2)
        XCTAssertEqual(try XCTUnwrap(state.memoryHistory[1].value), 40.0, accuracy: 0.001)

        // Slow-frame update carrying identical cpu/memory sampledAt must not duplicate points
        state.apply(makeSnapshot(
            sampledAt: t1,
            serverUptime: 503,
            sequence: 3,
            cpuPercent: 32.5,
            memoryUsedBytes: 6_400,
            memoryTotalBytes: 16_000
        ))
        XCTAssertEqual(state.cpuHistory.count, 2)
        XCTAssertEqual(state.memoryHistory.count, 2)

        // Zero-total memory guard records nil instead of inventing 0%
        let t2 = t0.addingTimeInterval(4)
        state.apply(makeSnapshot(
            sampledAt: t2,
            serverUptime: 504,
            sequence: 4,
            cpuPercent: 48.0,
            memoryUsedBytes: 0,
            memoryTotalBytes: 0
        ))
        XCTAssertEqual(state.cpuHistory.count, 3)
        XCTAssertEqual(try XCTUnwrap(state.cpuHistory[2].value), 48.0, accuracy: 0.001)
        XCTAssertEqual(state.memoryHistory.count, 3)
        XCTAssertNil(state.memoryHistory[2].value)
    }

    func testApplyTrimsSamplesOlderThanSixtySeconds() throws {
        let server = ServerDefinition(name: "linux-prod", host: "10.0.0.21", username: "root")
        let state = HostState(server: server, defaults: .init())
        let t0 = Date(timeIntervalSince1970: 1_732_361_000)
        let offsets: [TimeInterval] = [0, 15, 35, 60, 62]

        for (index, offset) in offsets.enumerated() {
            let date = t0.addingTimeInterval(offset)
            state.apply(makeSnapshot(
                sampledAt: date,
                serverUptime: 1_000 + offset,
                sequence: Int64(index + 1),
                cpuPercent: Double(10 + index * 5),
                memoryUsedBytes: UInt64(2_000 + index * 1_000),
                memoryTotalBytes: 10_000
            ))
        }

        // At +62s, the sample at +0s is 62s old (> 60s) and trimmed; +15s..+62s remain (4 points).
        XCTAssertEqual(state.cpuHistory.count, 4)
        XCTAssertEqual(state.memoryHistory.count, 4)
        XCTAssertEqual(state.cpuHistory.first?.date, t0.addingTimeInterval(15))
        XCTAssertEqual(state.memoryHistory.first?.date, t0.addingTimeInterval(15))
        XCTAssertEqual(state.cpuHistory.last?.date, t0.addingTimeInterval(62))
        XCTAssertEqual(state.memoryHistory.last?.date, t0.addingTimeInterval(62))
    }

    func testRebootResetsHistoryAndInvalidateConnectionRetainsHistory() throws {
        let server = ServerDefinition(name: "edge-box", host: "10.0.0.22", username: "admin")
        let state = HostState(server: server, defaults: .init())
        let t0 = Date(timeIntervalSince1970: 1_732_362_000)

        state.apply(makeSnapshot(
            sampledAt: t0,
            serverUptime: 2_000,
            sequence: 1,
            cpuPercent: 18.0,
            memoryUsedBytes: 5_000,
            memoryTotalBytes: 10_000
        ))
        state.apply(makeSnapshot(
            sampledAt: t0.addingTimeInterval(2),
            serverUptime: 2_002,
            sequence: 2,
            cpuPercent: 26.0,
            memoryUsedBytes: 6_000,
            memoryTotalBytes: 10_000
        ))
        XCTAssertEqual(state.cpuHistory.count, 2)
        XCTAssertEqual(state.memoryHistory.count, 2)

        // Disconnecting retains the last telemetry history without wiping or zero-filling
        state.invalidateConnection()
        XCTAssertFalse(state.isMonitoring)
        XCTAssertEqual(state.connectionMessage, "已断开")
        XCTAssertEqual(state.cpuHistory.count, 2)
        XCTAssertEqual(state.memoryHistory.count, 2)

        // Decreasing serverUptime (reboot) clears pre-reboot history before recording new sample
        let postRebootDate = t0.addingTimeInterval(12)
        state.apply(makeSnapshot(
            sampledAt: postRebootDate,
            serverUptime: 14,
            sequence: 1,
            cpuPercent: 9.5,
            memoryUsedBytes: 2_200,
            memoryTotalBytes: 10_000
        ))
        XCTAssertEqual(state.cpuHistory.count, 1)
        XCTAssertEqual(state.memoryHistory.count, 1)
        XCTAssertEqual(try XCTUnwrap(state.cpuHistory.first?.value), 9.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(state.memoryHistory.first?.value), 22.0, accuracy: 0.001)

        // Starting a fresh monitoring session explicitly resets history
        state.beginMonitoring()
        XCTAssertTrue(state.cpuHistory.isEmpty)
        XCTAssertTrue(state.memoryHistory.isEmpty)
    }

    func testDemoSparklinePointsProducesChronologicalFinitePointsWithinWindow() throws {
        XCTAssertTrue(HostState.demoSparklinePoints([]).isEmpty)

        let end = Date(timeIntervalSince1970: 1_732_363_000)
        let rawValues: [Double] = [18.0, 21.5, 24.0, 20.5, 26.0, 23.4]
        let points = HostState.demoSparklinePoints(rawValues, endingAt: end, stepSeconds: 4)

        XCTAssertEqual(points.count, rawValues.count)
        XCTAssertEqual(points.last?.date, end)
        XCTAssertEqual(points.first?.date, end.addingTimeInterval(-20))

        for index in points.indices {
            let value = try XCTUnwrap(points[index].value)
            XCTAssertTrue(value.isFinite)
            XCTAssertEqual(value, rawValues[index], accuracy: 0.0001)

            let age = end.timeIntervalSince(points[index].date)
            XCTAssertGreaterThanOrEqual(age, 0)
            XCTAssertLessThanOrEqual(age, 60, "All demo points must fall inside Sparkline's 60s window")

            if index > 0 {
                let delta = points[index].date.timeIntervalSince(points[index - 1].date)
                XCTAssertEqual(delta, 4, accuracy: 0.0001)
                XCTAssertLessThanOrEqual(delta, 6, "Adjacent demo points must connect into a single Sparkline segment")
            }
        }

        // Verify Sparkline renders cleanly with both default and compact status-strip parameters
        let defaultRenderer = ImageRenderer(
            content: Sparkline(points: points, color: MonitorColor.mint, ceiling: 100)
                .frame(width: 120, height: 23)
        )
        defaultRenderer.scale = 2.0
        XCTAssertNotNil(defaultRenderer.cgImage)

        let compactRenderer = ImageRenderer(
            content: Sparkline(
                points: points,
                color: MonitorColor.blue,
                ceiling: 100,
                lineWidth: 1.15,
                showBaseline: false
            )
            .frame(width: 54, height: 13)
        )
        compactRenderer.scale = 2.0
        XCTAssertNotNil(compactRenderer.cgImage)

        let singlePointRenderer = ImageRenderer(
            content: Sparkline(
                points: [MetricPoint(date: end, value: 100)],
                color: MonitorColor.mint,
                ceiling: 100,
                lineWidth: 1.15,
                showBaseline: true
            )
            .frame(width: 54, height: 13)
        )
        singlePointRenderer.scale = 2.0
        XCTAssertNotNil(singlePointRenderer.cgImage)
    }

    private func makeSnapshot(
        sampledAt: Date,
        memorySampledAt: Date? = nil,
        serverUptime: Double,
        sequence: Int64,
        cpuPercent: Double?,
        memoryUsedBytes: UInt64,
        memoryTotalBytes: UInt64
    ) -> LinuxMetricsSnapshot {
        let memDate = memorySampledAt ?? sampledAt
        let memoryUsage = LinuxMemoryUsage(
            totalBytes: memoryTotalBytes,
            availableBytes: memoryTotalBytes >= memoryUsedBytes ? (memoryTotalBytes - memoryUsedBytes) : 0,
            usedBytes: memoryUsedBytes,
            swapTotalBytes: 0,
            swapUsedBytes: 0,
            cachedBytes: 512
        )
        return LinuxMetricsSnapshot(
            receivedAt: sampledAt,
            serverUptime: serverUptime,
            sequence: sequence,
            host: LinuxHostInfo(hostname: "node-test", operatingSystem: "macOS 15.1", kernel: "24.1.0", coreCount: 8),
            cpu: LinuxCPUUsage(overallPercent: cpuPercent, perCore: [:], loadAverages: [0.5, 0.4, 0.3]),
            memory: memoryUsage,
            networks: [],
            disks: [],
            volumes: [],
            temperatures: [],
            processes: [],
            containers: [],
            modules: [
                "cpu": LinuxModuleStatus(.available, sampledAt: sampledAt),
                "memory": LinuxModuleStatus(.available, sampledAt: memDate)
            ]
        )
    }
}
