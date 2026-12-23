import XCTest
@testable import SSHMonShared

final class AirTTYDataPathsTests: XCTestCase {
    private func defaults(home: String, uid: UInt32 = 501) throws -> AirTTYDataPaths.Root {
        try AirTTYDataPaths.resolve(environment: [:], isXCTestHost: false, homeDirectory: home, uid: uid)
    }

    func testShortUsernameUsesApplicationSupportRunSocket() throws {
        let root = try defaults(home: "/Users/alice")
        XCTAssertEqual(root.socketTier, .applicationSupport)
        XCTAssertEqual(root.controlSocketPath, "/Users/alice/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(root.controlSocketPath.utf8.count, 58)
        XCTAssertEqual(root.directory.path, "/Users/alice/Library/Application Support/AirTTY")
        XCTAssertEqual(root.stateDirectory.path, "/Users/alice/Library/Application Support/AirTTY/mesh")
        XCTAssertEqual(root.inProcessStateDirectory.path, "/Users/alice/Library/Application Support/AirTTY/mesh-inproc")
        XCTAssertTrue(AirTTYDataPaths.fitsSunPath(root.controlSocketPath))
    }

    func testTrailingSlashesNormalizedWithoutDoubleSlash() throws {
        let normal = try defaults(home: "/Users/bob///")
        XCTAssertEqual(normal.controlSocketPath, "/Users/bob/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(normal.socketTier, .applicationSupport)

        let root = try defaults(home: "/", uid: 0)
        XCTAssertEqual(root.controlSocketPath, "/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(root.socketTier, .applicationSupport)
    }

    func testExactPrimaryBoundaryAnd104ByteSunPathGuard() throws {
        // Fixed overhead: "/Users/"(7) + "/Library/Application Support/"(29) + "AirTTY"(6) + "/run/c.sock"(11) = 53B.
        let res46 = try defaults(home: "/Users/\(String(repeating: "a", count: 46))")
        XCTAssertEqual(res46.socketTier, .applicationSupport)
        XCTAssertEqual(res46.controlSocketPath.utf8.count, 99)

        let user47 = String(repeating: "a", count: 47)
        let res47 = try defaults(home: "/Users/\(user47)")
        XCTAssertEqual(res47.socketTier, .caches)
        XCTAssertEqual(res47.controlSocketPath, "/Users/\(user47)/Library/Caches/AirTTY/c.sock")
        XCTAssertEqual(res47.controlSocketPath.utf8.count, 83)

        // 50-byte ASCII username -> 53 + 50 = 103B (104B with NUL) still fits, but < 100 falls back cleanly.
        let user50 = String(repeating: "u", count: 50)
        let primary50 = "/Users/\(user50)/Library/Application Support/AirTTY/run/c.sock"
        XCTAssertEqual(primary50.utf8.count, 103)
        XCTAssertTrue(AirTTYDataPaths.fitsSunPath(primary50))
        let res50 = try defaults(home: "/Users/\(user50)")
        XCTAssertEqual(res50.socketTier, .caches)
        XCTAssertEqual(res50.controlSocketPath.utf8.count, 86)

        // 51-byte ASCII username -> 104B without NUL (105B with NUL) exceeds sun_path.
        let primary51 = "/Users/\(String(repeating: "u", count: 51))/Library/Application Support/AirTTY/run/c.sock"
        XCTAssertEqual(primary51.utf8.count, 104)
        XCTAssertFalse(AirTTYDataPaths.fitsSunPath(primary51))
    }

    func testExactCachesToTemporaryFallbackBoundary() throws {
        // Fixed overhead: "/Users/"(7) + "/Library/Caches/"(16) + "AirTTY"(6) + "/c.sock"(7) = 36B.
        let res63 = try defaults(home: "/Users/\(String(repeating: "c", count: 63))", uid: 502)
        XCTAssertEqual(res63.socketTier, .caches)
        XCTAssertEqual(res63.controlSocketPath.utf8.count, 99)

        let res64 = try defaults(home: "/Users/\(String(repeating: "c", count: 64))", uid: 502)
        XCTAssertEqual(res64.socketTier, .temporary)
        XCTAssertEqual(res64.controlSocketPath, "/tmp/at-502/c.sock")
        XCTAssertTrue(AirTTYDataPaths.fitsSunPath(res64.controlSocketPath))
    }

    func testMultiByteUTF8UsernameCountsBytesNotCharacters() throws {
        // 15 CJK characters = 45 UTF-8 bytes -> 53 + 45 = 98B < 100B -> primary.
        let cjk15 = String(repeating: "测", count: 15)
        XCTAssertEqual(cjk15.utf8.count, 45)
        let res15 = try defaults(home: "/Users/\(cjk15)")
        XCTAssertEqual(res15.socketTier, .applicationSupport)
        XCTAssertEqual(res15.controlSocketPath.utf8.count, 98)

        // 16 CJK characters = 48 UTF-8 bytes -> 101B >= 100B -> Caches fallback, even though Character count is 16.
        let cjk16 = String(repeating: "测", count: 16)
        let res16 = try defaults(home: "/Users/\(cjk16)")
        XCTAssertEqual(res16.socketTier, .caches)
        XCTAssertEqual(res16.controlSocketPath.utf8.count, 84)

        // 22 CJK characters = 66 UTF-8 bytes -> Caches is 36 + 66 = 102B >= 100B -> /tmp/at-<uid>/c.sock.
        let res22 = try defaults(home: "/Users/\(String(repeating: "测", count: 22))", uid: 777)
        XCTAssertEqual(res22.socketTier, .temporary)
        XCTAssertEqual(res22.controlSocketPath, "/tmp/at-777/c.sock")
    }

    func testEmptyHomeIsRejectedAndNulNeverFits() {
        XCTAssertThrowsError(try defaults(home: "")) { error in
            XCTAssertEqual(error as? AirTTYDataPaths.ResolutionError, .noHomeDirectory)
        }
        XCTAssertFalse(AirTTYDataPaths.fitsSunPath(""))
        XCTAssertFalse(AirTTYDataPaths.fitsSunPath("/tmp/bad\0/c.sock"))
    }

    /// The override moves the whole root, the socket included.
    func testOverrideMovesTheRootAndTheSocket() throws {
        let root = try AirTTYDataPaths.resolve(
            environment: [AirTTYDataPaths.rootOverrideKey: "/tmp/airtty-run-1/"], isXCTestHost: true, homeDirectory: "/Users/alice", uid: 501
        )
        XCTAssertEqual(root.socketTier, .override)
        XCTAssertEqual(root.directory.path, "/tmp/airtty-run-1")
        XCTAssertEqual(root.controlSocketPath, "/tmp/airtty-run-1/run/c.sock")
        XCTAssertEqual(root.stateDirectory.path, "/tmp/airtty-run-1/mesh")
        XCTAssertEqual(root.file("workspace.sqlite").path, "/tmp/airtty-run-1/workspace.sqlite")
    }

    func testOverrideMustBeAbsoluteAndFitTheSocketAddress() {
        XCTAssertThrowsError(try AirTTYDataPaths.resolve(
            environment: [AirTTYDataPaths.rootOverrideKey: "relative/root"], isXCTestHost: true, homeDirectory: "/Users/alice", uid: 501
        )) { XCTAssertEqual($0 as? AirTTYDataPaths.ResolutionError, .relativeOverride("relative/root")) }
        let long = "/tmp/" + String(repeating: "x", count: 100)
        XCTAssertThrowsError(try AirTTYDataPaths.resolve(
            environment: [AirTTYDataPaths.rootOverrideKey: long], isXCTestHost: true, homeDirectory: "/Users/alice", uid: 501
        )) { XCTAssertEqual($0 as? AirTTYDataPaths.ResolutionError, .overrideSocketTooLong(long + "/run/c.sock")) }
    }

    /// An XCTest host without the override is refused; it never falls back to the user's root.
    func testXCTestHostWithoutOverrideIsRefused() {
        XCTAssertThrowsError(try AirTTYDataPaths.resolve(
            environment: [:], isXCTestHost: true, homeDirectory: "/Users/alice", uid: 501
        )) { XCTAssertEqual($0 as? AirTTYDataPaths.ResolutionError, .testHostWithoutOverride) }
        // This very process is such a host: resolving its real environment minus the override is refused.
        var environment = ProcessInfo.processInfo.environment
        environment[AirTTYDataPaths.rootOverrideKey] = nil
        XCTAssertThrowsError(try AirTTYDataPaths.resolve(
            environment: environment, isXCTestHost: AirTTYProcessKind.isXCTestHost, homeDirectory: NSHomeDirectory(), uid: 501
        )) { XCTAssertEqual($0 as? AirTTYDataPaths.ResolutionError, .testHostWithoutOverride) }
        XCTAssertNoThrow(try AirTTYDataPaths.resolve(
            environment: [AirTTYDataPaths.rootOverrideKey: "/tmp/airtty-run-2"], isXCTestHost: true,
            homeDirectory: "/Users/alice", uid: 501
        ))
    }
}

final class AirTTYProcessKindTests: XCTestCase {
    /// The package test runner is an XCTest host too, so the hard stop also guards SwiftPM tests.
    func testTheRunningTestProcessIsAnXCTestHost() {
        XCTAssertTrue(AirTTYProcessKind.isXCTestHost)
        XCTAssertFalse(AirTTYProcessKind.isXCTestHost(environment: ["HOME": "/Users/alice"], xcTestLoaded: false))
        XCTAssertTrue(AirTTYProcessKind.isXCTestHost(environment: ["XCTestBundlePath": "/x"], xcTestLoaded: false))
        XCTAssertTrue(AirTTYProcessKind.isXCTestHost(environment: ["XCTestConfigurationFilePath": "/x"], xcTestLoaded: false))
    }
}
