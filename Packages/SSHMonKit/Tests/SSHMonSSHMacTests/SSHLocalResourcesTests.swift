import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHLocalResourcesTests: XCTestCase {
    func testCocoaAndUnderlyingPOSIXDiskErrorsAreLocalStorageFailures() {
        let errors = [
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue),
            NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)),
            NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT))])
        ]
        for error in errors { XCTAssertEqual(SSHError.localPreparationFailure(error), .localStorageFull) }
    }

    func testSecondHostOutOfSpaceDoesNotRemoveFirstHostsPrivateDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sm-resource-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        try SSHLocalResources.createAuthenticationDirectory(at: first)
        XCTAssertThrowsError(try SSHLocalResources.createAuthenticationDirectory(at: second, create: { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue)
        })) { XCTAssertEqual($0 as? SSHError, .localStorageFull) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let mode = try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
    }

    func testLocalSetupFailuresNeverEnterNetworkReconnectLoop() {
        for error in [SSHError.localStorageFull, .localPreparationFailed("synthetic"), .authenticationRequired] {
            var policy = ReconnectPolicy(); policy.startManually()
            XCTAssertNil(policy.nextDelay(for: error)); XCTAssertFalse(policy.desired)
        }
        let failure = SSHError.localPreparationFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)))
        guard case .localPreparationFailed = failure else { return XCTFail("Local write permission is not a transport error") }
    }
}
