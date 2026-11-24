import Foundation
import XCTest
@testable import SSHMonShared

final class WatchTransportTests: XCTestCase {
    func testEndpointAllowsLoopbackLANmDNSTailscaleAndRejectsUnsafeURLs() throws {
        XCTAssertEqual(try WatchEndpoint.url(from: "http://mac.local:18765").absoluteString, "http://mac.local:18765/v1/snapshots")
        XCTAssertEqual(try WatchEndpoint.url(from: "https://monitor.example.com/").path, WatchCatalog.path)

        let allowedHTTPAddresses: [(input: String, expectedURL: String)] = [
            ("http://127.0.0.1:8090", "http://127.0.0.1:8090/v1/snapshots"),
            ("http://localhost:8090", "http://localhost:8090/v1/snapshots"),
            ("http://[::1]:8090", "http://[::1]:8090/v1/snapshots"),
            ("http://dev.localhost:8090", "http://dev.localhost:8090/v1/snapshots"),
            ("http://100.64.0.1:8090", "http://100.64.0.1:8090/v1/snapshots"),
            ("http://100.127.255.254:8090", "http://100.127.255.254:8090/v1/snapshots"),
        ]
        for entry in allowedHTTPAddresses {
            XCTAssertEqual(try WatchEndpoint.url(from: entry.input).absoluteString, entry.expectedURL, entry.input)
        }

        for host in ["10.0.0.1", "172.16.2.1", "172.31.255.1", "192.168.1.9"] {
            XCTAssertNoThrow(try WatchEndpoint.url(from: "http://\(host):18765"), host)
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
            XCTAssertThrowsError(try WatchEndpoint.url(from: address), address)
            XCTAssertThrowsError(try WatchEndpoint.normalizedBaseURL(from: address), address)
        }
    }

    func testEndpointNormalizationPreservesReverseProxySubpathAndDisplayHost() throws {
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/"), "https://mesh.example.com")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/v1/snapshots"), "https://mesh.example.com")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "http://192.168.1.20:8080/"), "http://192.168.1.20:8080")

        // Reverse-proxy subpath preservation & idempotent normalization
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try WatchEndpoint.url(from: "https://mesh.example.com/sshmon/").absoluteString, "https://mesh.example.com/sshmon/v1/snapshots")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/v1/snapshots"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/sshmon/v1/snapshots/"), "https://mesh.example.com/sshmon")
        XCTAssertEqual(try WatchEndpoint.url(from: "https://mesh.example.com/sshmon/v1/snapshots").absoluteString, "https://mesh.example.com/sshmon/v1/snapshots")

        XCTAssertEqual(WatchEndpoint.displayHost(from: "https://mesh.example.com"), "mesh.example.com")
        XCTAssertEqual(WatchEndpoint.displayHost(from: "https://mesh.example.com:8443/sshmon"), "mesh.example.com:8443")
    }

    func testCatalogRoundTripPreservesMissingReadingsAndRejectsInvalidCatalogs() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let host = HostSnapshot(hostID: UUID(), name: "生产机", status: .disconnected, sampledAt: date, cpuPercent: 0)
        let catalog = WatchCatalog(hosts: [host], generatedAt: date)
        let decoded = try WatchCatalog.decode(catalog.encoded())
        XCTAssertEqual(decoded, catalog)
        XCTAssertEqual(decoded.hosts[0].cpuPercent, 0)
        XCTAssertNil(decoded.hosts[0].memoryPercent)
        XCTAssertTrue(decoded.hosts[0].isStale(at: date))
        XCTAssertThrowsError(try WatchCatalog(hosts: [host, host]).encoded())
        var invalid = catalog
        invalid.schemaVersion = 2
        XCTAssertThrowsError(try invalid.encoded())
        var hostInvalid = host
        hostInvalid.cpuPercent = 101
        XCTAssertThrowsError(try WatchCatalog(hosts: [hostInvalid]).encoded())
        XCTAssertThrowsError(try WatchCatalog.decode(Data(repeating: 32, count: WatchCatalog.maximumBytes + 1)))
    }

    func testCatalogEncodedForWCSessionDeduplicatesAndTrimsSixtyHostsUnder52KB() throws {
        let baseDate = Date(timeIntervalSince1970: 1_731_945_000)
        var historyPoints: [SnapshotPoint] = []
        historyPoints.reserveCapacity(120)
        for step in 0..<120 {
            let pointDate = baseDate.addingTimeInterval(Double(step) * 5.0)
            let pointValue = Double((step * 7) % 100)
            historyPoints.append(SnapshotPoint(sampledAt: pointDate, value: pointValue))
        }

        var uniqueHosts: [HostSnapshot] = []
        uniqueHosts.reserveCapacity(60)
        let hostSampledAt = baseDate.addingTimeInterval(595)
        for index in 0..<60 {
            let cpu = Double((index * 3) % 95) + 1.5
            let mem = Double((index * 5) % 90) + 5.0
            let temp = 42.0 + Double(index % 20)
            let rx = Double(index + 1) * 12_500.0
            let tx = Double(index + 1) * 8_400.0
            let disk = Double((index * 2) % 85) + 10.0
            uniqueHosts.append(HostSnapshot(
                hostID: UUID(),
                name: String(format: "cluster-node-%02d", index),
                status: .connected,
                sampledAt: hostSampledAt,
                cpuPercent: cpu,
                memoryPercent: mem,
                temperatureCelsius: temp,
                receiveBytesPerSecond: rx,
                sendBytesPerSecond: tx,
                diskPercent: disk,
                cpuHistory: historyPoints,
                memoryHistory: historyPoints
            ))
        }

        // Raw catalog of 60 full-history hosts far exceeds the 52 KB WCSession budget.
        let rawEncoded = try WatchCatalog(hosts: uniqueHosts, generatedAt: baseDate).encoded()
        XCTAssertGreaterThan(rawEncoded.count, WatchSyncContract.wcSessionMaximumCatalogBytes)

        // Append duplicate hostIDs with altered CPU readings to verify first-seen deduplication.
        var duplicateFirst = uniqueHosts[0]
        duplicateFirst.cpuPercent = 99.9
        var duplicateMiddle = uniqueHosts[29]
        duplicateMiddle.cpuPercent = 88.8
        let catalogWithDuplicates = WatchCatalog(
            hosts: uniqueHosts + [duplicateFirst, duplicateMiddle],
            generatedAt: baseDate
        )
        XCTAssertThrowsError(try catalogWithDuplicates.encoded())

        let wcData = try catalogWithDuplicates.encodedForWCSession()
        XCTAssertLessThanOrEqual(wcData.count, WatchSyncContract.wcSessionMaximumCatalogBytes)

        let decoded = try WatchCatalog.decode(wcData)
        XCTAssertTrue(decoded.isValid)
        XCTAssertEqual(decoded.generatedAt, baseDate)
        XCTAssertEqual(decoded.hosts.count, 60)

        for (original, restored) in zip(uniqueHosts, decoded.hosts) {
            XCTAssertEqual(restored.hostID, original.hostID)
            XCTAssertEqual(restored.name, original.name)
            XCTAssertEqual(restored.status, original.status)
            XCTAssertEqual(restored.sampledAt, original.sampledAt)
            XCTAssertEqual(restored.cpuPercent, original.cpuPercent)
            XCTAssertEqual(restored.memoryPercent, original.memoryPercent)
            XCTAssertEqual(restored.temperatureCelsius, original.temperatureCelsius)
            XCTAssertEqual(restored.receiveBytesPerSecond, original.receiveBytesPerSecond)
            XCTAssertEqual(restored.sendBytesPerSecond, original.sendBytesPerSecond)
            XCTAssertEqual(restored.diskPercent, original.diskPercent)
            XCTAssertEqual(restored.cpuHistory, Array(original.cpuHistory.suffix(restored.cpuHistory.count)))
            XCTAssertEqual(restored.memoryHistory, Array(original.memoryHistory.suffix(restored.memoryHistory.count)))
        }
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

        let emojiCatalogData = try WatchCatalog(hosts: [emojiHost], generatedAt: sampledAt).encoded()
        let decodedEmojiCatalog = try WatchCatalog.decode(emojiCatalogData)
        XCTAssertEqual(decodedEmojiCatalog.hosts.first?.name, emojiName)
        XCTAssertTrue(decodedEmojiCatalog.hosts[0].isValid)

        // Direct init sanitizes C0 control characters, newlines, and Bidi override characters.
        let dirtyName = "node\u{0007}\n\u{202E}01"
        let sanitizedInit = HostSnapshot(hostID: UUID(), name: dirtyName, status: .connected, sampledAt: sampledAt)
        XCTAssertEqual(sanitizedInit.name, "node01")
        XCTAssertTrue(sanitizedInit.isValid)

        // Raw JSON decode sanitizes untrusted control/bidi scalars without failing WatchCatalog.decode.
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
        let decodedDirtyCatalog = try WatchCatalog.decode(rawData)
        XCTAssertTrue(decodedDirtyCatalog.isValid)
        XCTAssertEqual(decodedDirtyCatalog.hosts.count, 2)
        XCTAssertEqual(decodedDirtyCatalog.hosts[0].name, "node01")
        XCTAssertTrue(decodedDirtyCatalog.hosts[0].isValid)
        XCTAssertEqual(decodedDirtyCatalog.hosts[1].name, "👨‍💻 edge-02 🏳️‍🌈")
        XCTAssertTrue(decodedDirtyCatalog.hosts[1].isValid)
    }

    func testBridgeRequiresExactlyOneValidBearerAndExactReadOnlyPath() {
        let token = String(repeating: "a", count: 48)
        func status(_ auth: String, start: String = "GET /v1/snapshots HTTP/1.1") -> Int {
            WatchBridgeRequest.status(header: Data("\(start)\r\nHost: mac.local\r\n\(auth)\r\n\r\n".utf8), token: token)
        }
        XCTAssertEqual(status("Authorization: Bearer \(token)"), 200)
        XCTAssertEqual(status("authorization: Bearer \(token)"), 200)
        XCTAssertEqual(status(""), 401)
        XCTAssertEqual(status("Authorization: Bearer wrong"), 401)
        XCTAssertEqual(status("Authorization: Bearer \(token)\r\nAuthorization: Bearer \(token)"), 401)
        XCTAssertEqual(status("Authorization: Bearer \(token)", start: "POST /v1/snapshots HTTP/1.1"), 405)
        XCTAssertEqual(status("Authorization: Bearer \(token)", start: "GET /v1/snapshots?token=secret HTTP/1.1"), 404)
        XCTAssertEqual(WatchBridgeRequest.status(header: Data(repeating: 32, count: 8_193), token: token), 400)
    }

    func testWatchSyncContractWireKeysRoundTripAndExplicitClearSemantics() throws {
        XCTAssertEqual(WatchSyncContract.serverURLKey, "serverURL")
        XCTAssertEqual(WatchSyncContract.watchTokenKey, "watchToken")
        XCTAssertEqual(WatchSyncContract.catalogDataKey, "catalogData")
        XCTAssertEqual(WatchSyncContract.syncedAtKey, "syncedAt")
        XCTAssertEqual(WatchSyncContract.explicitClearKey, "explicitClear")
        XCTAssertEqual(WatchSyncContract.authStateKey, "authState")
        XCTAssertEqual(WatchSyncContract.requestSyncMessage, ["action": "requestSync"])
        XCTAssertEqual(WatchSyncContract.widgetL1FreshnessInterval, 720)
        XCTAssertEqual(WatchSyncContract.requestTimeoutSeconds, 6.0)
        XCTAssertEqual(WatchSyncContract.wcSessionMaximumCatalogBytes, 52_000)

        let syncedMillis: Double = 1_731_945_598_000
        let syncedDate = Date(timeIntervalSince1970: syncedMillis / 1000.0)
        let host = HostSnapshot(
            hostID: UUID(),
            name: "prod-api-01",
            status: .connected,
            sampledAt: syncedDate,
            cpuPercent: 31.5,
            memoryPercent: 64.0,
            diskPercent: 48.0
        )
        let catalog = WatchCatalog(hosts: [host], generatedAt: syncedDate)
        let emptyCatalog = WatchCatalog(hosts: [], generatedAt: syncedDate)
        let scopedToken = "smw_" + String(repeating: "a1b2c3", count: 8)

        // 1. Authenticated round-trip via makePayloadDictionary -> parse
        let authDict = try XCTUnwrap(WatchSyncContract.makePayloadDictionary(
            serverURL: "https://mesh.example.com/sshmon/",
            watchToken: scopedToken,
            catalog: catalog,
            explicitClear: false,
            authState: .authenticated,
            syncedAt: syncedDate
        ))
        let parsedAuth = WatchSyncContract.parse(authDict)
        XCTAssertEqual(parsedAuth.serverURL, "https://mesh.example.com/sshmon")
        XCTAssertNil(parsedAuth.rejectedServerURL)
        XCTAssertEqual(parsedAuth.watchToken, scopedToken)
        XCTAssertEqual(parsedAuth.catalog, catalog)
        XCTAssertEqual(parsedAuth.syncedAt, syncedDate)
        XCTAssertFalse(parsedAuth.explicitClear)
        XCTAssertFalse(parsedAuth.isExplicitClear)
        XCTAssertEqual(parsedAuth.authState, .authenticated)
        XCTAssertTrue(parsedAuth.hasMeaningfulContent)

        // 2. Local-only round-trip via makePayloadDictionary -> parse
        let localDict = try XCTUnwrap(WatchSyncContract.makePayloadDictionary(
            serverURL: "",
            watchToken: "",
            catalog: catalog,
            explicitClear: false,
            authState: .localOnly,
            syncedAt: syncedDate
        ))
        let parsedLocal = WatchSyncContract.parse(localDict)
        XCTAssertEqual(parsedLocal.serverURL, "")
        XCTAssertEqual(parsedLocal.watchToken, "")
        XCTAssertEqual(parsedLocal.catalog, catalog)
        XCTAssertFalse(parsedLocal.isExplicitClear)
        XCTAssertEqual(parsedLocal.authState, .localOnly)
        XCTAssertTrue(parsedLocal.hasMeaningfulContent)

        // 3. Non-explicit clear (explicitClear: false) with 0 hosts & empty credentials MUST NOT trigger isExplicitClear
        let zeroHostDict = try XCTUnwrap(WatchSyncContract.makePayloadDictionary(
            serverURL: "",
            watchToken: "",
            catalog: emptyCatalog,
            explicitClear: false,
            authState: nil,
            syncedAt: syncedDate
        ))
        let parsedZeroHost = WatchSyncContract.parse(zeroHostDict)
        XCTAssertEqual(parsedZeroHost.serverURL, "")
        XCTAssertEqual(parsedZeroHost.watchToken, "")
        XCTAssertEqual(parsedZeroHost.catalog?.hosts.count, 0)
        XCTAssertFalse(parsedZeroHost.explicitClear)
        XCTAssertFalse(parsedZeroHost.isExplicitClear)
        XCTAssertTrue(parsedZeroHost.hasMeaningfulContent)

        // Omitted explicitClear key with 0 hosts also defaults to isExplicitClear == false
        let rawZeroHost = WatchSyncContract.parse([
            "serverURL": "",
            "watchToken": "",
            "catalogData": try emptyCatalog.encoded(),
            "syncedAt": syncedMillis,
        ])
        XCTAssertFalse(rawZeroHost.isExplicitClear)
        XCTAssertTrue(rawZeroHost.hasMeaningfulContent)

        // 4. Explicit logout (explicitClear: true, authState: .unauthenticated) sets isExplicitClear == true
        let logoutDict = try XCTUnwrap(WatchSyncContract.makePayloadDictionary(
            serverURL: "",
            watchToken: "",
            catalog: emptyCatalog,
            explicitClear: true,
            authState: .unauthenticated,
            syncedAt: syncedDate
        ))
        let parsedLogout = WatchSyncContract.parse(logoutDict)
        XCTAssertTrue(parsedLogout.explicitClear)
        XCTAssertTrue(parsedLogout.isExplicitClear)
        XCTAssertEqual(parsedLogout.authState, .unauthenticated)
        XCTAssertTrue(parsedLogout.hasMeaningfulContent)

        // NSNumber bridging compatibility for explicitClear
        let nsNumberClear = WatchSyncContract.parse([
            "explicitClear": NSNumber(value: true),
            "authState": "unauthenticated",
        ])
        XCTAssertTrue(nsNumberClear.isExplicitClear)
        XCTAssertEqual(nsNumberClear.authState, .unauthenticated)

        // 5. Reject plaintext public HTTP serverURL (populating rejectedServerURL) and malformed tokens
        let rejected = WatchSyncContract.parse([
            "serverURL": "http://mesh.example.com",
            "watchToken": "bad token with spaces",
        ])
        XCTAssertNil(rejected.serverURL)
        XCTAssertEqual(rejected.rejectedServerURL, "http://mesh.example.com")
        XCTAssertNil(rejected.watchToken)
        XCTAssertFalse(rejected.isExplicitClear)
        XCTAssertTrue(rejected.hasMeaningfulContent)
    }

    func testUnifiedComplicationHostIDAndLegacyCompatibility() {
        let id = UUID()
        XCTAssertEqual(WatchSyncContract.parseComplicationHostID(id.uuidString), id)
        XCTAssertEqual(WatchSyncContract.parseComplicationHostID(id.uuidString.lowercased()), id)
        XCTAssertEqual(WatchSyncContract.parseComplicationHostID("mac:\(id.uuidString)"), id)
        XCTAssertEqual(WatchSyncContract.parseComplicationHostID("server:\(id.uuidString)"), id)
        XCTAssertNil(WatchSyncContract.parseComplicationHostID("other:\(id.uuidString)"))
        XCTAssertNil(WatchSyncContract.parseComplicationHostID("mac:not-a-uuid"))
        XCTAssertNil(WatchSyncContract.parseComplicationHostID(""))
    }

    func testWidgetL1CacheFreshnessWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(WatchSyncContract.isFreshWidgetCache(hasCatalog: true, updatedAt: now.addingTimeInterval(-300), now: now))
        XCTAssertTrue(WatchSyncContract.isFreshWidgetCache(hasCatalog: true, updatedAt: now.addingTimeInterval(-720), now: now))
        XCTAssertFalse(WatchSyncContract.isFreshWidgetCache(hasCatalog: true, updatedAt: now.addingTimeInterval(-721), now: now))
        XCTAssertFalse(WatchSyncContract.isFreshWidgetCache(hasCatalog: false, updatedAt: now, now: now))
        XCTAssertFalse(WatchSyncContract.isFreshWidgetCache(hasCatalog: true, updatedAt: nil, now: now))

        // Delayed applicationContext delivery keeps original syncedAt so stale L1 pushes trigger L2 fallback.
        let staleSyncedAt = now.addingTimeInterval(-1_800)
        let effective = WatchSyncContract.effectiveCacheTimestamp(syncedAt: staleSyncedAt, catalogGeneratedAt: staleSyncedAt, receivedAt: now)
        XCTAssertEqual(effective, staleSyncedAt)
        XCTAssertFalse(WatchSyncContract.isFreshWidgetCache(hasCatalog: true, updatedAt: effective, now: now))
    }

    func testWatchLinkDiagnosticsFormattingAndErrorRecording() {
        let ts = Date(timeIntervalSince1970: 1_731_945_600)
        let wcErr = NSError(domain: "WCErrorDomain", code: 7018, userInfo: [NSLocalizedDescriptionKey: "Companion app not installed"])
        let iosDiag = WatchLinkDiagnostics(
            platform: .ios,
            activationState: .activated,
            isPaired: true,
            isWatchAppInstalled: true,
            isReachable: false,
            isComplicationEnabled: true,
            bundleID: "com.sshmon.ios",
            outstandingUserInfoTransfers: 2,
            lastContextSentAt: ts,
            lastComplicationSentAt: ts,
            lastError: WatchLinkDiagnostics.RecordedError(error: wcErr, recordedAt: ts)
        )
        let iosReport = iosDiag.formattedReport()
        XCTAssertTrue(iosReport.contains("activationState: 已激活 (activated)"))
        XCTAssertTrue(iosReport.contains("isPaired: 是 (true)"))
        XCTAssertTrue(iosReport.contains("isWatchAppInstalled: 是 (true)"))
        XCTAssertTrue(iosReport.contains("isComplicationEnabled: 是 (true)"))
        XCTAssertTrue(iosReport.contains("isReachable: 否 (false)"))
        XCTAssertTrue(iosReport.contains("bundleID: com.sshmon.ios"))
        XCTAssertTrue(iosReport.contains("outstandingUserInfoTransfers: 2"))
        XCTAssertTrue(iosReport.contains("WCErrorDomain (7018): Companion app not installed"))

        let watchDiag = WatchLinkDiagnostics(
            platform: .watch,
            activationState: .activated,
            isCompanionAppInstalled: true,
            isReachable: true,
            bundleID: "com.sshmon.ios.watchkitapp",
            companionBundleID: "com.sshmon.ios",
            outstandingUserInfoTransfers: 0,
            lastContextReceivedAt: ts,
            lastMessageSentAt: ts,
            lastMessageReceivedAt: ts
        )
        let watchReport = watchDiag.formattedReport()
        XCTAssertTrue(watchReport.contains("isCompanionAppInstalled: 是 (true)"))
        XCTAssertTrue(watchReport.contains("companionBundleID: com.sshmon.ios"))
        XCTAssertTrue(watchReport.contains("lastWCError: 无"))
    }

    func testLightReplyStaysUnder48KBAndMonotonicIngestGateHandlesDisconnectAndCatalogUpgrade() {
        let t0 = Date(timeIntervalSince1970: 1_731_950_000)
        let scopedToken = "smw_" + String(repeating: "f0e1d2", count: 8)
        let reply = WatchSyncContract.makeReplyDictionary(
            serverURL: "https://mesh.example.com",
            watchToken: scopedToken,
            explicitClear: false,
            authState: .authenticated,
            syncedAt: t0
        )
        XCTAssertNil(reply[WatchSyncContract.catalogDataKey])
        let byteSize = WatchSyncContract.serializedSizeBytes(reply)
        XCTAssertGreaterThan(byteSize, 0)
        XCTAssertLessThan(byteSize, WatchSyncContract.wcReplyMaximumBytes)

        let parsedReply = WatchSyncContract.parse(reply)
        XCTAssertEqual(parsedReply.serverURL, "https://mesh.example.com")
        XCTAssertEqual(parsedReply.watchToken, scopedToken)
        XCTAssertNil(parsedReply.catalog)
        XCTAssertEqual(parsedReply.syncedAt, t0)

        // 1. Light reply arrives first at t0 (no catalog) -> accepted
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                parsedReply,
                disconnectedAt: nil,
                lastSyncedAt: nil,
                lastSyncedHadCatalog: false,
                isConfigured: false
            ),
            .applyState
        )

        // 2. Full applicationContext with the SAME syncedAt (t0) arrives shortly after WITH catalog -> accepted (C5 upgrade!)
        let host = HostSnapshot(hostID: UUID(), name: "edge-01", status: .connected, sampledAt: t0, cpuPercent: 19)
        var fullPayload = parsedReply
        fullPayload.catalog = WatchCatalog(hosts: [host], generatedAt: t0)
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                fullPayload,
                disconnectedAt: nil,
                lastSyncedAt: t0,
                lastSyncedHadCatalog: false,
                isConfigured: true
            ),
            .applyState
        )

        // 3. Re-delivering the exact same full context when catalog is already stored -> ignored as duplicate
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                fullPayload,
                disconnectedAt: nil,
                lastSyncedAt: t0,
                lastSyncedHadCatalog: true,
                isConfigured: true
            ),
            .ignoreDuplicate
        )

        // 4. Out-of-order older payload (t0 - 5s) -> ignored
        var olderPayload = fullPayload
        olderPayload.syncedAt = t0.addingTimeInterval(-5)
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                olderPayload,
                disconnectedAt: nil,
                lastSyncedAt: t0,
                lastSyncedHadCatalog: true,
                isConfigured: true
            ),
            .ignoreStaleTimestamp
        )

        // 5. User disconnects on watch at t0 + 10s: old context (t0) is ignored, newer push (t0 + 20s) auto-recovers (C6)
        let disconnectAt = t0.addingTimeInterval(10)
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                fullPayload,
                disconnectedAt: disconnectAt,
                lastSyncedAt: nil,
                lastSyncedHadCatalog: false,
                isConfigured: false
            ),
            .ignoreBeforeDisconnect
        )
        var newerPayload = fullPayload
        newerPayload.syncedAt = t0.addingTimeInterval(20)
        XCTAssertEqual(
            WatchSyncContract.evaluateIngest(
                newerPayload,
                disconnectedAt: disconnectAt,
                lastSyncedAt: nil,
                lastSyncedHadCatalog: false,
                isConfigured: false
            ),
            .applyState
        )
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
            WatchEndpoint.validateServerAddress("api.sshmon.com"),
            .valid(normalizedURL: "https://api.sshmon.com", autoPrependedHTTPS: true)
        )
        XCTAssertEqual(
            WatchEndpoint.validateServerAddress("api.sshmon.com/sshmon/"),
            .valid(normalizedURL: "https://api.sshmon.com/sshmon", autoPrependedHTTPS: true)
        )

        // Explicit HTTPS accepted without prepending
        XCTAssertEqual(
            WatchEndpoint.validateServerAddress("https://api.sshmon.com/"),
            .valid(normalizedURL: "https://api.sshmon.com", autoPrependedHTTPS: false)
        )

        // Private LAN / mDNS / Tailscale HTTP allowed
        XCTAssertEqual(
            WatchEndpoint.validateServerAddress("http://192.168.1.20:8090"),
            .valid(normalizedURL: "http://192.168.1.20:8090", autoPrependedHTTPS: false)
        )
        XCTAssertEqual(
            WatchEndpoint.validateServerAddress("http://mac.local:8090"),
            .valid(normalizedURL: "http://mac.local:8090", autoPrependedHTTPS: false)
        )
        XCTAssertEqual(
            WatchEndpoint.validateServerAddress("http://100.64.0.1:8090"),
            .valid(normalizedURL: "http://100.64.0.1:8090", autoPrependedHTTPS: false)
        )

        // Public HTTP rejected with Chinese reason
        let publicIPResult = WatchEndpoint.validateServerAddress("http://139.224.194.32:8090")
        XCTAssertFalse(publicIPResult.isValid)
        XCTAssertTrue(publicIPResult.errorReason?.contains("HTTPS") == true)

        let publicDomainResult = WatchEndpoint.validateServerAddress("http://api.sshmon.com")
        XCTAssertFalse(publicDomainResult.isValid)
        XCTAssertTrue(publicDomainResult.errorReason?.contains("HTTPS") == true)

        XCTAssertEqual(WatchEndpoint.validateServerAddress("   "), .empty)

        // Insecure saved address detector
        XCTAssertTrue(WatchEndpoint.isInsecurePublicHTTP("http://139.224.194.32:8090"))
        XCTAssertTrue(WatchEndpoint.isInsecurePublicHTTP("http://api.sshmon.com"))
        XCTAssertFalse(WatchEndpoint.isInsecurePublicHTTP("https://api.sshmon.com"))
        XCTAssertFalse(WatchEndpoint.isInsecurePublicHTTP("http://192.168.1.20:8090"))
        XCTAssertFalse(WatchEndpoint.isInsecurePublicHTTP("http://mac.local:8090"))
        XCTAssertTrue(WatchEndpoint.isEncrypted("https://api.sshmon.com"))
        XCTAssertFalse(WatchEndpoint.isEncrypted("http://139.224.194.32:8090"))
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

    func testReplyContextSyncedAtEncodingParsingAndLegacyCompatibility() {
        let t0 = Date(timeIntervalSince1970: 1_731_960_123.456)
        let scopedToken = "smw_" + String(repeating: "c3d4e5", count: 8)

        // New iOS reply with contextSyncedAt
        let replyWithCtx = WatchSyncContract.makeReplyDictionary(
            serverURL: "https://api.sshmon.com",
            watchToken: scopedToken,
            explicitClear: false,
            authState: .authenticated,
            syncedAt: t0,
            contextSyncedAt: t0
        )
        XCTAssertEqual(WatchSyncContract.contextSyncedAtKey, "contextSyncedAt")
        XCTAssertNotNil(replyWithCtx[WatchSyncContract.contextSyncedAtKey])
        let parsedWithCtx = WatchSyncContract.parse(replyWithCtx)
        XCTAssertTrue(WatchSyncContract.timestampsMatch(parsedWithCtx.contextSyncedAt, t0))
        XCTAssertTrue(WatchSyncContract.timestampsMatch(parsedWithCtx.syncedAt, t0))
        XCTAssertEqual(parsedWithCtx.serverURL, "https://api.sshmon.com")
        XCTAssertEqual(parsedWithCtx.watchToken, scopedToken)

        // Backward compatibility: legacy iOS reply omitting contextSyncedAt still parses cleanly
        let legacyReply = WatchSyncContract.makeReplyDictionary(
            serverURL: "https://api.sshmon.com",
            watchToken: scopedToken,
            explicitClear: false,
            authState: .authenticated,
            syncedAt: t0
        )
        XCTAssertNil(legacyReply[WatchSyncContract.contextSyncedAtKey])
        let parsedLegacy = WatchSyncContract.parse(legacyReply)
        XCTAssertNil(parsedLegacy.contextSyncedAt)
        XCTAssertTrue(WatchSyncContract.timestampsMatch(parsedLegacy.syncedAt, t0))
        XCTAssertEqual(parsedLegacy.serverURL, "https://api.sshmon.com")

        // Watch foreground refresh gating (O3): 60s check, only pull when age >= widgetL1FreshnessInterval / 2 (6 min)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(WatchSyncContract.watchForegroundCheckInterval, 60.0)
        XCTAssertEqual(WatchSyncContract.watchForegroundRefreshThreshold, 360.0)
        XCTAssertTrue(WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: nil, now: now))
        XCTAssertFalse(WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: now.addingTimeInterval(-300), now: now))
        XCTAssertFalse(WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: now.addingTimeInterval(-359), now: now))
        XCTAssertTrue(WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: now.addingTimeInterval(-360), now: now))
        XCTAssertTrue(WatchSyncContract.shouldRefreshInForeground(lastUpdatedAt: now.addingTimeInterval(-600), now: now))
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
}
