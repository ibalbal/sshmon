import XCTest
@testable import SSHMonShared

final class DaemonSocketPathResolverTests: XCTestCase {
    func testShortUsernameUsesApplicationSupportRunSocket() {
        let resolved = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/alice", uid: 501)
        XCTAssertEqual(resolved.tier, .applicationSupport)
        XCTAssertEqual(resolved.path, "/Users/alice/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(resolved.utf8ByteCount, 58)
        XCTAssertTrue(DaemonSocketPathResolver.fitsSunPath(resolved.path))
    }

    func testTrailingSlashesNormalizedWithoutDoubleSlash() {
        let normal = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/bob///", uid: 501)
        XCTAssertEqual(normal.path, "/Users/bob/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(normal.tier, .applicationSupport)

        let root = DaemonSocketPathResolver.resolve(homeDirectory: "/", uid: 0)
        XCTAssertEqual(root.path, "/Library/Application Support/AirTTY/run/c.sock")
        XCTAssertEqual(root.tier, .applicationSupport)
    }

    func testExactPrimaryBoundaryAnd104ByteSunPathGuard() {
        // Fixed overhead: "/Users/"(7) + "/Library/Application Support/"(29) + "AirTTY"(6) + "/run/c.sock"(11) = 53B.
        let user46 = String(repeating: "a", count: 46)
        let res46 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(user46)", uid: 501)
        XCTAssertEqual(res46.tier, .applicationSupport)
        XCTAssertEqual(res46.utf8ByteCount, 99)

        let user47 = String(repeating: "a", count: 47)
        let res47 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(user47)", uid: 501)
        XCTAssertEqual(res47.tier, .caches)
        XCTAssertEqual(res47.path, "/Users/\(user47)/Library/Caches/AirTTY/c.sock")
        XCTAssertEqual(res47.utf8ByteCount, 83)

        // 50-byte ASCII username -> 53 + 50 = 103B (104B with NUL) triggers < 100 fallback cleanly.
        let user50 = String(repeating: "u", count: 50)
        let primary50 = DaemonSocketPathResolver.primaryPath(homeDirectory: "/Users/\(user50)")!
        XCTAssertEqual(primary50.utf8.count, 103)
        XCTAssertTrue(DaemonSocketPathResolver.fitsSunPath(primary50))
        let res50 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(user50)", uid: 501)
        XCTAssertEqual(res50.tier, .caches)
        XCTAssertEqual(res50.utf8ByteCount, 86)

        // 51-byte ASCII username -> 104B without NUL (105B with NUL) exceeds sun_path.
        let user51 = String(repeating: "u", count: 51)
        let primary51 = DaemonSocketPathResolver.primaryPath(homeDirectory: "/Users/\(user51)")!
        XCTAssertEqual(primary51.utf8.count, 104)
        XCTAssertFalse(DaemonSocketPathResolver.fitsSunPath(primary51))
    }

    func testExactCachesToTemporaryFallbackBoundary() {
        // Fixed overhead: "/Users/"(7) + "/Library/Caches/"(16) + "AirTTY"(6) + "/c.sock"(7) = 36B.
        let user63 = String(repeating: "c", count: 63)
        let res63 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(user63)", uid: 502)
        XCTAssertEqual(res63.tier, .caches)
        XCTAssertEqual(res63.utf8ByteCount, 99)

        let user64 = String(repeating: "c", count: 64)
        let res64 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(user64)", uid: 502)
        XCTAssertEqual(res64.tier, .temporary)
        XCTAssertEqual(res64.path, "/tmp/at-502/c.sock")
        XCTAssertTrue(DaemonSocketPathResolver.fitsSunPath(res64.path))
    }

    func testMultiByteUTF8UsernameCountsBytesNotCharacters() {
        // 15 CJK characters = 45 UTF-8 bytes -> 53 + 45 = 98B < 100B -> primary.
        let cjk15 = String(repeating: "测", count: 15)
        XCTAssertEqual(cjk15.count, 15)
        XCTAssertEqual(cjk15.utf8.count, 45)
        let res15 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(cjk15)", uid: 501)
        XCTAssertEqual(res15.tier, .applicationSupport)
        XCTAssertEqual(res15.utf8ByteCount, 98)

        // 16 CJK characters = 48 UTF-8 bytes -> 53 + 48 = 101B >= 100B -> Caches fallback, even though Character count is 16.
        let cjk16 = String(repeating: "测", count: 16)
        XCTAssertEqual(cjk16.count, 16)
        XCTAssertEqual(cjk16.utf8.count, 48)
        let res16 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(cjk16)", uid: 501)
        XCTAssertEqual(res16.tier, .caches)
        XCTAssertEqual(res16.utf8ByteCount, 84)

        // 22 CJK characters = 66 UTF-8 bytes -> Caches is 36 + 66 = 102B >= 100B -> /tmp/at-<uid>/c.sock.
        let cjk22 = String(repeating: "测", count: 22)
        let res22 = DaemonSocketPathResolver.resolve(homeDirectory: "/Users/\(cjk22)", uid: 777)
        XCTAssertEqual(res22.tier, .temporary)
        XCTAssertEqual(res22.path, "/tmp/at-777/c.sock")
    }

    func testEmptyHomeAndNulRejection() {
        let empty = DaemonSocketPathResolver.resolve(homeDirectory: "", uid: 501)
        XCTAssertEqual(empty.tier, .temporary)
        XCTAssertEqual(empty.path, "/tmp/at-501/c.sock")

        XCTAssertFalse(DaemonSocketPathResolver.fitsSunPath(""))
        XCTAssertFalse(DaemonSocketPathResolver.fitsSunPath("/tmp/bad\0/c.sock"))
    }
}
