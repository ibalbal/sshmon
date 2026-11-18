import Foundation
import XCTest
@testable import SSHMonShared

final class WatchTransportTests: XCTestCase {
    func testEndpointRequiresTLSOutsideLANAndRejectsEmbeddedSecrets() throws {
        XCTAssertEqual(try WatchEndpoint.url(from: "http://mac.local:18765").absoluteString, "http://mac.local:18765/v1/snapshots")
        XCTAssertEqual(try WatchEndpoint.url(from: "https://monitor.example.com/").path, WatchCatalog.path)
        for host in ["10.0.0.1", "172.16.2.1", "172.31.255.1", "192.168.1.9"] {
            XCTAssertNoThrow(try WatchEndpoint.url(from: "http://\(host):18765"))
        }
        for address in ["http://example.com", "http://8.8.8.8", "http://172.32.1.1", "http://127.0.0.1",
                        "http://192.168.001.1", "http://192.168.1.999", "https://u:p@example.com",
                        "https://example.com?token=secret", "https://example.com/#token", "file:///tmp/test",
                        "https://example.com/other", "http://mac.local:0", "http://mac.local:99999"] {
            XCTAssertThrowsError(try WatchEndpoint.url(from: address), address)
        }
    }

    func testEndpointNormalizationAndDisplayHost() throws {
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/"), "https://mesh.example.com")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "https://mesh.example.com/v1/snapshots"), "https://mesh.example.com")
        XCTAssertEqual(try WatchEndpoint.normalizedBaseURL(from: "http://192.168.1.20:8080/"), "http://192.168.1.20:8080")
        XCTAssertEqual(WatchEndpoint.displayHost(from: "https://mesh.example.com"), "mesh.example.com")
        XCTAssertEqual(WatchEndpoint.displayHost(from: "https://mesh.example.com:8443"), "mesh.example.com:8443")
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

    func testWatchSyncContractWireKeysAndPayloadParsing() throws {
        XCTAssertEqual(WatchSyncContract.serverURLKey, "serverURL")
        XCTAssertEqual(WatchSyncContract.watchTokenKey, "watchToken")
        XCTAssertEqual(WatchSyncContract.catalogDataKey, "catalogData")
        XCTAssertEqual(WatchSyncContract.syncedAtKey, "syncedAt")
        XCTAssertEqual(WatchSyncContract.requestSyncMessage, ["action": "requestSync"])
        XCTAssertEqual(WatchSyncContract.widgetL1FreshnessInterval, 720)
        XCTAssertEqual(WatchSyncContract.requestTimeoutSeconds, 2.5)

        let syncedMillis: Double = 1_731_945_598_000
        let syncedDate = Date(timeIntervalSince1970: syncedMillis / 1000.0)
        let hostID = UUID()
        let host = HostSnapshot(hostID: hostID, name: "prod-api-01", status: .connected, sampledAt: syncedDate, cpuPercent: 31.5, memoryPercent: 64.0, diskPercent: 48.0)
        let catalog = WatchCatalog(hosts: [host], generatedAt: syncedDate)
        let catalogData = try catalog.encoded()
        let scopedToken = "smw_" + String(repeating: "a1b2c3", count: 8)

        let parsed = WatchSyncContract.parse([
            "serverURL": "https://mesh.example.com/",
            "watchToken": scopedToken,
            "catalogData": catalogData,
            "syncedAt": syncedMillis
        ])
        XCTAssertEqual(parsed.serverURL, "https://mesh.example.com")
        XCTAssertEqual(parsed.watchToken, scopedToken)
        XCTAssertEqual(parsed.catalog, catalog)
        XCTAssertEqual(parsed.syncedAt, syncedDate)
        XCTAssertFalse(parsed.isExplicitClear)
        XCTAssertTrue(parsed.hasMeaningfulContent)

        // Explicit logout clears credentials & cache when no hosts remain.
        let emptyCatalogData = try WatchCatalog(hosts: [], generatedAt: syncedDate).encoded()
        let loggedOut = WatchSyncContract.parse([
            "serverURL": "",
            "watchToken": "",
            "catalogData": emptyCatalogData,
            "syncedAt": syncedMillis
        ])
        XCTAssertTrue(loggedOut.isExplicitClear)

        // Local-only iPhone SSH hosts pushed without cloud login remain usable over Bluetooth.
        let localOnly = WatchSyncContract.parse([
            "serverURL": "",
            "watchToken": "",
            "catalogData": catalogData,
            "syncedAt": syncedMillis
        ])
        XCTAssertFalse(localOnly.isExplicitClear)
        XCTAssertEqual(localOnly.catalog?.hosts.count, 1)

        // Reject plaintext public HTTP serverURL and malformed tokens.
        let rejected = WatchSyncContract.parse([
            "serverURL": "http://mesh.example.com",
            "watchToken": "bad token with spaces"
        ])
        XCTAssertNil(rejected.serverURL)
        XCTAssertNil(rejected.watchToken)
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
}
