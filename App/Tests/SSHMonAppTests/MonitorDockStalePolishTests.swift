import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

@MainActor
final class MonitorDockStalePolishTests: XCTestCase {

    func testFrameZeroAlertCountIsSynchronouslyAccurateWhenMonitoredHostIsAlreadyStale() {
        let staleServer = ServerDefinition(name: "prod-stale", host: "10.0.0.10", username: "ops")
        let healthyServer = ServerDefinition(name: "prod-healthy", host: "10.0.0.11", username: "ops")
        let idleServer = ServerDefinition(name: "prod-idle", host: "10.0.0.12", username: "ops")

        let staleState = HostState(server: staleServer, isDemo: false, defaults: .init())
        let healthyState = HostState(server: healthyServer, isDemo: false, defaults: .init())
        let idleState = HostState(server: idleServer, isDemo: false, defaults: .init())

        let t0 = Date(timeIntervalSince1970: 1_732_400_000)
        let expandEvalDate = t0.addingTimeInterval(15)

        staleState.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 42.0))
        healthyState.apply(makeSnapshot(sampledAt: expandEvalDate.addingTimeInterval(-1), sequence: 1, cpuPercent: 18.0))

        XCTAssertTrue(staleState.isMonitoring)
        XCTAssertTrue(staleState.isStale(at: expandEvalDate))
        XCTAssertTrue(healthyState.isMonitoring)
        XCTAssertFalse(healthyState.isStale(at: expandEvalDate))
        XCTAssertFalse(idleState.isMonitoring)

        let servers = [staleServer, healthyServer, idleServer]
        let states: [UUID: HostState] = [
            staleServer.id: staleState,
            healthyServer.id: healthyState,
            idleServer.id: idleState
        ]

        // Frame 0 of expanding evaluates synchronously without waiting for an async .task tick to populate staleHostIDs.
        XCTAssertTrue(MonitorDockAlertEvaluator.isHostAlert(state: staleState, at: expandEvalDate))
        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: healthyState, at: expandEvalDate))
        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: idleState, at: expandEvalDate))
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(
                servers: servers,
                states: states,
                isDemo: false,
                at: expandEvalDate
            ),
            1,
            "Frame-0 expanded badge count must synchronously include already-stale monitored hosts"
        )
    }

    func testStaleHostIDsTransitionsFromEmptyToStaleAndBackToEmptyImmediatelyOnFreshSnapshot() {
        let serverA = ServerDefinition(name: "edge-a", host: "10.0.1.10", username: "root")
        let serverB = ServerDefinition(name: "edge-b", host: "10.0.1.11", username: "root")

        let stateA = HostState(server: serverA, isDemo: false, defaults: .init())
        let stateB = HostState(server: serverB, isDemo: false, defaults: .init())

        let t0 = Date(timeIntervalSince1970: 1_732_401_000)
        stateA.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 21.0))
        stateB.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 19.0))

        let servers = [serverA, serverB]
        let states: [UUID: HostState] = [serverA.id: stateA, serverB.id: stateB]

        // 1. Fresh right after initial sample -> empty staleHostIDs and zero alerts.
        let freshDate = t0.addingTimeInterval(1)
        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: false, at: freshDate),
            []
        )
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: false, at: freshDate),
            0
        )

        // 2. Server B keeps sending packets while Server A stalls past the stale threshold -> [serverA.id].
        let stalledDate = t0.addingTimeInterval(12)
        stateB.apply(makeSnapshot(sampledAt: stalledDate.addingTimeInterval(-1), sequence: 2, cpuPercent: 20.0))

        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: false, at: stalledDate),
            [serverA.id]
        )
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: false, at: stalledDate),
            1
        )

        // 3. Server A receives a fresh snapshot -> immediately recovers to empty staleHostIDs and zero alerts.
        let recoveryDate = stalledDate.addingTimeInterval(1)
        stateA.apply(makeSnapshot(sampledAt: recoveryDate, sequence: 2, cpuPercent: 25.0))
        stateB.apply(makeSnapshot(sampledAt: recoveryDate, sequence: 3, cpuPercent: 22.0))

        XCTAssertFalse(stateA.isStale(at: recoveryDate))
        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: stateA, at: recoveryDate))
        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: false, at: recoveryDate),
            []
        )
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: false, at: recoveryDate),
            0
        )

        // 4. Disconnecting a host stops monitoring so aged retained snapshots are not marked stale.
        stateA.invalidateConnection()
        let postDisconnectDate = recoveryDate.addingTimeInterval(30)
        stateB.apply(makeSnapshot(sampledAt: postDisconnectDate, sequence: 4, cpuPercent: 17.0))
        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: false, at: postDisconnectDate),
            []
        )
    }

    func testDemoModeNeverMarksHostsStaleRegardlessOfTimestampAge() {
        let serverA = ServerDefinition(name: "demo-alpha", host: "demo-1.invalid", username: "demo")
        let serverB = ServerDefinition(name: "demo-beta", host: "demo-2.invalid", username: "demo")

        let demoState = HostState(server: serverA, isDemo: true, defaults: .init())
        let liveFlagStateInDemoModel = HostState(server: serverB, isDemo: false, defaults: .init())

        let t0 = Date(timeIntervalSince1970: 1_732_402_000)
        demoState.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 30.0))
        demoState.isMonitoring = true
        liveFlagStateInDemoModel.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 35.0))

        let servers = [serverA, serverB]
        let states: [UUID: HostState] = [
            serverA.id: demoState,
            serverB.id: liveFlagStateInDemoModel
        ]

        // Evaluate 24 hours later: demo mode must never mark any host stale or count stale alerts.
        let ancientEvalDate = t0.addingTimeInterval(86_400)
        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: true, at: ancientEvalDate),
            []
        )
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: true, at: ancientEvalDate),
            0
        )
        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: demoState, isDemo: false, at: ancientEvalDate))
    }

    func testExplicitAlertMessageCountsTowardAlertCountIndependentlyOfStaleness() {
        let freshAlertServer = ServerDefinition(name: "cpu-hot", host: "10.0.2.10", username: "ops")
        let disconnectedAlertServer = ServerDefinition(name: "auth-failed", host: "10.0.2.11", username: "ops")
        let staleAndAlertServer = ServerDefinition(name: "double-fault", host: "10.0.2.12", username: "ops")

        let freshAlertState = HostState(server: freshAlertServer, isDemo: false, defaults: .init())
        let disconnectedAlertState = HostState(server: disconnectedAlertServer, isDemo: false, defaults: .init())
        let staleAndAlertState = HostState(server: staleAndAlertServer, isDemo: false, defaults: .init())

        let t0 = Date(timeIntervalSince1970: 1_732_403_000)
        let evalDate = t0.addingTimeInterval(20)

        // Host 1: actively monitoring with fresh telemetry, plus explicit threshold alertMessage.
        freshAlertState.apply(makeSnapshot(sampledAt: evalDate.addingTimeInterval(-1), sequence: 1, cpuPercent: 96.0))
        freshAlertState.alertMessage = "CPU 连续超过阈值"

        // Host 2: not monitoring (disconnected), with explicit alertMessage.
        disconnectedAlertState.alertMessage = "认证失败"

        // Host 3: both stale AND carrying an explicit alertMessage (must count once, not twice).
        staleAndAlertState.apply(makeSnapshot(sampledAt: t0, sequence: 1, cpuPercent: 91.0))
        staleAndAlertState.alertMessage = "内存压力过高"

        let servers = [freshAlertServer, disconnectedAlertServer, staleAndAlertServer]
        let states: [UUID: HostState] = [
            freshAlertServer.id: freshAlertState,
            disconnectedAlertServer.id: disconnectedAlertState,
            staleAndAlertServer.id: staleAndAlertState
        ]

        // Only Host 3 is stale; Hosts 1 & 2 are alert-only via alertMessage; all 3 count once each toward alertCount.
        XCTAssertEqual(
            MonitorDockAlertEvaluator.staleHostIDs(servers: servers, states: states, isDemo: false, at: evalDate),
            [staleAndAlertServer.id]
        )
        XCTAssertTrue(MonitorDockAlertEvaluator.isHostAlert(state: freshAlertState, at: evalDate))
        XCTAssertTrue(MonitorDockAlertEvaluator.isHostAlert(state: disconnectedAlertState, at: evalDate))
        XCTAssertTrue(MonitorDockAlertEvaluator.isHostAlert(state: staleAndAlertState, at: evalDate))
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: false, at: evalDate),
            3
        )

        // Clearing explicit alertMessages clears Hosts 1 & 2 while Host 3 remains counted due to staleness.
        freshAlertState.alertMessage = ""
        disconnectedAlertState.alertMessage = ""
        staleAndAlertState.alertMessage = ""

        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: freshAlertState, at: evalDate))
        XCTAssertFalse(MonitorDockAlertEvaluator.isHostAlert(state: disconnectedAlertState, at: evalDate))
        XCTAssertTrue(MonitorDockAlertEvaluator.isHostAlert(state: staleAndAlertState, at: evalDate))
        XCTAssertEqual(
            MonitorDockAlertEvaluator.alertCount(servers: servers, states: states, isDemo: false, at: evalDate),
            1
        )
    }

    private func makeSnapshot(
        sampledAt: Date,
        sequence: Int64,
        cpuPercent: Double?
    ) -> LinuxMetricsSnapshot {
        let status = LinuxModuleStatus(.available, sampledAt: sampledAt)
        return LinuxMetricsSnapshot(
            receivedAt: sampledAt,
            serverUptime: 1_000 + Double(sequence) * 2,
            sequence: sequence,
            host: LinuxHostInfo(hostname: "dock-test-node", operatingSystem: "Linux 6.8", kernel: "6.8.0", coreCount: 4),
            cpu: LinuxCPUUsage(overallPercent: cpuPercent, perCore: [:], loadAverages: [0.4, 0.3, 0.2]),
            memory: LinuxMemoryUsage(
                totalBytes: 16_000_000_000,
                availableBytes: 8_000_000_000,
                usedBytes: 8_000_000_000,
                swapTotalBytes: 0,
                swapUsedBytes: 0,
                cachedBytes: 512_000_000
            ),
            networks: [],
            disks: [],
            volumes: [],
            temperatures: [],
            processes: [],
            containers: [],
            modules: [
                "cpu": status,
                "memory": status
            ]
        )
    }
}
