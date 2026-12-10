import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPUploadResumeTests: XCTestCase {
    func testMidUploadDropAtFortyPercentResumesFromExactOffsetAndMatchesByteForByte() async throws {
        let tmpDir = makeTempDir("sftp-up-resume")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let totalSize = 1_024 * 1024 // 1 MiB (16 chunks at 64 KiB)
        let payload = makeDeterministicPayload(size: totalSize, seed: 17)
        let localURL = tmpDir.appendingPathComponent("model.bin")
        try payload.write(to: localURL)
        let fixedMtime = Date(timeIntervalSince1970: 1_740_000_123.5)
        try FileManager.default.setAttributes([.modificationDate: fixedMtime], ofItemAtPath: localURL.path)

        let remoteTarget = "/srv/weights/model.bin"
        let stagingPath = try SFTPStreamClient.uploadStagingPath(
            for: remoteTarget,
            fileSize: UInt64(totalSize),
            modifiedAt: try modificationDate(of: localURL)
        )
        XCTAssertTrue((stagingPath as NSString).lastPathComponent.hasPrefix(".airtty-up-"))
        XCTAssertEqual(SFTPPath.parent(of: stagingPath), "/srv/weights")

        let fs = SFTPUploadMockFS()
        let dropBytes = (totalSize * 40) / 100 // ~409 KiB

        // Phase 1: Drop mid-upload at ~40%.
        let (client1, done1) = try await connectMockServer(
            fs: fs,
            config: .init(maxWriteLength: 64 * 1024, dropAfterWrittenBytes: dropBytes)
        )
        do {
            try await client1.uploadFile(localURL: localURL, remotePath: remoteTarget)
            XCTFail("Expected interrupted upload to throw on simulated drop")
        } catch {}
        client1.close()
        await fulfillment(of: [done1], timeout: 5)

        let partialSize: Int = fs.lock.withLock {
            XCTAssertNil(fs.entries[remoteTarget], "Target path must not exist after interrupted upload")
            return fs.entries[stagingPath]?.data.count ?? 0
        }
        XCTAssertGreaterThan(partialSize, 0)
        XCTAssertLessThan(partialSize, totalSize)
        XCTAssertEqual(partialSize, 448 * 1024) // 7 * 64 KiB >= 409 KiB drop threshold

        // Phase 2: Reconnect and resume strictly from `partialSize`.
        fs.resetTrace()
        final class ProgressBox: @unchecked Sendable {
            let lock = NSLock()
            var values: [UInt64] = []
        }
        let progressBox = ProgressBox()

        let (client2, done2) = try await connectMockServer(
            fs: fs,
            config: .init(maxWriteLength: 64 * 1024)
        )
        try await client2.uploadFile(localURL: localURL, remotePath: remoteTarget) { done, _ in
            progressBox.lock.withLock { progressBox.values.append(done) }
        }
        client2.close()
        await fulfillment(of: [done2], timeout: 5)

        fs.lock.withLock {
            let tailReads = fs.readCalls.filter { $0.path == stagingPath }
            XCTAssertFalse(tailReads.isEmpty, "Resume must verify remote staging tail window")
            XCTAssertEqual(tailReads.first?.offset, UInt64(partialSize - SFTPStreamClient.uploadTailVerificationWindowBytes))
            XCTAssertEqual(tailReads.first?.length, UInt32(SFTPStreamClient.uploadTailVerificationWindowBytes))

            let writeOpens = fs.openCalls.filter { $0.path == stagingPath && ($0.flags & SFTPStreamClient.openWrite) != 0 }
            XCTAssertEqual(writeOpens.count, 1)
            XCTAssertEqual(writeOpens[0].flags & SFTPStreamClient.openTruncate, 0, "Resume must NOT pass openTruncate")

            let offsets = fs.writeOffsets.filter { $0.path == stagingPath }.map(\.offset)
            XCTAssertEqual(offsets.first, UInt64(partialSize), "Resume must start at exact partial offset")
            XCTAssertEqual(offsets, offsets.sorted(), "Pipelined writes must be transmitted in strict offset order")

            XCTAssertEqual(fs.posixRenameCalls.count, 1)
            XCTAssertEqual(fs.posixRenameCalls.first?.from, stagingPath)
            XCTAssertEqual(fs.posixRenameCalls.first?.to, remoteTarget)
            XCTAssertNil(fs.entries[stagingPath], "Staging file must be atomically promoted away")
            XCTAssertEqual(fs.entries[remoteTarget]?.data, payload, "Resumed upload must match source byte-for-byte")
        }

        let reported = progressBox.lock.withLock { progressBox.values }
        XCTAssertEqual(reported.first, UInt64(partialSize))
        XCTAssertEqual(reported.last, UInt64(totalSize))
    }

    func testModifiedSourceFileInvalidatesStaleStagingAndRestartsFromZero() async throws {
        let tmpDir = makeTempDir("sftp-up-stale")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let totalSize = 192 * 1024
        let localURL = tmpDir.appendingPathComponent("artifact.tar")
        let oldMtime = Date(timeIntervalSince1970: 1_740_000_000)
        let newMtime = Date(timeIntervalSince1970: 1_740_001_000)
        let newPayload = makeDeterministicPayload(size: totalSize, seed: 93)
        try newPayload.write(to: localURL)
        try FileManager.default.setAttributes([.modificationDate: newMtime], ofItemAtPath: localURL.path)

        let remoteTarget = "/srv/releases/artifact.tar"
        let staleStagingPath = try SFTPStreamClient.uploadStagingPath(
            for: remoteTarget,
            fileSize: UInt64(totalSize),
            modifiedAt: oldMtime
        )
        let activeStagingPath = try SFTPStreamClient.uploadStagingPath(
            for: remoteTarget,
            fileSize: UInt64(totalSize),
            modifiedAt: try modificationDate(of: localURL)
        )
        XCTAssertNotEqual(staleStagingPath, activeStagingPath, "Changed mtime must produce distinct .airtty-up-<sha6>")

        let fs = SFTPUploadMockFS()
        // Part A: Stale staging from older mtime with poisoned bytes must be ignored completely.
        fs.entries[staleStagingPath] = .init(
            data: Data(repeating: 0xEE, count: 64 * 1024),
            permissions: 0o100644,
            isSymlink: false,
            isDirectory: false
        )
        let (client1, done1) = try await connectMockServer(fs: fs, config: .init())
        try await client1.uploadFile(localURL: localURL, remotePath: remoteTarget)
        client1.close()
        await fulfillment(of: [done1], timeout: 5)

        fs.lock.withLock {
            XCTAssertEqual(fs.writeOffsets.first?.offset, 0, "Modified mtime must upload fresh from offset 0")
            XCTAssertEqual(fs.entries[remoteTarget]?.data, newPayload)
        }

        // Part B: Same size AND same mtime, but poisoned tail bytes inside matching `.airtty-up-<sha6>`.
        fs.resetTrace()
        fs.entries.removeAll()
        var poisonedPrefix = Data(newPayload.prefix(128 * 1024))
        poisonedPrefix[poisonedPrefix.count - 1] ^= 0xFF
        fs.entries[activeStagingPath] = .init(
            data: poisonedPrefix,
            permissions: 0o100644,
            isSymlink: false,
            isDirectory: false
        )
        let (client2, done2) = try await connectMockServer(fs: fs, config: .init())
        try await client2.uploadFile(localURL: localURL, remotePath: remoteTarget)
        client2.close()
        await fulfillment(of: [done2], timeout: 5)

        fs.lock.withLock {
            let writeOpens = fs.openCalls.filter { $0.path == activeStagingPath && ($0.flags & SFTPStreamClient.openWrite) != 0 }
            XCTAssertEqual(writeOpens.count, 1)
            XCTAssertNotEqual(writeOpens[0].flags & SFTPStreamClient.openTruncate, 0, "Tail mismatch must truncate and restart")
            XCTAssertEqual(fs.writeOffsets.first?.offset, 0, "Tail mismatch must rewrite from offset 0")
            XCTAssertEqual(fs.entries[remoteTarget]?.data, newPayload)
        }
    }

    func testFallbackRenameWithoutPosixRenamePreservesOldFileOnFailureAndReplacesOnSuccess() async throws {
        let tmpDir = makeTempDir("sftp-up-legacy-rename")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let oldBytes = Data("original-production-binary".utf8)
        let newBytes = makeDeterministicPayload(size: 192 * 1024, seed: 42)
        let localURL = tmpDir.appendingPathComponent("app.bin")
        try newBytes.write(to: localURL)

        let remoteTarget = "/srv/app.bin"
        let fs = SFTPUploadMockFS()
        fs.entries[remoteTarget] = .init(data: oldBytes, permissions: 0o100644, isSymlink: false, isDirectory: false)

        let (client1, done1) = try await connectMockServer(
            fs: fs,
            config: .init(advertisePosixRename: false, maxWriteLength: 64 * 1024, dropAfterWrittenBytes: 64 * 1024)
        )
        do {
            try await client1.uploadFile(localURL: localURL, remotePath: remoteTarget)
            XCTFail("Expected disconnect error")
        } catch {}
        client1.close()
        await fulfillment(of: [done1], timeout: 5)
        XCTAssertEqual(fs.lock.withLock { fs.entries[remoteTarget]?.data }, oldBytes, "Failed upload must never clobber target")

        fs.resetTrace()
        let (client2, done2) = try await connectMockServer(
            fs: fs,
            config: .init(advertisePosixRename: false, maxWriteLength: 64 * 1024)
        )
        try await client2.uploadFile(localURL: localURL, remotePath: remoteTarget)
        client2.close()
        await fulfillment(of: [done2], timeout: 5)

        fs.lock.withLock {
            XCTAssertTrue(fs.posixRenameCalls.isEmpty)
            XCTAssertEqual(fs.legacyRenameCalls.count, 3, "Should try rename, backup target, then promote staging")
            XCTAssertTrue(fs.legacyRenameCalls[1].to.contains(SFTPStreamClient.uploadBackupPrefix))
            XCTAssertEqual(fs.removeCalls.count, 1)
            XCTAssertTrue(fs.removeCalls[0].contains(SFTPStreamClient.uploadBackupPrefix), "Live target must never be unlinked directly")
            XCTAssertEqual(fs.entries[remoteTarget]?.data, newBytes)
        }
    }

    func testLegacyRenameFallbackProtectsTargetWhenStagingVanishesOrRenameFails() async throws {
        let tmpDir = makeTempDir("sftp-up-rollback")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let oldBytes = Data("precious-live-data".utf8)
        let newBytes = Data("replacement-payload".utf8)
        let localURL = tmpDir.appendingPathComponent("prod.bin")
        try newBytes.write(to: localURL)
        let remoteTarget = "/srv/prod.bin"

        // Case 1: staging vanishes before rename (statusNoSuchFile) -> live target untouched.
        let fs1 = SFTPUploadMockFS()
        fs1.entries[remoteTarget] = .init(data: oldBytes, permissions: 0o100644, isSymlink: false, isDirectory: false)
        let (c1, d1) = try await connectMockServer(
            fs: fs1,
            config: .init(advertisePosixRename: false, vanishStagingOnFirstLegacyRename: true)
        )
        do {
            try await c1.uploadFile(localURL: localURL, remotePath: remoteTarget)
            XCTFail("Expected statusNoSuchFile failure")
        } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {}
        c1.close()
        await fulfillment(of: [d1], timeout: 5)
        fs1.lock.withLock {
            XCTAssertEqual(fs1.entries[remoteTarget]?.data, oldBytes)
            XCTAssertTrue(fs1.removeCalls.isEmpty)
        }

        // Case 2: staging -> target fails after target -> backup -> rolls back backup -> target!
        let fs2 = SFTPUploadMockFS()
        fs2.entries[remoteTarget] = .init(data: oldBytes, permissions: 0o100644, isSymlink: false, isDirectory: false)
        let (c2, d2) = try await connectMockServer(
            fs: fs2,
            config: .init(advertisePosixRename: false, failStagingToTargetLegacyRenameAfterBackup: true)
        )
        do {
            try await c2.uploadFile(localURL: localURL, remotePath: remoteTarget)
            XCTFail("Expected rename failure")
        } catch SFTPError.remoteStatus(code: SFTPError.statusFailure, _) {}
        c2.close()
        await fulfillment(of: [d2], timeout: 5)
        XCTAssertEqual(fs2.lock.withLock { fs2.entries[remoteTarget]?.data }, oldBytes, "Backup must be rolled back on rename failure")
    }

    func testImmediateCancellationOnStalledSingleWindowUpload() async throws {
        let tmpDir = makeTempDir("sftp-up-stall-cancel")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let localURL = tmpDir.appendingPathComponent("small.bin")
        try makeDeterministicPayload(size: 32 * 1024, seed: 3).write(to: localURL)

        let fs = SFTPUploadMockFS()
        let (client, done) = try await connectMockServer(
            fs: fs,
            config: .init(maxWriteLength: 64 * 1024, stallAllWrites: true)
        )
        let sent = expectation(description: "server received write with no acknowledgement")
        fs.lock.withLock { fs.onNextWrite = { sent.fulfill() } }
        let start = Date()
        let uploadTask = Task {
            try await client.uploadFile(localURL: localURL, remotePath: "/srv/small.bin")
        }
        await fulfillment(of: [sent], timeout: 2)
        uploadTask.cancel()
        do {
            try await uploadTask.value
            XCTFail("Expected immediate SFTPError.cancelled on stalled single-window upload")
        } catch SFTPError.cancelled {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "Cancellation must not stall on unacknowledged writes")
        client.close()
        await fulfillment(of: [done], timeout: 5)
    }

    func testRejectsPathTraversalAndRemoteSymlinks() async throws {
        let tmpDir = makeTempDir("sftp-up-security")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let localURL = tmpDir.appendingPathComponent("safe.txt")
        try Data("hello".utf8).write(to: localURL)

        for badPath in [
            "", "/", "/srv/dir/", "/srv/../etc/passwd", "../escape.txt", "/srv/./file.txt",
            "/srv/bad\0name", "/C:\\foo\\..\\bar", "C:\\foo\\..\\bar", "C:\\foo\\.\\bar"
        ] {
            XCTAssertThrowsError(try SFTPStreamClient.validateRemoteUploadTargetPath(badPath), "Must reject \(badPath)")
        }
        _ = try SFTPStreamClient.uploadStagingPath(for: "/srv/ok.bin", fileSize: 10, modifiedAt: .distantFuture)
        _ = try SFTPStreamClient.uploadStagingPath(for: "/srv/ok.bin", fileSize: 10, modifiedAt: .distantPast)

        let fs = SFTPUploadMockFS()
        let symlinkTarget = "/srv/link.txt"
        fs.entries[symlinkTarget] = .init(data: Data(), permissions: 0o120777, isSymlink: true, isDirectory: false)

        let normalTarget = "/srv/poisoned.txt"
        let stagingForPoisoned = try SFTPStreamClient.uploadStagingPath(
            for: normalTarget,
            fileSize: 5,
            modifiedAt: try modificationDate(of: localURL)
        )
        fs.entries[stagingForPoisoned] = .init(data: Data(), permissions: 0o120777, isSymlink: true, isDirectory: false)

        let (client, done) = try await connectMockServer(fs: fs, config: .init())
        do {
            try await client.uploadFile(localURL: localURL, remotePath: symlinkTarget)
            XCTFail("Expected remote symlink destination to be rejected")
        } catch SFTPError.invalidFileName {}

        do {
            try await client.uploadFile(localURL: localURL, remotePath: normalTarget)
            XCTFail("Expected remote symlink staging file to be rejected")
        } catch SFTPError.invalidFileName {}

        XCTAssertTrue(fs.lock.withLock { fs.openCalls.isEmpty }, "Must reject symlinks before opening remote files")
        client.close()
        await fulfillment(of: [done], timeout: 5)
    }

    func testCancelPreservesStagingUnlessDiscardedAndExplicitDiscardRemovesIt() async throws {
        let tmpDir = makeTempDir("sftp-up-cancel")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let payload = makeDeterministicPayload(size: 512 * 1024, seed: 5)
        let localURL = tmpDir.appendingPathComponent("video.bin")
        try payload.write(to: localURL)
        let remoteTarget = "/srv/video.bin"
        let stagingPath = try SFTPStreamClient.uploadStagingPath(
            for: remoteTarget,
            fileSize: UInt64(payload.count),
            modifiedAt: try modificationDate(of: localURL)
        )

        let fs = SFTPUploadMockFS()
        let (client, done) = try await connectMockServer(
            fs: fs,
            config: .init(maxWriteLength: 64 * 1024, stallAllWrites: true)
        )

        // 1. Cancel with discardStagingOnCancel: false -> keeps staging file for later resume.
        let firstWrite = expectation(description: "staging written before cancellation")
        fs.lock.withLock { fs.onNextWrite = { firstWrite.fulfill() } }
        let task1 = Task {
            try await client.uploadFile(
                localURL: localURL,
                remotePath: remoteTarget,
                allowResume: true,
                discardStagingOnCancel: false
            )
        }
        await fulfillment(of: [firstWrite], timeout: 3)
        XCTAssertGreaterThanOrEqual(fs.lock.withLock { fs.entries[stagingPath]?.data.count ?? 0 }, 64 * 1024)
        task1.cancel()
        do {
            try await task1.value
            XCTFail("Expected cancellation")
        } catch SFTPError.cancelled {}
        XCTAssertNotNil(fs.lock.withLock { fs.entries[stagingPath] }, "Transient cancel must keep .airtty-up-* for resume")

        // 2. Explicit discard removes `.airtty-up-*` and is idempotent.
        try await client.discardUploadStaging(localURL: localURL, remotePath: remoteTarget)
        XCTAssertNil(fs.lock.withLock { fs.entries[stagingPath] })
        try await client.discardUploadStaging(localURL: localURL, remotePath: remoteTarget)

        // 3. Cancel with discardStagingOnCancel: true -> removes `.airtty-up-*` immediately.
        let secondWrite = expectation(description: "staging written before cancellation and discard")
        fs.lock.withLock { fs.onNextWrite = { secondWrite.fulfill() } }
        let task2 = Task {
            try await client.uploadFile(
                localURL: localURL,
                remotePath: remoteTarget,
                allowResume: true,
                discardStagingOnCancel: true
            )
        }
        await fulfillment(of: [secondWrite], timeout: 3)
        XCTAssertGreaterThanOrEqual(fs.lock.withLock { fs.entries[stagingPath]?.data.count ?? 0 }, 64 * 1024)
        task2.cancel()
        do {
            try await task2.value
            XCTFail("Expected cancellation")
        } catch SFTPError.cancelled {}
        XCTAssertNil(fs.lock.withLock { fs.entries[stagingPath] }, "Explicit discard cancel must remove .airtty-up-*")

        client.close()
        await fulfillment(of: [done], timeout: 5)
    }

    func testZeroByteUploadAndAlreadyCompleteStagingPromotion() async throws {
        let tmpDir = makeTempDir("sftp-up-edge")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let emptyURL = tmpDir.appendingPathComponent("empty.marker")
        try Data().write(to: emptyURL)

        let completePayload = makeDeterministicPayload(size: 16 * 1024, seed: 88)
        let completeURL = tmpDir.appendingPathComponent("already.bin")
        try completePayload.write(to: completeURL)
        let completeStaging = try SFTPStreamClient.uploadStagingPath(
            for: "/srv/already.bin",
            fileSize: UInt64(completePayload.count),
            modifiedAt: try modificationDate(of: completeURL)
        )

        let fs = SFTPUploadMockFS()
        fs.entries[completeStaging] = .init(data: completePayload, permissions: 0o100644, isSymlink: false, isDirectory: false)

        let (client, done) = try await connectMockServer(fs: fs, config: .init())
        try await client.uploadFile(localURL: emptyURL, remotePath: "/srv/empty.marker")
        XCTAssertEqual(fs.lock.withLock { fs.entries["/srv/empty.marker"]?.data }, Data())

        fs.resetTrace()
        try await client.uploadFile(localURL: completeURL, remotePath: "/srv/already.bin")
        fs.lock.withLock {
            XCTAssertTrue(fs.writeOffsets.isEmpty, "Complete matching staging file should promote without re-writing")
            XCTAssertEqual(fs.entries["/srv/already.bin"]?.data, completePayload)
            XCTAssertNil(fs.entries[completeStaging])
        }
        client.close()
        await fulfillment(of: [done], timeout: 5)
    }

    private func makeTempDir(_ prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDeterministicPayload(size: Int, seed: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<size {
                ptr[i] = UInt8((i &* 31 &+ seed &* 17 &+ (i >> 9)) & 0xFF)
            }
        }
        return data
    }

    private func modificationDate(of source: URL) throws -> Date {
        let opened = try SFTPStreamClient.openVerifiedLocalUploadSource(at: source)
        try opened.handle.close()
        return opened.modifiedAt
    }

    private func connectMockServer(
        fs: SFTPUploadMockFS,
        config: SFTPUploadMockFS.Config
    ) async throws -> (SFTPStreamClient, XCTestExpectation) {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        var noSigPipe: Int32 = 1
        _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let done = expectation(description: "mock upload SFTP server")
        DispatchQueue.global().async {
            defer {
                _ = Darwin.close(serverFD)
                done.fulfill()
            }
            SFTPUploadMockFS.runServer(fd: serverFD, fs: fs, config: config)
        }
        let client = try await SFTPSocketPairHandle.connect(owning: clientFD)
        return (client, done)
    }
}
