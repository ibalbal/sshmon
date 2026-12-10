import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPSocketNoSigPipeTests: XCTestCase {
    func testSocketTransportRejectsPeerClosedSocketWithoutLeakingFD() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        _ = Darwin.close(peerFD)

        do {
            let stream = try FileDescriptorStream(owning: clientFD)
            // The kernel may accept SO_NOSIGPIPE before peer teardown finishes.
            stream.close()
        } catch let error as AirTTYSocketError {
            XCTAssertEqual(error, .unavailable)
            // The transport takes ownership even when configuration fails.
            XCTAssertEqual(Darwin.fcntl(clientFD, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
        }
    }

    func testSocketTransportRejectsShutdownSocketAndClosesFD() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }
        XCTAssertEqual(Darwin.shutdown(clientFD, SHUT_RDWR), 0)

        do {
            _ = try FileDescriptorStream(owning: clientFD)
            XCTFail("Expected socket transport to reject shut-down AF_UNIX socket")
        } catch let error as AirTTYSocketError {
            XCTAssertEqual(error, .unavailable)
            XCTAssertEqual(Darwin.fcntl(clientFD, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
        }
    }

    func testHandleBackedHandshakeOnShutdownSocketEndsWithoutSigPipe() async throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }
        let handle = try SFTPSocketPairHandle(owning: clientFD)
        XCTAssertEqual(Darwin.shutdown(clientFD, SHUT_RDWR), 0)

        let client = SFTPStreamClient(handle: handle)
        defer { client.close() }

        do {
            try await client.performHandshake()
            XCTFail("Expected SFTPError.disconnected")
        } catch let error as SFTPError {
            XCTAssertEqual(error, .disconnected)
        }
    }
}
