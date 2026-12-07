import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPSocketNoSigPipeTests: XCTestCase {
    func testSocketFDInitRejectsPeerClosedSocketWithoutLeakingFD() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        _ = Darwin.close(peerFD)

        do {
            let client = try SFTPStreamClient(socketFD: clientFD)
            // If kernel accepted SO_NOSIGPIPE prior to peer teardown finishing, close cleanly.
            client.close()
        } catch let error as SFTPError {
            XCTAssertEqual(error, .disconnected)
            // Descriptor ownership was consumed and closed by init(socketFD:)
            XCTAssertEqual(Darwin.fcntl(clientFD, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
        }
    }

    func testSocketFDInitRejectsShutdownSocketAndClosesFD() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }
        XCTAssertEqual(Darwin.shutdown(clientFD, SHUT_RDWR), 0)

        do {
            _ = try SFTPStreamClient(socketFD: clientFD)
            XCTFail("Expected SFTPError.disconnected for shut-down AF_UNIX socket")
        } catch let error as SFTPError {
            XCTAssertEqual(error, .disconnected)
            XCTAssertEqual(Darwin.fcntl(clientFD, F_GETFD), -1)
            XCTAssertEqual(errno, EBADF)
        }
    }

    func testHandleInitRefusesWritesToShutdownSocketWithoutSigPipe() async throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let peerFD = fds[1]
        defer { _ = Darwin.close(peerFD) }
        XCTAssertEqual(Darwin.shutdown(clientFD, SHUT_RDWR), 0)

        let writeFD = Darwin.dup(clientFD)
        XCTAssertGreaterThanOrEqual(writeFD, 0)
        let client = SFTPStreamClient(
            writeHandle: FileHandle(fileDescriptor: writeFD, closeOnDealloc: true),
            readHandle: FileHandle(fileDescriptor: clientFD, closeOnDealloc: true)
        )
        defer { client.close() }

        do {
            try await client.performHandshake()
            XCTFail("Expected SFTPError.disconnected")
        } catch let error as SFTPError {
            XCTAssertEqual(error, .disconnected)
        }
    }
}
