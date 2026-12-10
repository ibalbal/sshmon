import Darwin
import Foundation
@testable import SSHMonCore

struct SFTPSocketPairHandle: SFTPHandle {
    let sessionID = "socketpair-sftp"
    let route = AirTTYRoute(kind: .local, observedAt: .distantPast)
    private let stream: FileDescriptorStream

    init(owning descriptor: Int32) throws {
        stream = try FileDescriptorStream(owning: descriptor)
    }

    func read(maxBytes: Int) async throws -> Data {
        try await stream.read(maxBytes: maxBytes)
    }

    func write(_ data: Data) async throws {
        try await stream.write(data)
    }

    func close() async {
        stream.close()
    }

    static func connect(owning descriptor: Int32) async throws -> SFTPStreamClient {
        let client = SFTPStreamClient(handle: try Self(owning: descriptor))
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            throw error
        }
    }
}
