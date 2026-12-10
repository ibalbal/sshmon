import Darwin
import Foundation
import SSHMonCore

struct AppTestSFTPSocketHandle: SFTPHandle {
    let stream: FileDescriptorStream
    let endError: AirTTYConnError?
    let sessionID = "app-test-sftp"
    let route = AirTTYRoute(kind: .local, engine: .sshcore, observedAt: Date())

    func read(maxBytes: Int) async throws -> Data {
        let bytes = try await stream.read(maxBytes: maxBytes)
        if bytes.isEmpty, let endError { throw endError }
        return bytes
    }
    func write(_ data: Data) async throws { try await stream.write(data) }
    func close() async { stream.close() }
}

func makeAppTestSFTPSocketPair(endError: AirTTYConnError? = nil) throws -> (AppTestSFTPSocketHandle, FileHandle) {
    var descriptors: [Int32] = [-1, -1]
    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
    let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
    var enabled: Int32 = 1
    guard setsockopt(peer.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        Darwin.close(descriptors[0])
        throw POSIXError(.EIO)
    }
    let client = AppTestSFTPSocketHandle(stream: try FileDescriptorStream(owning: descriptors[0]), endError: endError)
    return (client, peer)
}
