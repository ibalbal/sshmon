import Foundation
import XCTest
@testable import SSHMonShared

final class HostSnapshotCatalogTests: XCTestCase {
    func testEndpointAllowsLoopbackLANmDNSTailscaleAndRejectsUnsafeURLs() throws {
        XCTAssertEqual(try HostSnapshotEndpoint.url(from: "http://mac.local:18765").absoluteString, "http://mac.local:18765/v1/snapshots")
        XCTAssertEqual(try HostSnapshotEndpoint.url(from: "https://monitor.example.com/").path, HostSnapshotCatalog.path)

        let allowedHTTPAddresses: [(input: String, expectedURL: String)] = [
            ("http://127.0.0.1:8090", "http://127.0.0.1:8090/v1/snapshots"),
            ("http://localhost:8090", "http://localhost:8090/v1/snapshots"),
            ("http://[::1]:8090", "http://[::1]:8090/v1/snapshots"),
            ("http://dev.localhost:8090", "http://dev.localhost:8090/v1/snapshots"),
            ("http://100.64.0.1:8090", "http://100.64.0.1:8090/v1/snapshots"),
            ("http://100.127.255.254:8090", "http://100.127.255.254:8090/v1/snapshots"),
        ]
        for entry in allowedHTTPAddresses {
            XCTAssertEqual(try HostSnapshotEndpoint.url(from: entry.input).absoluteString, entry.expectedURL, entry.input)
        }

        for host in ["10.0.0.1", "172.16.2.1", "172.31.255.1", "192.168.1.9"] {
            XCTAssertNoThrow(try HostSnapshotEndpoint.url(from: "http://\(host):18765"), host)
        }

        let rejectedAddresses = [
            "http://example.com",
            "http://8.8.8.8",
            "http://100.63.255.1",
            "http://100.128.0.1",
            "http://172.15.255.1",
            "http://172.32.1.1",
            "http://192.168.001.1",
            "http://192.168.1.999",
            "http://.local",
            "http://.localhost",
            "https://example.com/../other",
            "https://example.com/sshmon/../other",
            "https://example.com/./other",
            "https://example.com//other",
            "https://example.com/sshmon//api",
            "https://u:p@example.com",
            "https://user@example.com",
            "https://example.com?token=secret",
            "https://example.com/#token",
            "file:///tmp/test",
            "http://mac.local:0",
            "http://mac.local:99999",
            "",
        ]
        for address in rejectedAddresses {
            XCTAssertThrowsError(try HostSnapshotEndpoint.url(from: address), address)
            XCTAssertThrowsError(try HostSnapshotEndpoint.normalizedBaseURL(from: address), address)
        }
    }

    func testEndpointNormalizationPreservesReverseProxySubpathAndDisplayHost() throws {
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "https://mesh.example.com/"), "https://mesh.example.com")
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "https://mesh.example.com/v1/snapshots"), "https://mesh.example.com")
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "http://192.168.1.20:8080/"), "http://192.168.1.20:8080")

        // Reverse-proxy subpath preservation & idempotent normalization
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try HostSnapshotEndpoint.url(from: "https://mesh.example.com/sshmon/").absoluteString, "https://mesh.example.com/sshmon/v1/snapshots")
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/v1/snapshots"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try HostSnapshotEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/v1/snapshots/"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try HostSnapshotEndpoint.url(from: "https://mesh.example.com/sshmon/v1/snapshots").absoluteString, "https://mesh.example.com/sshmon/v1/snapshots")

        XCTAssertEqual(HostSnapshotEndpoint.displayHost(from: "https://mesh.example.com"), "mesh.example.com")
        XCTAssertEqual(HostSnapshotEndpoint.displayHost(from: "https://mesh.example.com:8443/sshmon"), "mesh.example.com:8443")
    }

    func testCatalogRoundTripPreservesMissingReadingsAndRejectsInvalidCatalogs() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let host = HostSnapshot(hostID: UUID(), name: "生产机", status: .disconnected, sampledAt: date, cpuPercent: 0)
        let catalog = HostSnapshotCatalog(hosts: [host], generatedAt: date)
        let decoded = try HostSnapshotCatalog.decode(catalog.encoded())
        XCTAssertEqual(decoded, catalog)
        XCTAssertEqual(decoded.hosts[0].cpuPercent, 0)
        XCTAssertNil(decoded.hosts[0].memoryPercent)
        XCTAssertTrue(decoded.hosts[0].isStale(at: date))
        XCTAssertThrowsError(try HostSnapshotCatalog(hosts: [host, host]).encoded())
        var invalid = catalog
        invalid.schemaVersion = 2
        XCTAssertThrowsError(try invalid.encoded())
        var hostInvalid = host
        hostInvalid.cpuPercent = 101
        XCTAssertThrowsError(try HostSnapshotCatalog(hosts: [hostInvalid]).encoded())
        XCTAssertThrowsError(try HostSnapshotCatalog.decode(Data(repeating: 32, count: HostSnapshotCatalog.maximumBytes + 1)))
    }

    func testHostSnapshotPreservesCompoundZWJEmojiAndSanitizesControlAndBidiCharacters() throws {
        let sampledAt = Date(timeIntervalSince1970: 1_731_945_600)
        let emojiName = "👨‍💻 hk-prod-01 🏳️‍🌈"
        let emojiHost = HostSnapshot(
            hostID: UUID(),
            name: emojiName,
            status: .connected,
            sampledAt: sampledAt,
            cpuPercent: 24.5,
            memoryPercent: 51.2
        )
        XCTAssertEqual(emojiHost.name, emojiName)
        XCTAssertTrue(emojiHost.isValid)

        let emojiCatalogData = try HostSnapshotCatalog(hosts: [emojiHost], generatedAt: sampledAt).encoded()
        let decodedEmojiCatalog = try HostSnapshotCatalog.decode(emojiCatalogData)
        XCTAssertEqual(decodedEmojiCatalog.hosts.first?.name, emojiName)
        XCTAssertTrue(decodedEmojiCatalog.hosts[0].isValid)

        // Direct init sanitizes C0 control characters, newlines, and Bidi override characters.
        let dirtyName = "node\u{0007}\n\u{202E}01"
        let sanitizedInit = HostSnapshot(hostID: UUID(), name: dirtyName, status: .connected, sampledAt: sampledAt)
        XCTAssertEqual(sanitizedInit.name, "node01")
        XCTAssertTrue(sanitizedInit.isValid)

        // Raw JSON decode sanitizes untrusted control/bidi scalars without failing HostSnapshotCatalog.decode.
        let hostID1 = UUID()
        let hostID2 = UUID()
        let rawCatalogJSON: [String: Any] = [
            "schemaVersion": 1,
            "generatedAt": sampledAt.timeIntervalSince1970 * 1000.0,
            "hosts": [
                [
                    "schemaVersion": 1,
                    "hostID": hostID1.uuidString,
                    "name": dirtyName,
                    "status": "connected",
                    "sampledAt": sampledAt.timeIntervalSince1970 * 1000.0,
                    "cpuPercent": 18.0,
                ],
                [
                    "schemaVersion": 1,
                    "hostID": hostID2.uuidString,
                    "name": "👨‍💻\u{202E} edge\u{0007}\u{FEFF}-02 🏳️‍🌈",
                    "status": "connected",
                    "sampledAt": sampledAt.timeIntervalSince1970 * 1000.0,
                    "cpuPercent": 42.0,
                ],
            ],
        ]
        let rawData = try JSONSerialization.data(withJSONObject: rawCatalogJSON)
        let decodedDirtyCatalog = try HostSnapshotCatalog.decode(rawData)
        XCTAssertTrue(decodedDirtyCatalog.isValid)
        XCTAssertEqual(decodedDirtyCatalog.hosts.count, 2)
        XCTAssertEqual(decodedDirtyCatalog.hosts[0].name, "node01")
        XCTAssertTrue(decodedDirtyCatalog.hosts[0].isValid)
        XCTAssertEqual(decodedDirtyCatalog.hosts[1].name, "👨‍💻 edge-02 🏳️‍🌈")
        XCTAssertTrue(decodedDirtyCatalog.hosts[1].isValid)
    }

    func testMobileAPIErrorMappingForATS_Timeout_Offline_And404() {
        let atsURLError = URLError(.appTransportSecurityRequiresSecureConnection)
        let atsNSError = NSError(domain: NSURLErrorDomain, code: -1022, userInfo: nil)
        XCTAssertEqual(MobileAPIError.fromTransportError(atsURLError), .insecureTransport)
        XCTAssertEqual(MobileAPIError.fromTransportError(atsNSError), .insecureTransport)
        XCTAssertEqual(
            MobileAPIError.insecureTransport.errorDescription,
            "服务器地址必须使用 HTTPS（局域网地址除外）。请改用 https:// 域名重新登录。"
        )

        XCTAssertEqual(MobileAPIError.fromTransportError(URLError(.timedOut)), .timeout)
        XCTAssertEqual(
            MobileAPIError.timeout.errorDescription,
            "连接服务器超时，请检查网络或服务器状态。"
        )

        XCTAssertEqual(MobileAPIError.fromTransportError(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(MobileAPIError.fromTransportError(URLError(.networkConnectionLost)), .offline)
        XCTAssertEqual(MobileAPIError.offline.errorDescription, "当前无网络连接。")

        XCTAssertEqual(MobileAPIError.fromHTTPResponse(statusCode: 404), .endpointMissing)
        XCTAssertEqual(MobileAPIError.fromHTTPResponse(statusCode: 404, serverErrorMessage: "api endpoint not found"), .endpointMissing)
        XCTAssertTrue(MobileAPIError.endpointMissing.errorDescription?.contains("服务端版本过旧，请升级 sshmon-server") == true)
        XCTAssertEqual(MobileAPIError.fromHTTPResponse(statusCode: 401), .unauthorized)
        XCTAssertEqual(MobileAPIError.fromHTTPResponse(statusCode: 500, serverErrorMessage: "db error"), .serverMessage("db error"))
        XCTAssertEqual(MobileAPIError.fromHTTPResponse(statusCode: 502), .httpStatus(502))
        XCTAssertNil(MobileAPIError.fromHTTPResponse(statusCode: 200))
    }

    func testServerAddressValidationRejectsPublicHTTPAllowsLANAndAutoPrependsHTTPS() {
        // Bare domain automatically prepends https://
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("api.sshmon.com"),
            .valid(normalizedURL: "https://api.sshmon.com", autoPrependedHTTPS: true)
        )
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("api.sshmon.com/sshmon/"),
            .valid(normalizedURL: "https://api.sshmon.com/sshmon", autoPrependedHTTPS: true)
        )

        // Explicit HTTPS accepted without prepending
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("https://api.sshmon.com/"),
            .valid(normalizedURL: "https://api.sshmon.com", autoPrependedHTTPS: false)
        )

        // Private LAN / mDNS / Tailscale HTTP allowed
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("http://192.168.1.20:8090"),
            .valid(normalizedURL: "http://192.168.1.20:8090", autoPrependedHTTPS: false)
        )
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("http://mac.local:8090"),
            .valid(normalizedURL: "http://mac.local:8090", autoPrependedHTTPS: false)
        )
        XCTAssertEqual(
            HostSnapshotEndpoint.validateServerAddress("http://100.64.0.1:8090"),
            .valid(normalizedURL: "http://100.64.0.1:8090", autoPrependedHTTPS: false)
        )

        // Public HTTP rejected with Chinese reason
        let publicIPResult = HostSnapshotEndpoint.validateServerAddress("http://203.0.113.10:8090")
        XCTAssertFalse(publicIPResult.isValid)
        XCTAssertTrue(publicIPResult.errorReason?.contains("HTTPS") == true)

        let publicDomainResult = HostSnapshotEndpoint.validateServerAddress("http://api.sshmon.com")
        XCTAssertFalse(publicDomainResult.isValid)
        XCTAssertTrue(publicDomainResult.errorReason?.contains("HTTPS") == true)

        XCTAssertEqual(HostSnapshotEndpoint.validateServerAddress("   "), .empty)

        // Insecure saved address detector
        XCTAssertTrue(HostSnapshotEndpoint.isInsecurePublicHTTP("http://203.0.113.10:8090"))
        XCTAssertTrue(HostSnapshotEndpoint.isInsecurePublicHTTP("http://api.sshmon.com"))
        XCTAssertFalse(HostSnapshotEndpoint.isInsecurePublicHTTP("https://api.sshmon.com"))
        XCTAssertFalse(HostSnapshotEndpoint.isInsecurePublicHTTP("http://192.168.1.20:8090"))
        XCTAssertFalse(HostSnapshotEndpoint.isInsecurePublicHTTP("http://mac.local:8090"))
        XCTAssertTrue(HostSnapshotEndpoint.isEncrypted("https://api.sshmon.com"))
        XCTAssertFalse(HostSnapshotEndpoint.isEncrypted("http://203.0.113.10:8090"))
    }

    func testFleetPollingPolicyVisibilityToIntervalMapping() {
        XCTAssertEqual(FleetPollingPolicy.pollingInterval(for: .fleetOrDetailVisible), 3.0)
        XCTAssertEqual(FleetPollingPolicy.pollingInterval(for: .otherTabVisible), 15.0)
        XCTAssertNil(FleetPollingPolicy.pollingInterval(for: .background))

        XCTAssertEqual(
            FleetPollingPolicy.resolveVisibility(isSceneActive: true, isFleetTabSelected: true, isHostDetailVisible: false),
            .fleetOrDetailVisible
        )
        XCTAssertEqual(
            FleetPollingPolicy.resolveVisibility(isSceneActive: true, isFleetTabSelected: false, isHostDetailVisible: true),
            .fleetOrDetailVisible
        )
        XCTAssertEqual(
            FleetPollingPolicy.resolveVisibility(isSceneActive: true, isFleetTabSelected: false, isHostDetailVisible: false),
            .otherTabVisible
        )
        XCTAssertEqual(
            FleetPollingPolicy.resolveVisibility(isSceneActive: true, isFleetTabSelected: true, isHostDetailVisible: false, isTerminalFullScreen: true),
            .otherTabVisible
        )
        XCTAssertEqual(
            FleetPollingPolicy.resolveVisibility(isSceneActive: false, isFleetTabSelected: true, isHostDetailVisible: true),
            .background
        )
    }

    func testMotionPolicyReturnsFadeWhenReduceMotionEnabled() {
        XCTAssertEqual(MotionPolicy.resolve(.select, reduceMotion: false), .standard(.select))
        XCTAssertEqual(MotionPolicy.resolve(.content, reduceMotion: false), .standard(.content))
        XCTAssertEqual(MotionPolicy.resolve(.drawIn, reduceMotion: false), .standard(.drawIn))

        // When Reduce Motion is enabled, motionAware degrades to a 0.2s fade (or disabled when requested)
        XCTAssertEqual(MotionPolicy.resolve(.select, reduceMotion: true), .reducedFade(duration: 0.2))
        XCTAssertEqual(MotionPolicy.resolve(.content, reduceMotion: true), .reducedFade(duration: 0.2))
        XCTAssertEqual(MotionPolicy.resolve(.press, reduceMotion: true), .reducedFade(duration: 0.2))
        XCTAssertEqual(MotionPolicy.resolve(.drawIn, reduceMotion: true, fallbackToFade: false), .disabled)
    }

    func testAlertTimeFormatTodayYesterdayWeekdayAndOlder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))

        // Thursday, 2026-11-26 12:03:00 +0800
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 26, hour: 12, minute: 3)))

        let sameDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 26, hour: 9, minute: 5)))
        XCTAssertTrue(AlertTimeFormat.isToday(sameDay, now: now, calendar: calendar))
        XCTAssertEqual(AlertTimeFormat.label(for: sameDay, now: now, calendar: calendar), "09:05")

        let yesterday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 21, minute: 40)))
        XCTAssertFalse(AlertTimeFormat.isToday(yesterday, now: now, calendar: calendar))
        XCTAssertEqual(AlertTimeFormat.label(for: yesterday, now: now, calendar: calendar), "昨天")

        // 3 days earlier -> Monday (2026-11-23)
        let monday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 14, minute: 0)))
        XCTAssertEqual(AlertTimeFormat.label(for: monday, now: now, calendar: calendar), "周一")

        // 6 days earlier -> Friday (2026-11-20)
        let friday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 18, minute: 30)))
        XCTAssertEqual(AlertTimeFormat.label(for: friday, now: now, calendar: calendar), "周五")

        // 7 days earlier -> M月d日 (2026-11-19)
        let lastWeek = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 10, minute: 0)))
        XCTAssertEqual(AlertTimeFormat.label(for: lastWeek, now: now, calendar: calendar), "11月19日")

        // Earlier month -> M月d日
        let earlier = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 8, minute: 0)))
        XCTAssertEqual(AlertTimeFormat.label(for: earlier, now: now, calendar: calendar), "3月4日")
    }

    func testMobilePeerRoutePolicyRoutesHostSSHMetricsToPeerMetricsAndUpgradesDirectPeers() {
        // Sandboxed MAS peer (allowHostPTY=false, allowHostMetrics=true, canUseHostSSH=true):
        // Monitoring MUST use Mesh PEER_METRICS (`meshPeer`), while terminal continues using `meshHostSSH`.
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .metrics, liveAllowHostPTY: false, liveAllowHostMetrics: true),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .terminal, liveAllowHostPTY: false, liveAllowHostMetrics: true),
            .meshHostSSH
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .metrics, allowHostPTY: false, allowHostMetrics: true, canUseHostSSH: true),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .terminal, allowHostPTY: false, allowHostMetrics: true, canUseHostSSH: true),
            .meshHostSSH
        )

        // Peer with metrics disabled (allowHostMetrics=false, allowHostPTY=false, canUseHostSSH=true):
        // Monitoring MUST NOT fall back to running Linux `/proc/stat` scripts over `HOST_SSH`.
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .metrics, liveAllowHostPTY: false, liveAllowHostMetrics: false),
            .unavailable
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .metrics, allowHostPTY: false, allowHostMetrics: false, canUseHostSSH: true),
            .unavailable
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .terminal, allowHostPTY: false, allowHostMetrics: false, canUseHostSSH: true),
            .meshHostSSH
        )

        // Direct Developer ID macOS peer (`allowHostPTY == true`):
        // Both live peers and previously saved HOST_SSH entries connect cleanly via zero-SSHD `meshPeer`.
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .metrics, liveAllowHostPTY: true, liveAllowHostMetrics: true),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .terminal, liveAllowHostPTY: true, liveAllowHostMetrics: true),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .metrics, allowHostPTY: true, allowHostMetrics: true, canUseHostSSH: true),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveLivePeer(purpose: .terminal, allowHostPTY: true, allowHostMetrics: true, canUseHostSSH: true),
            .meshPeer
        )

        // Offline/unseen saved HOST_SSH peer: metrics still targets `meshPeer`, terminal keeps `meshHostSSH`.
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .metrics, liveAllowHostPTY: nil, liveAllowHostMetrics: nil),
            .meshPeer
        )
        XCTAssertEqual(
            MobilePeerRoutePolicy.resolveSavedHostSSHPeer(purpose: .terminal, liveAllowHostPTY: nil, liveAllowHostMetrics: nil),
            .meshHostSSH
        )

        // Collector transport defense-in-depth guard:
        XCTAssertTrue(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "mesh_host_ssh", peerNodeID: "node-mac"))
        XCTAssertTrue(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "mesh_peer", peerNodeID: "node-mac"))
        XCTAssertFalse(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "mesh_host_ssh", peerNodeID: "   "))
        XCTAssertFalse(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "mesh_subnet", peerNodeID: "node-gw"))
        XCTAssertFalse(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "direct", peerNodeID: nil))
        XCTAssertFalse(MobilePeerRoutePolicy.shouldUsePeerMetricsCollector(transportRawValue: "jump", peerNodeID: nil))
    }
}
