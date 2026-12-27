import Darwin
import Foundation
import Testing
@testable import SSHMonCore

@Suite("SSHMonCore transport peer PID, timeout precision, and pre-header error boundary")
struct AirTTYRequestTransportTests {
    @Test("FileDescriptorStream setTimeout rejects non-positive or NaN and accepts sub-second values")
    func setTimeoutValidationAndSubSecondSupport() throws {
        var pair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { Darwin.close(pair[1]) }
        let stream = try FileDescriptorStream(owning: pair[0])
        defer { stream.close() }

        for invalid in [0.0, -0.5, Double.nan] {
            do {
                try stream.setTimeout(invalid)
                Issue.record("Expected timedOut for \(invalid)")
            } catch AirTTYSocketError.timedOut {
                // Expected
            }
        }

        try stream.setTimeout(0.05)
        try stream.setTimeout(1.25)
    }

    #if os(macOS)
    @Test("FileDescriptorStream peerProcessID returns listening server PID on real Unix socket and nil after close")
    func peerProcessIDOnRealUnixSocketAndClosedStream() async throws {
        let path = "/tmp/sm-core-pid-\(UUID().uuidString.prefix(8)).sock"
        _ = Darwin.unlink(path)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listenFD >= 0)
        defer {
            Darwin.close(listenFD)
            _ = Darwin.unlink(path)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { bytes in
            bytes.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        try #require(Darwin.listen(listenFD, 4) == 0)

        let transport = UnixSocketTransport(socketPath: path, stateDirectory: nil)
        let stream = try await transport.connect()
        #expect(stream.peerProcessID() == getpid())

        stream.close()
        #expect(stream.peerProcessID() == nil)
    }
    #endif

    @Test("AirTTYRequestController maps caller cancel and deadline expiry cleanly")
    func requestControllerOutcomeMapping() throws {
        let cancelController = AirTTYRequestController(deadline: ContinuousClock.now + .seconds(10))
        cancelController.cancel()
        #expect(cancelController.mapError(AirTTYHTTPPreHeaderFailure.eof) is CancellationError)
        #expect(cancelController.abortError is CancellationError)

        let expiredController = AirTTYRequestController(deadline: ContinuousClock.now - .milliseconds(1))
        do {
            try expiredController.checkState()
            Issue.record("Expected timedOut")
        } catch AirTTYSocketError.timedOut {
            // Expected
        }
        let mapped = expiredController.mapError(AirTTYHTTPPreHeaderFailure.eof)
        #expect(mapped as? AirTTYSocketError == .timedOut)
    }
}
