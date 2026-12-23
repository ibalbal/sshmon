import Foundation
import XCTest
@testable import SSHMonShared

final class AirTTYDataRootTests: XCTestCase {
    func testHostRejectsNonTemporaryRoot() {
        for path in ["/", "/tmp", "/tmp/../Users/example/Library/Application Support/AirTTY"] {
            XCTAssertThrowsError(try AirTTYDataPaths.resolve(
                environment: [AirTTYDataPaths.rootOverrideKey: path], isXCTestHost: true,
                homeDirectory: "/Users/example", uid: 501
            )) { XCTAssertEqual($0 as? AirTTYDataPaths.ResolutionError, .unsafeTestRoot) }
        }
    }

    func testIndependentMemorySuites() {
        let first = AirTTYDataRoot.memory()
        let second = AirTTYDataRoot.memory()
        first.defaults.set(true, forKey: "flag")
        XCTAssertTrue(first.defaults.bool(forKey: "flag"))
        XCTAssertNil(second.defaults.object(forKey: "flag"))
        XCTAssertNil(first.persistenceDirectory)
    }

    func testOverridePersistsOnlyUnderInjectedDirectory() throws {
        let directory = AirTTYDataPaths.current().directory.appendingPathComponent(UUID().uuidString)
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: directory)) }
        let first = try AirTTYPreferences(directory: directory)
        first.set(["en"], forKey: "AppleLanguages")
        let reopened = try AirTTYPreferences(directory: directory)
        XCTAssertEqual(reopened.stringArray(forKey: "AppleLanguages"), ["en"])
        reopened.removeObject(forKey: "AppleLanguages")
        XCTAssertNil(try AirTTYPreferences(directory: directory).object(forKey: "AppleLanguages"))
    }
}
