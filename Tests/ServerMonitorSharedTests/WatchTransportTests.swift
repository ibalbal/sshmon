import Foundation
import XCTest
@testable import ServerMonitorShared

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
}
