import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension InProcessSSHBackendTests {
    // MARK: - 4. SSHSFTPClient.connectInProcess & connectPeerDirectInProcess over Real POSIX socketpair

    func testSFTPConnectInProcessAndPeerDirectOverRealSocketPair() async throws {
        let mock = MockInProcessCoreBackend()
        mock.sftpProvider = { _ in
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw InProcessSSHError.bridgeError("socketpair failed")
            }
            let serverFD = fds[1]
            DispatchQueue.global(qos: .userInitiated).async {
                Self.serveMinimalSFTPv3(fd: serverFD)
            }
            return fds[0]
        }

        var config = SSHConnectionConfiguration(
            identifier: "srv-sftp-1",
            host: "10.0.0.80",
            username: "sftpuser",
            port: 22,
            authentication: .password,
            usesSSHConfig: false,
            engineMode: .native
        )
        config.knownHostsPath = "/tmp/sm-sftp-kh-\(UUID().uuidString.prefix(8))"
        defer { if let p = config.knownHostsPath { try? FileManager.default.removeItem(atPath: p) } }

        let (client, warning) = try await SSHSFTPClient.connectInProcess(
            configuration: config,
            credentialStore: InMemoryInProcessCredentials(),
            interaction: { _ in .cancel },
            backend: mock
        )
        defer { client.close() }
        XCTAssertFalse(warning)
        XCTAssertTrue(client.isConnected)
        let home = try await client.realPath(".")
        XCTAssertEqual(home, "/home/sftpuser")

        let peerClient = try await SSHSFTPClient.connectPeerDirectInProcess(
            peerNodeID: "node-87654321",
            backend: mock
        )
        defer { peerClient.close() }
        XCTAssertTrue(peerClient.isConnected)
        let peerHome = try await peerClient.realPath(".")
        XCTAssertEqual(peerHome, "/home/sftpuser")
    }

    private static func serveMinimalSFTPv3(fd: Int32) {
        defer { Darwin.close(fd) }
        func readExact(_ count: Int) -> Data? {
            var buf = Data(count: count)
            var offset = 0
            while offset < count {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                }
                if n <= 0 { return nil }
                offset += n
            }
            return buf
        }
        func writeAll(_ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { return }
                    written += n
                }
            }
        }
        while let header = readExact(4) {
            let len = (UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8) | UInt32(header[3])
            guard len >= 1, let body = readExact(Int(len)) else { return }
            let packetType = body[0]
            if packetType == SFTPPacketType.initialize.rawValue {
                var w = SFTPBufferWriter()
                w.writeUInt32(3)
                w.writeString("posix-rename@openssh.com")
                w.writeString("1")
                writeAll(w.framedPacket(type: .version))
            } else if packetType == SFTPPacketType.realpath.rawValue, body.count >= 5 {
                let reqID = (UInt32(body[1]) << 24) | (UInt32(body[2]) << 16) | (UInt32(body[3]) << 8) | UInt32(body[4])
                var w = SFTPBufferWriter()
                w.writeUInt32(reqID)
                w.writeUInt32(1)
                w.writeString("/home/sftpuser")
                w.writeString("drwxr-xr-x 1 sftpuser sftpuser 0 Jan 1 00:00 /home/sftpuser")
                w.writeUInt32(0)
                writeAll(w.framedPacket(type: .name))
            }
        }
    }
}
