import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPStreamClientResumeAndLimitsTests: XCTestCase {
    private final class ServerMetricsBox: @unchecked Sendable {
        let lock = NSLock()
        var queriedLimits = false
        var maxObservedReadLength: UInt32 = 0
        var readOffsets: [UInt64] = []
        var dropAfterBytes: Int?
        var servedBytes = 0

        func markLimits() {
            lock.withLock { queriedLimits = true }
        }

        func recordReadAndShouldDrop(offset: UInt64, length: UInt32) -> Bool {
            lock.withLock {
                if length > maxObservedReadLength { maxObservedReadLength = length }
                readOffsets.append(offset)
                if let limit = dropAfterBytes, servedBytes >= limit { return true }
                return false
            }
        }

        func addServed(_ count: Int) {
            lock.withLock { servedBytes += count }
        }
    }

    func testPreviewPrefixIsBoundedAndUpdatesShrunkFileSize() async throws {
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
        let serverFD = descriptors[1]
        try FileDescriptorStream.configure(serverFD)
        let serverDone = expectation(description: "preview SFTP server")
        let bytes = Data("bounded preview".utf8)
        let metrics = ServerMetricsBox()
        DispatchQueue.global().async {
            defer {
                _ = Darwin.close(serverFD)
                serverDone.fulfill()
            }
            Self.runMockSFTPServer(fd: serverFD, fileData: bytes, mtime: Date(), metrics: metrics)
        }
        let client = try await SFTPSocketPairHandle.connect(owning: descriptors[0])
        defer { client.close() }
        let capped = try await client.readPrefix(remotePath: "/data/file.txt", maxBytes: 4, expectedSize: nil)
        XCTAssertEqual(capped.data, Data(bytes.prefix(4)))
        XCTAssertTrue(capped.truncated)
        let shrunk = try await client.readPrefix(remotePath: "/data/file.txt", maxBytes: .max, expectedSize: 99_999)
        XCTAssertEqual(shrunk.data, bytes)
        XCTAssertEqual(shrunk.totalSize, UInt64(bytes.count))
        XCTAssertFalse(shrunk.truncated)
        client.close()
        await fulfillment(of: [serverDone], timeout: 5)
    }

    func testOpenSSHLimitsExtensionNegotiationAndDelayControlledWindow() async throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        try FileDescriptorStream.configure(serverFD)

        let totalSize = 512 * 1024
        let sourceBytes: Data = {
            var buf = Data(count: totalSize)
            for i in 0..<totalSize { buf[i] = UInt8((i * 31 + 7) & 0xFF) }
            return buf
        }()
        let mtime = Date(timeIntervalSince1970: 1_730_000_000)

        let metrics = ServerMetricsBox()
        metrics.dropAfterBytes = 192 * 1024

        let serverDone = expectation(description: "first interrupted SFTP server")
        DispatchQueue.global().async {
            defer {
                _ = Darwin.close(serverFD)
                serverDone.fulfill()
            }
            Self.runMockSFTPServer(fd: serverFD, fileData: sourceBytes, mtime: mtime, metrics: metrics)
        }

        let client1 = try await SFTPSocketPairHandle.connect(owning: clientFD)
        XCTAssertTrue(metrics.lock.withLock { metrics.queriedLimits }, "Client should negotiate limits@openssh.com on startup")
        XCTAssertEqual(client1.effectiveReadChunkSize, 256 * 1024)
        XCTAssertEqual(client1.effectiveWriteChunkSize, 256 * 1024)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let finalURL = tmpDir.appendingPathComponent("dataset.bin")
        let partURL = SFTPStreamClient.partFileURL(
            for: finalURL,
            remotePath: "/data/dataset.bin",
            remoteSize: UInt64(totalSize),
            remoteModifiedAt: mtime
        )

        // 1. First download drops mid-flight; `.sshmon-part-*` must remain on disk with partial bytes!
        do {
            try await client1.downloadFile(remotePath: "/data/dataset.bin", localURL: finalURL)
            XCTFail("Expected interrupted download to throw")
        } catch {
            // Expected connection closed error
        }
        client1.close()
        await fulfillment(of: [serverDone], timeout: 5)

        XCTAssertFalse(FileManager.default.fileExists(atPath: finalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partURL.path), "Expected .sshmon-part file to persist for byte-offset resume")
        let partialSize = (try FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(partialSize, 0)
        XCTAssertLessThan(partialSize, totalSize)
        XCTAssertEqual(metrics.lock.withLock { metrics.maxObservedReadLength }, 256 * 1024)

        // 2. Second download reconnects and MUST resume strictly from `partialSize` (never offset 0!).
        var fds2: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds2), 0)
        let clientFD2 = fds2[0]
        let serverFD2 = fds2[1]
        try FileDescriptorStream.configure(serverFD2)
        let metrics2 = ServerMetricsBox()
        let server2Done = expectation(description: "resumed SFTP server")
        DispatchQueue.global().async {
            defer {
                _ = Darwin.close(serverFD2)
                server2Done.fulfill()
            }
            Self.runMockSFTPServer(fd: serverFD2, fileData: sourceBytes, mtime: mtime, metrics: metrics2)
        }

        let client2 = SFTPStreamClient(
            handle: try SFTPSocketPairHandle(owning: clientFD2),
            delay: AirTTYSFTPDelayController(now: { 0 })
        )
        defer { client2.close() }
        try await client2.performHandshake()
        try await client2.downloadFile(remotePath: "/data/dataset.bin", localURL: finalURL)

        let negotiatedBlock = client2.effectiveReadChunkSize
        XCTAssertGreaterThan(
            client2.requests.windowBytes(blockSize: negotiatedBlock), negotiatedBlock,
            "Successful transfer responses must grow the one-block starting window"
        )

        client2.close()
        await fulfillment(of: [server2Done], timeout: 5)

        let secondReadOffsets = metrics2.lock.withLock { metrics2.readOffsets }
        XCTAssertFalse(secondReadOffsets.isEmpty)
        XCTAssertEqual(secondReadOffsets.min(), UInt64(partialSize), "Resume must start at exact partial byte offset, never 0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path), "Part file should be promoted to final URL")

        let downloaded = try Data(contentsOf: finalURL)
        XCTAssertEqual(downloaded, sourceBytes, "Resumed file content must match byte-for-byte")
    }

    func testChangedRemoteMtimeOrSizeRejectsStalePartFileAndDownloadsFreshFromZero() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let finalURL = tmpDir.appendingPathComponent("release.tar")
        let oldMtime = Date(timeIntervalSince1970: 1_730_000_000)
        let newMtime = Date(timeIntervalSince1970: 1_730_003_600)
        let newBytes = Data(repeating: 0x5A, count: 128 * 1024)

        // Seed a stale `.sshmon-part-*` file from an older remote version containing poisoned 0xFF bytes!
        let stalePartURL = SFTPStreamClient.partFileURL(
            for: finalURL,
            remotePath: "/srv/release.tar",
            remoteSize: UInt64(newBytes.count),
            remoteModifiedAt: oldMtime
        )
        try Data(repeating: 0xFF, count: 64 * 1024).write(to: stalePartURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stalePartURL.path))

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        try FileDescriptorStream.configure(serverFD)
        let metrics = ServerMetricsBox()
        let serverDone = expectation(description: "stale part rejection server")
        DispatchQueue.global().async {
            defer {
                _ = Darwin.close(serverFD)
                serverDone.fulfill()
            }
            Self.runMockSFTPServer(fd: serverFD, fileData: newBytes, mtime: newMtime, metrics: metrics)
        }

        let client = try await SFTPSocketPairHandle.connect(owning: clientFD)
        try await client.downloadFile(remotePath: "/srv/release.tar", localURL: finalURL)
        client.close()
        await fulfillment(of: [serverDone], timeout: 5)

        let offsets = metrics.lock.withLock { metrics.readOffsets }
        XCTAssertEqual(offsets.min(), 0, "Changed remoteModifiedAt must restart cleanly at offset 0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePartURL.path), "Stale mismatched part file must be pruned")
        XCTAssertEqual(try Data(contentsOf: finalURL), newBytes, "Downloaded bytes must never mix stale partial prefix with new file")
    }

    private static func runMockSFTPServer(
        fd: Int32,
        fileData: Data,
        mtime: Date,
        metrics: ServerMetricsBox
    ) {
        while let pkt = readPacket(fd: fd) {
            var dec = SFTPBufferReader(pkt)
            guard let msgType = try? dec.readUInt8() else { return }
            switch msgType {
            case SFTPPacketType.initialize.rawValue:
                var rep = SFTPBufferWriter()
                rep.writeUInt32(3)
                rep.writeString("limits@openssh.com")
                rep.writeString("1")
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .version)) { return }

            case SFTPPacketType.extended.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let extName = try? dec.readString() else { return }
                if extName == "limits@openssh.com" {
                    metrics.markLimits()
                    var rep = SFTPBufferWriter()
                    rep.writeUInt32(reqID)
                    rep.writeUInt64(260 * 1024) // maxPacketLen
                    rep.writeUInt64(256 * 1024) // maxReadLen (256 KiB)
                    rep.writeUInt64(256 * 1024) // maxWriteLen (256 KiB)
                    rep.writeUInt64(1024)       // maxOpenHandles
                    if !writeFramed(fd: fd, packet: rep.framedPacket(type: .extendedReply)) { return }
                }

            case SFTPPacketType.stat.rawValue, SFTPPacketType.lstat.rawValue:
                guard let reqID = try? dec.readUInt32() else { return }
                var rep = SFTPBufferWriter()
                rep.writeUInt32(reqID)
                rep.writeAttributes(SFTPFileAttributes(
                    size: UInt64(fileData.count),
                    permissions: 0o100644,
                    accessTime: mtime,
                    modificationTime: mtime
                ))
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .attrs)) { return }

            case SFTPPacketType.open.rawValue:
                guard let reqID = try? dec.readUInt32() else { return }
                var rep = SFTPBufferWriter()
                rep.writeUInt32(reqID)
                rep.writeData(Data("fh-1".utf8))
                if !writeFramed(fd: fd, packet: rep.framedPacket(type: .handle)) { return }

            case SFTPPacketType.read.rawValue:
                guard let reqID = try? dec.readUInt32(),
                      let _ = try? dec.readData(),
                      let offset = try? dec.readUInt64(),
                      let length = try? dec.readUInt32() else { return }
                if metrics.recordReadAndShouldDrop(offset: offset, length: length) {
                    return
                }
                if Int(offset) >= fileData.count {
                    var eof = SFTPBufferWriter()
                    eof.writeUInt32(reqID)
                    eof.writeUInt32(1) // SSH_FX_EOF
                    eof.writeString("EOF")
                    eof.writeString("")
                    if !writeFramed(fd: fd, packet: eof.framedPacket(type: .status)) { return }
                } else {
                    let end = min(fileData.count, Int(offset) + min(Int(length), 64 * 1024))
                    let slice = fileData.subdata(in: Int(offset)..<end)
                    metrics.addServed(slice.count)
                    var rep = SFTPBufferWriter()
                    rep.writeUInt32(reqID)
                    rep.writeData(slice)
                    if !writeFramed(fd: fd, packet: rep.framedPacket(type: .data)) { return }
                }

            case SFTPPacketType.close.rawValue:
                guard let reqID = try? dec.readUInt32() else { return }
                var ok = SFTPBufferWriter()
                ok.writeUInt32(reqID)
                ok.writeUInt32(0) // SSH_FX_OK
                ok.writeString("OK")
                ok.writeString("")
                if !writeFramed(fd: fd, packet: ok.framedPacket(type: .status)) { return }

            default:
                return
            }
        }
    }

    private static func readPacket(fd: Int32) -> Data? {
        guard let hdr = readExact(fd: fd, count: 4) else { return nil }
        let len = hdr.withUnsafeBytes { ptr -> UInt32 in
            UInt32(bigEndian: ptr.loadUnaligned(as: UInt32.self))
        }
        guard len > 0, len <= 512 * 1024 else { return nil }
        return readExact(fd: fd, count: Int(len))
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var off = 0
        while off < count {
            let n = data.withUnsafeMutableBytes { ptr -> Int in
                Darwin.read(fd, ptr.baseAddress!.advanced(by: off), count - off)
            }
            if n <= 0 { return nil }
            off += n
        }
        return data
    }

    private static func writeFramed(fd: Int32, packet: Data) -> Bool {
        packet.withUnsafeBytes { ptr in
            var off = 0
            while off < ptr.count {
                let n = Darwin.write(fd, ptr.baseAddress!.advanced(by: off), ptr.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}
