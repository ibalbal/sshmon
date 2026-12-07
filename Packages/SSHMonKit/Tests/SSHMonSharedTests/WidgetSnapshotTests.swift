import Foundation
import XCTest
@testable import SSHMonShared

final class WidgetSnapshotTests: XCTestCase {
    func testDeepLinksRejectConnectionParametersAndMalformedPaths() {
        let id = UUID()
        XCTAssertEqual(WidgetSnapshotContract.hostURL(id).scheme, BrandConstants.urlScheme)
        XCTAssertEqual(WidgetSnapshotContract.hostID(from: WidgetSnapshotContract.hostURL(id)), id)
        for value in ["airtty://host/\(id)?connect=true", "airtty://host/\(id)#x",
                      "airtty://user@host/\(id)", "airtty://host:22/\(id)",
                      "airtty://host/\(id)/", "airtty://host//\(id)",
                      "airtty://connect/\(id)", "https://host/\(id)",
                      "sshmon://host/\(id)", "airtty://host/no"] {
            XCTAssertNil(WidgetSnapshotContract.hostID(from: URL(string: value)!))
        }
    }

    func testReaderPreservesMissingValuesAndIgnoresBadNeighbors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), date = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = HostSnapshot(hostID: id, name: "prod", status: .connected, sampledAt: date, cpuPercent: 12)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let path = directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
        try encoder.encode(snapshot).write(to: path)
        try Data("incomplete".utf8).write(to: directory.appendingPathComponent(UUID().uuidString.lowercased() + ".json"))
        let reader = WidgetSnapshotReader(directory: directory)
        XCTAssertEqual(try reader.catalog(), [snapshot])
        XCTAssertNil(try reader.read(hostID: id).temperatureCelsius)
        XCTAssertTrue(snapshot.isStale(at: date.addingTimeInterval(91), maximumAge: WidgetSnapshotContract.maximumAge))
        XCTAssertFalse(snapshot.isStale(at: date.addingTimeInterval(89), maximumAge: WidgetSnapshotContract.maximumAge))
        let other = UUID()
        try encoder.encode(snapshot).write(to: directory.appendingPathComponent(other.uuidString.lowercased() + ".json"))
        XCTAssertThrowsError(try reader.read(hostID: other))
        try Data(repeating: 0x20, count: WidgetSnapshotContract.maximumBytes + 1).write(to: path)
        XCTAssertThrowsError(try reader.read(hostID: id))
    }

    func testReaderRejectsSymlinkAndUnknownSchema() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), destination = root.appendingPathComponent("target")
        var value = HostSnapshot(hostID: id, name: "test", status: .disconnected, sampledAt: nil)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(value).write(to: destination)
        let source = root.appendingPathComponent(id.uuidString.lowercased() + ".json")
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: destination)
        XCTAssertThrowsError(try WidgetSnapshotReader(directory: root).read(hostID: id))
        try FileManager.default.removeItem(at: source)
        value.schemaVersion = 999
        try encoder.encode(value).write(to: source)
        XCTAssertEqual(try WidgetSnapshotReader(directory: root).catalog(), [])
    }

    func testCurveKeepsMissingAndTimeGapsRatherThanDrawingZero() {
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        func point(_ offset: Double, _ value: Double?) -> SnapshotPoint { SnapshotPoint(sampledAt: end.addingTimeInterval(offset), value: value) }
        let points = [point(-90, 20), point(-20, 30), point(-19, nil), point(-18, 40), point(-17, 41), point(-3, 60), point(-2, 70), point(1, 50)]
        let segments = WidgetSnapshotContract.segments(points, endingAt: end)
        XCTAssertEqual(segments.map(\.count), [1, 2, 2])
        XCTAssertEqual(segments.flatMap { $0 }.compactMap(\.value), [30, 40, 41, 60, 70])
    }

    func testCustomWindowAndMaxGapJoinCloudFifteenSecondCadence() {
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        func point(_ offset: Double, _ value: Double?) -> SnapshotPoint { SnapshotPoint(sampledAt: end.addingTimeInterval(offset), value: value) }
        let cloudPoints = [point(-150, 24), point(-135, 28), point(-120, 31), point(-60, 50), point(-45, 54), point(-30, 52), point(-15, 49)]
        let segments = WidgetSnapshotContract.segments(cloudPoints, endingAt: end, window: 180, maxGap: 45)
        XCTAssertEqual(segments.map(\.count), [3, 4])
    }
}
