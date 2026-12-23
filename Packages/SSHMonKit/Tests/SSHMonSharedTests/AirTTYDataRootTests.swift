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

    func testStorageNamespacesFollowTheRoot() {
        let first = AirTTYDataRoot.memory()
        let second = AirTTYDataRoot.memory()
        XCTAssertNotEqual(first.macCredentialService, second.macCredentialService)
        XCTAssertNotEqual(first.iosSecretService, second.iosSecretService)
        XCTAssertTrue(AirTTYDataRoot.process.macCredentialService.contains(".isolated."))
        XCTAssertTrue(AirTTYDataRoot.process.iosSecretService.contains(".isolated."))
        XCTAssertNil(first.snapshots.directory)
        XCTAssertFalse(first.snapshots.shared)
    }

    func testPersistentOverrideKeepsSnapshotsAndServiceNamesBoundToDirectory() {
        let paths = AirTTYDataPaths.current()
        let root = AirTTYDataRoot(paths: paths, defaults: .init(), persistenceDirectory: paths.directory)
        XCTAssertFalse(root.snapshots.shared)
        XCTAssertEqual(root.snapshots.directory, paths.directory.appendingPathComponent("Snapshots", isDirectory: true))
        XCTAssertEqual(root.macCredentialService, AirTTYDataRoot.process.macCredentialService)
        XCTAssertEqual(root.iosSecretService, AirTTYDataRoot.process.iosSecretService)
        let production = AirTTYDataRoot(
            paths: .init(directory: paths.directory, controlSocketPath: "", socketTier: .applicationSupport),
            defaults: .init(), persistenceDirectory: paths.directory
        )
        XCTAssertEqual(production.macCredentialService.split(separator: "."), ["com", "airtty", "mac", "credentials"])
        XCTAssertEqual(production.iosSecretService.split(separator: "."), ["com", "airtty", "ios", "secrets"])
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
