import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalTransportPerfTests: XCTestCase {
    private final class ProbeMetricsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var statusFetches = 0
        private var pingCalls = 0
        private var lastPingArgs: (Bool, Int64)?
        private var observedLinks: [MeshLinkType] = []

        func recordStatusFetch() { lock.withLock { statusFetches += 1 } }
        func recordPing(preferCached: Bool, maxAgeMs: Int64) {
            lock.withLock {
                pingCalls += 1
                lastPingArgs = (preferCached, maxAgeMs)
            }
        }
        func recordLink(_ link: MeshLinkType) { lock.withLock { observedLinks.append(link) } }

        var statusFetchCount: Int { lock.withLock { statusFetches } }
        var pingCallCount: Int { lock.withLock { pingCalls } }
        var latestPingArgs: (Bool, Int64)? { lock.withLock { lastPingArgs } }
        var links: [MeshLinkType] { lock.withLock { observedLinks } }
    }

    func testInProcessTerminalSessionNonBlockingWriteCoalescedResizeAndLinkTypeEvents() async throws {
        let mock = BlockingWriteMockBackend()
        mock.enqueueTerminalEvent(.metaJSON(#"{"state":"connected","linkType":"relay"}"#))
        mock.enqueueTerminalEvent(.data(Array("prompt$ ".utf8)))

        let connectedExp = expectation(description: "connected")
        let outputExp = expectation(description: "output")
        let metrics = ProbeMetricsBox()
        let upgradedExp = expectation(description: "upgraded to direct")
        let closedExp = expectation(description: "closed")

        let session = InProcessSSHTerminalSession(backend: mock)
        try session.connectPeerDirect(
            peerNodeID: "node-12345678",
            cols: 80,
            rows: 24,
            onConnected: { connectedExp.fulfill() },
            onLinkTypeChanged: { link in
                metrics.recordLink(link)
                if link == .direct { upgradedExp.fulfill() }
            },
            onOutput: { bytes in
                if String(decoding: bytes, as: UTF8.self).contains("prompt$") {
                    outputExp.fulfill()
                }
            },
            onClosed: { _, _ in closedExp.fulfill() }
        )

        await fulfillment(of: [connectedExp, outputExp], timeout: 3)
        XCTAssertEqual(session.streamLinkType, .relay)

        // Block the backend write (simulating QUIC congestion / reattaching cond.Wait()) and prove
        // send() + resize() return immediately without stalling the caller thread.
        mock.blockNextWrite = true
        let t0 = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(session.send(Array("echo ".utf8)), 5)
        XCTAssertTrue(mock.waitForFirstWriteBlocked(timeout: 2))
        XCTAssertEqual(session.send(Array("hello".utf8)), 5)
        XCTAssertEqual(session.send(Array("\r".utf8)), 1)
        for c in 90...110 {
            XCTAssertEqual(session.resize(cols: c, rows: 36), 0)
        }
        let callMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(callMs, 100.0, "send/resize must never block caller on slow Go writeTerminal")

        mock.unblockWrite()
        session.flushPendingIOForTesting()

        XCTAssertEqual(String(decoding: mock.writtenBytes, as: UTF8.self), "echo hello\r")
        XCTAssertEqual(mock.resizeHistory.count, 1, "Queued resizes must coalesce to latest dimensions")
        XCTAssertEqual(mock.resizeHistory.last?.0, 110)
        XCTAssertEqual(mock.resizeHistory.last?.1, 36)

        // Simulate PEER_PTY hot-migration link_changed meta event
        mock.enqueueTerminalEvent(.metaJSON(#"{"state":"link_changed","linkType":"direct"}"#))
        await fulfillment(of: [upgradedExp], timeout: 3)
        XCTAssertEqual(session.streamLinkType, .direct)
        XCTAssertEqual(metrics.links, [.relay, .direct])

        mock.enqueueTerminalEvent(.metaJSON(#"{"state":"exited","exitCode":0}"#))
        await fulfillment(of: [closedExp], timeout: 3)
        XCTAssertNil(session.streamLinkType)
    }

    func testMeshPeerLatencyBrokerReusesFreshStatusAndDeduplicatesConcurrentProbes() async throws {
        let nowMs: Int64 = 1_750_000_000_000
        let broker = MeshPeerLatencyBroker(
            statusTTL: .seconds(3),
            probeTTL: .seconds(10),
            freshRTTMaxAgeMs: 15_000,
            epochMsProvider: { nowMs }
        )
        let metrics = ProbeMetricsBox()

        let freshPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(id: "peer-fresh", name: "mac-mini", online: true),
            linkType: .direct,
            rttMillis: 7,
            rttUpdatedAt: nowMs - 4_000
        )
        let freshStatus = MeshDaemonStatus(running: true, loggedIn: true, peers: [freshPeer])

        // 1. Fresh Disco/QUIC RTT in `/v1/status` satisfies 4 concurrent tabs with ZERO `pingPeer` calls
        //    and ONE coalesced `/v1/status` fetch.
        let results = await withTaskGroup(of: MeshPeerLatencySample?.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await broker.sample(
                        peerNodeID: "peer-fresh",
                        endpointKey: "sock-a",
                        allowActiveProbe: true,
                        fetchStatus: {
                            metrics.recordStatusFetch()
                            try? await Task.sleep(for: .milliseconds(20))
                            return freshStatus
                        },
                        pingPeer: { preferCached, maxAgeMs in
                            metrics.recordPing(preferCached: preferCached, maxAgeMs: maxAgeMs)
                            return freshPeer
                        }
                    )
                }
            }
            var out: [MeshPeerLatencySample?] = []
            for await item in group { out.append(item) }
            return out
        }

        XCTAssertEqual(results.count, 4)
        for item in results {
            XCTAssertEqual(item, MeshPeerLatencySample(rttMillis: 7, linkType: .direct))
        }
        XCTAssertEqual(metrics.statusFetchCount, 1, "Concurrent tabs must coalesce /v1/status")
        XCTAssertEqual(metrics.pingCallCount, 0, "Fresh status RTT must skip active pingPeer completely")

        // 2. Stale/absent `rttUpdatedAt` falls back to ONE deduplicated `pingPeer(preferCached: true, maxAgeMs: 15000)`
        let stalePeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(id: "peer-stale", name: "linux-box", online: true),
            linkType: .relay,
            rttMillis: 0,
            rttUpdatedAt: nil
        )
        let probedPeer = MeshPeerRuntimeStatus(
            node: MeshNodeInfo(id: "peer-stale", name: "linux-box", online: true),
            linkType: .direct,
            rttMillis: 19,
            rttUpdatedAt: nowMs
        )
        let staleStatus = MeshDaemonStatus(running: true, loggedIn: true, peers: [stalePeer])

        let staleResults = await withTaskGroup(of: MeshPeerLatencySample?.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await broker.sample(
                        peerNodeID: "peer-stale",
                        endpointKey: "sock-b",
                        allowActiveProbe: true,
                        fetchStatus: { staleStatus },
                        pingPeer: { preferCached, maxAgeMs in
                            metrics.recordPing(preferCached: preferCached, maxAgeMs: maxAgeMs)
                            try? await Task.sleep(for: .milliseconds(25))
                            return probedPeer
                        }
                    )
                }
            }
            var out: [MeshPeerLatencySample?] = []
            for await item in group { out.append(item) }
            return out
        }

        for item in staleResults {
            XCTAssertEqual(item, MeshPeerLatencySample(rttMillis: 19, linkType: .direct))
        }
        XCTAssertEqual(metrics.pingCallCount, 1, "5 concurrent tabs must share ONE deduplicated pingPeer")
        XCTAssertEqual(metrics.latestPingArgs?.0, true)
        XCTAssertEqual(metrics.latestPingArgs?.1, 15_000)

        // 3. Passive mode (`allowActiveProbe: false`) never calls `pingPeer`.
        let passive = await broker.sample(
            peerNodeID: "peer-stale",
            endpointKey: "sock-b",
            allowActiveProbe: false,
            fetchStatus: { staleStatus },
            pingPeer: { preferCached, maxAgeMs in
                metrics.recordPing(preferCached: preferCached, maxAgeMs: maxAgeMs)
                return probedPeer
            }
        )
        XCTAssertEqual(passive, MeshPeerLatencySample(rttMillis: nil, linkType: .relay))
        XCTAssertEqual(metrics.pingCallCount, 1)
    }

    func testPingRequestAndPeerStatusWireBackwardCompatibility() throws {
        let plainReq = try MeshJSON.makeEncoder().encode(MeshPingPeerRequest(nodeId: "n-1"))
        let plainObj = try XCTUnwrap(JSONSerialization.jsonObject(with: plainReq) as? [String: Any])
        XCTAssertEqual(plainObj["nodeId"] as? String, "n-1")
        XCTAssertNil(plainObj["preferCached"])
        XCTAssertNil(plainObj["maxAgeMs"])

        let cachedReq = try MeshJSON.makeEncoder().encode(
            MeshPingPeerRequest(nodeId: "n-1", preferCached: true, maxAgeMs: 15_000)
        )
        let cachedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: cachedReq) as? [String: Any])
        XCTAssertEqual(cachedObj["preferCached"] as? Bool, true)
        XCTAssertEqual(cachedObj["maxAgeMs"] as? Int, 15_000)

        let legacyPeerJSON = #"{"node":{"id":"n-legacy","name":"legacy"},"linkType":"direct","rttMillis":14}"#
        let legacyDecoded = try MeshJSON.makeDecoder().decode(MeshPeerRuntimeStatus.self, from: Data(legacyPeerJSON.utf8))
        XCTAssertEqual(legacyDecoded.rttMillis, 14)
        XCTAssertNil(legacyDecoded.rttUpdatedAt)

        let freshPeerJSON = #"{"node":{"id":"n-new","name":"new"},"linkType":"direct","rttMillis":9,"rttUpdatedAt":1750000000123}"#
        let freshDecoded = try MeshJSON.makeDecoder().decode(MeshPeerRuntimeStatus.self, from: Data(freshPeerJSON.utf8))
        XCTAssertEqual(freshDecoded.rttMillis, 9)
        XCTAssertEqual(freshDecoded.rttUpdatedAt, 1_750_000_000_123)
    }
}

private final class BlockingWriteMockBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InProcessTerminalReadEvent] = []
    private var _writtenBytes: [UInt8] = []
    private var _resizeHistory: [(Int32, Int32)] = []
    private var _blockNextWrite = false
    private let writeEntered = DispatchSemaphore(value: 0)
    private let writeRelease = DispatchSemaphore(value: 0)

    var blockNextWrite: Bool {
        get { lock.withLock { _blockNextWrite } }
        set { lock.withLock { _blockNextWrite = newValue } }
    }
    var writtenBytes: [UInt8] { lock.withLock { _writtenBytes } }
    var resizeHistory: [(Int32, Int32)] { lock.withLock { _resizeHistory } }

    func enqueueTerminalEvent(_ ev: InProcessTerminalReadEvent) {
        lock.withLock { events.append(ev) }
    }

    func waitForFirstWriteBlocked(timeout: TimeInterval) -> Bool {
        writeEntered.wait(timeout: .now() + timeout) == .success
    }

    func unblockWrite() {
        writeRelease.signal()
    }

    func initialize(stateDirectory: String) throws {}
    func meshCall(requestJSON: String) -> String { #"{"ok":true}"# }
    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
    func startCollector(requestJSON: String) -> Int64 { 0 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{"state":"stopped"}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }
    func stopCollector(handle: Int64) {}
    func execScript(requestJSON: String) -> String { #"{"ok":true}"# }
    func openTerminal(requestJSON: String) -> Int64 { 77 }

    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent {
        let next = lock.withLock { () -> InProcessTerminalReadEvent? in
            guard !events.isEmpty else { return nil }
            return events.removeFirst()
        }
        if let next { return next }
        Thread.sleep(forTimeInterval: 0.015)
        return .timeout
    }

    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 {
        let shouldBlock = lock.withLock { () -> Bool in
            if _blockNextWrite {
                _blockNextWrite = false
                return true
            }
            return false
        }
        if shouldBlock {
            writeEntered.signal()
            _ = writeRelease.wait(timeout: .now() + 3)
        }
        lock.withLock { _writtenBytes.append(contentsOf: data) }
        return Int32(data.count)
    }

    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 {
        lock.withLock { _resizeHistory.append((cols, rows)) }
        return 0
    }

    func closeTerminal(handle: Int64) {}
    func openSFTPFD(requestJSON: String) throws -> Int32 { throw InProcessSSHError.bridgeError("unused") }
}
