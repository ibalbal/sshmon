import AppKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SFTPQuickLookAndExternalEditTests: XCTestCase {

    // MARK: - 1. Idle System Sleep Prevention During Active Transfers

    @MainActor
    func testSystemSleepPreventionDuringQueuedRunningCancelledCompletedAndStoppedTransfers() async throws {
        let testServer = ServerDefinition(
            id: UUID(), name: "sftp-sleep-test", host: "127.0.0.1", port: 22, username: "deploy"
        )

        let demoSession = SSHSFTPSession(
            defaults: .init(),
            server: testServer, isDemo: true
        )
        demoSession.activate()
        XCTAssertFalse(demoSession.isPreventingSystemSleep)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-sleep-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        if let demoEntry = demoSession.filteredEntries.first(where: { !$0.navigatesAsDirectory }) {
            demoSession.downloadSingleEntry(demoEntry, toExactLocalURL: tempDir.appendingPathComponent("demo-out.txt"))
        }
        XCTAssertFalse(demoSession.isPreventingSystemSleep)
        demoSession.stop()

        let mockServer = ControllableSocketSFTPServer()
        mockServer.setHoldDataTransfers(true)
        let client = try mockServer.startClient()
        defer {
            client.close()
            mockServer.stop()
        }
        try await client.performHandshake()

        let session = SSHSFTPSession(
            defaults: .init(),
            server: testServer, isDemo: false
        )
        await session.attachConnectedClientForTesting(client, currentDirectory: "/remote")
        XCTAssertFalse(session.isPreventingSystemSleep)

        let entry1 = SFTPDirectoryEntry(name: "backup-1.bin", path: "/remote/backup-1.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)
        let entry2 = SFTPDirectoryEntry(name: "backup-2.bin", path: "/remote/backup-2.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)
        let entry3 = SFTPDirectoryEntry(name: "backup-3.bin", path: "/remote/backup-3.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)

        session.downloadSingleEntry(entry1, toExactLocalURL: tempDir.appendingPathComponent("b1.bin"))
        session.downloadSingleEntry(entry2, toExactLocalURL: tempDir.appendingPathComponent("b2.bin"))
        session.downloadSingleEntry(entry3, toExactLocalURL: tempDir.appendingPathComponent("b3.bin"))

        XCTAssertEqual(session.transfers.filter(\.isRunning).count, 2)
        XCTAssertEqual(session.transfers.filter { $0.state == .queued }.count, 1)
        XCTAssertTrue(session.isPreventingSystemSleep, "Must prevent macOS idle sleep while transfers are running/queued")

        let queuedID = try XCTUnwrap(session.transfers.first(where: { $0.state == .queued })?.id)
        let firstRunningID = try XCTUnwrap(session.transfers.first(where: \.isRunning)?.id)
        session.cancelTransfer(queuedID)
        session.cancelTransfer(firstRunningID)
        XCTAssertTrue(session.isPreventingSystemSleep, "Sleep assertion must remain active while remaining transfer runs")

        mockServer.setHoldDataTransfers(false)
        try await waitUntil(timeoutSeconds: 3.0) {
            !session.transfers.contains(where: \.isActive)
        }
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release as soon as all active transfers finish")

        mockServer.setHoldDataTransfers(true)
        session.downloadSingleEntry(entry1, toExactLocalURL: tempDir.appendingPathComponent("b1-cancel.bin"))
        XCTAssertTrue(session.isPreventingSystemSleep)
        let cancelID = try XCTUnwrap(session.transfers.first(where: \.isActive)?.id)
        session.cancelTransfer(cancelID)
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release immediately when last transfer is cancelled")

        let localUpload = tempDir.appendingPathComponent("upload-large.bin")
        try Data(repeating: 0xAB, count: 4_096).write(to: localUpload)
        session.uploadURLs([localUpload], destinationDirectory: "/remote")
        XCTAssertTrue(session.isPreventingSystemSleep)
        session.stop()
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release immediately when session.stop() is called")
    }

    @MainActor
    func testStreamDenialStopsRunningAndQueuedTransfers() async throws {
        let error = AirTTYConnError(
            code: .policyDenied, message: "revoked", stage: .channel, reason: .revoked
        )
        let mockServer = ControllableSocketSFTPServer()
        mockServer.setHoldDataTransfers(true)
        let client = try mockServer.startClient(endError: error)
        let session = SSHSFTPSession(defaults: .init(), server: ServerDefinition(host: "fixture"), isDemo: false)
        defer {
            session.stop()
            mockServer.stop()
        }
        try await client.performHandshake()
        await session.attachConnectedClientForTesting(client)

        let entry = SFTPDirectoryEntry(name: "held.bin", path: "/held.bin", kind: .regularFile, size: 1_024)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<3 {
            session.downloadSingleEntry(entry, toExactLocalURL: directory.appendingPathComponent("download-\(index)"))
        }
        XCTAssertEqual(session.transfers.filter(\.isRunning).count, 2)
        XCTAssertEqual(session.transfers.filter { $0.state == .queued }.count, 1)

        let endObserver = try XCTUnwrap(session.endObserver)
        mockServer.endStream()
        await endObserver.value

        XCTAssertEqual(session.status, .failed)
        XCTAssertEqual(session.streamDenial, error)
        XCTAssertFalse(session.canReconnect)
        XCTAssertFalse(session.isPreventingSystemSleep)
        XCTAssertEqual(session.errorMessage, error.connectionPresentationMessage)
        XCTAssertEqual(session.transfers.map(\.state), Array(repeating: .failed(session.errorMessage), count: 3))
    }

    // MARK: - 2. Native Quick Look Staging, 0700 Permissions, >64 MB Guard & Cleanup

    @MainActor
    func testQuickLookStagingPermissionsOversizeGuardDemoPreviewAndCleanupOnStop() async throws {
        let server = ServerDefinition(
            id: UUID(), name: "prod-ql", host: "10.0.0.12", port: 22, username: "deploy"
        )
        let session = SSHSFTPSession(
            defaults: .init(),
            server: server, isDemo: true
        )
        session.activate()
        session.navigate(to: "/home/deploy")

        let composeEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "docker-compose.yml" }))
        let maybeComposeURL = await session.previewInQuickLook(composeEntry, presentPanel: false)
        let stagedComposeURL = try XCTUnwrap(maybeComposeURL)

        let expectedRootURL = SFTPQuickLookController.defaultRootBaseDirectoryURL()
        let expectedSessionDirPath = expectedRootURL.appendingPathComponent(session.id.uuidString, isDirectory: true).path
        XCTAssertEqual(session.quickLookController.sessionStagingDirectoryURL.path, expectedSessionDirPath)
        XCTAssertTrue(stagedComposeURL.path.hasPrefix(expectedSessionDirPath + "/"))
        XCTAssertEqual(stagedComposeURL.lastPathComponent, "docker-compose.yml", "Exact filename must be preserved for Quick Look UTType inference")

        assertSecureDirectory0700(atPath: expectedRootURL.path)
        assertSecureDirectory0700(atPath: expectedSessionDirPath)
        assertSecureDirectory0700(atPath: stagedComposeURL.deletingLastPathComponent().path)
        assertSecureRegularFile0600(atPath: stagedComposeURL.path)

        let previewText = try String(contentsOf: stagedComposeURL, encoding: .utf8)
        XCTAssertTrue(previewText.contains("ghcr.io/acme/api"))

        XCTAssertEqual(session.quickLookController.numberOfPreviewItems(in: nil), 1)
        let qlItem = try XCTUnwrap(session.quickLookController.previewPanel(nil, previewItemAt: 0))
        XCTAssertEqual(qlItem.previewItemURL, stagedComposeURL)

        let previousSlotDir = stagedComposeURL.deletingLastPathComponent()
        let deployScript = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        let maybeScriptURL = await session.previewInQuickLook(deployScript, presentPanel: false)
        let stagedScriptURL = try XCTUnwrap(maybeScriptURL)
        XCTAssertEqual(stagedScriptURL.lastPathComponent, "deploy.sh")
        XCTAssertFalse(FileManager.default.fileExists(atPath: previousSlotDir.path), "Previous preview slot should be pruned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedScriptURL.path))

        session.navigate(to: "/home/deploy/backups")
        let hugeDump = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "postgres-2026-11.sql.gz" }))
        XCTAssertGreaterThan(hugeDump.size ?? 0, SFTPQuickLookController.maxQuickLookBytes)
        let rejectedURL = await session.previewInQuickLook(hugeDump, presentPanel: false)
        XCTAssertNil(rejectedURL)
        XCTAssertEqual(session.errorMessage, "文件较大（超过 64 MB），请直接下载到本地后查看。")

        let symlinkTestBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-ql-symlink-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkTestBase, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: symlinkTestBase) }
        let realTarget = symlinkTestBase.appendingPathComponent("real-target", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let evilLink = symlinkTestBase.appendingPathComponent("evil-session")
        try FileManager.default.createSymbolicLink(at: evilLink, withDestinationURL: realTarget)
        XCTAssertThrowsError(
            try SFTPSecureStaging.ensureSecureDirectoryChain(root: symlinkTestBase, components: ["evil-session"])
        )

        session.stop()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedSessionDirPath),
            "session.stop() must completely remove the session's Quick Look staging directory"
        )
        XCTAssertEqual(session.quickLookController.numberOfPreviewItems(in: nil), 0)
        XCTAssertNil(session.quickLookController.currentPreviewURL)
    }

    // MARK: - Shared Helpers

    func assertSecureDirectory0700(atPath path: String, file: StaticString = #filePath, line: UInt = #line) {
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0, "Expected directory at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR, "Expected real directory (not symlink) at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_uid, getuid(), "Expected directory owner == getuid()", file: file, line: line)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "Expected 0700 permissions on \(path)", file: file, line: line)
    }

    func assertSecureRegularFile0600(atPath path: String, file: StaticString = #filePath, line: UInt = #line) {
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0, "Expected regular file at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG, "Expected regular file (not symlink) at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_uid, getuid(), "Expected file owner == getuid()", file: file, line: line)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "Expected 0600 permissions on \(path)", file: file, line: line)
    }

    @MainActor
    func waitUntil(
        timeoutSeconds: TimeInterval,
        condition: @MainActor @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Timed out waiting for expected condition")
    }
}

private final class ControllableSocketSFTPServer: @unchecked Sendable {
    private let lock = NSLock()
    private var holdDataTransfers = false
    private var heldReplies: [() -> Void] = []
    private var stopped = false
    private var peer: FileHandle?

    func setHoldDataTransfers(_ hold: Bool) {
        let pendingToRelease: [() -> Void] = lock.withLock {
            holdDataTransfers = hold
            guard !hold else { return [] }
            let copy = heldReplies
            heldReplies.removeAll()
            return copy
        }
        for reply in pendingToRelease { reply() }
    }

    func startClient(endError: AirTTYConnError? = nil) throws -> SFTPStreamClient {
        let (client, server) = try makeAppTestSFTPSocketPair(endError: endError)
        lock.withLock { peer = server }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serveLoop(peer: server)
        }
        return SFTPStreamClient(handle: client)
    }

    func endStream() {
        lock.withLock {
            if let peer {
                _ = Darwin.shutdown(peer.fileDescriptor, SHUT_WR)
            }
        }
    }

    func stop() {
        lock.withLock {
            stopped = true
            heldReplies.removeAll()
            if let peer {
                _ = Darwin.shutdown(peer.fileDescriptor, SHUT_RDWR)
                self.peer = nil
            }
        }
    }

    private func serveLoop(peer: FileHandle) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while !lock.withLock({ stopped }) {
            let count = Darwin.recv(peer.fileDescriptor, &chunk, chunk.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            buffer.append(contentsOf: chunk.prefix(count))
            while buffer.count >= 5 {
                let b0 = UInt32(buffer[buffer.startIndex])
                let b1 = UInt32(buffer[buffer.startIndex + 1])
                let b2 = UInt32(buffer[buffer.startIndex + 2])
                let b3 = UInt32(buffer[buffer.startIndex + 3])
                let packetLen = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
                guard buffer.count >= 4 + packetLen else { break }
                let typeByte = buffer[buffer.startIndex + 4]
                let payload = Data(buffer[(buffer.startIndex + 5)..<(buffer.startIndex + 4 + packetLen)])
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + 4 + packetLen))
                handlePacket(type: typeByte, payload: payload, writeHandle: peer)
            }
        }
    }

    private func handlePacket(type: UInt8, payload: Data, writeHandle: FileHandle) {
        var r = SFTPBufferReader(payload)
        switch type {
        case 1:
            var w = SFTPBufferWriter(); w.writeUInt32(3)
            sendFramed(w.framedPacket(type: .version), to: writeHandle)
        case 16:
            guard let reqID = try? r.readUInt32(), let path = try? r.readString() else { return }
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID); w.writeUInt32(1)
            w.writeString(SFTPPath.normalize(path == "." ? "/remote" : path))
            w.writeString(""); w.writeAttributes(SFTPFileAttributes(permissions: 0o040755))
            sendFramed(w.framedPacket(type: .name), to: writeHandle)
        case 11:
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeData(Data("dir".utf8))
            sendFramed(w.framedPacket(type: .handle), to: writeHandle)
        case 12:
            guard let reqID = try? r.readUInt32() else { return }
            sendStatus(reqID: reqID, code: SFTPError.statusEOF, to: writeHandle)
        case 3:
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeData(Data("file".utf8))
            sendFramed(w.framedPacket(type: .handle), to: writeHandle)
        case 4:
            guard let reqID = try? r.readUInt32() else { return }
            sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle)
        case 5:
            guard let reqID = try? r.readUInt32(), (try? r.readData()) != nil, let offset = try? r.readUInt64() else { return }
            enqueueOrRunDataReply { [weak self] in
                guard let self else { return }
                if offset == 0 {
                    var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeData(Data(repeating: 0x41, count: 1_024))
                    self.sendFramed(w.framedPacket(type: .data), to: writeHandle)
                } else {
                    self.sendStatus(reqID: reqID, code: SFTPError.statusEOF, to: writeHandle)
                }
            }
        case 6:
            guard let reqID = try? r.readUInt32() else { return }
            enqueueOrRunDataReply { [weak self] in self?.sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle) }
        case 17, 7:
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter(); w.writeUInt32(reqID)
            w.writeAttributes(SFTPFileAttributes(size: 1_024, permissions: 0o100644))
            sendFramed(w.framedPacket(type: .attrs), to: writeHandle)
        default:
            if let reqID = try? r.readUInt32() { sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle) }
        }
    }

    private func enqueueOrRunDataReply(_ reply: @escaping () -> Void) {
        let shouldRunNow = lock.withLock { () -> Bool in
            if holdDataTransfers && !stopped { heldReplies.append(reply); return false }
            return !stopped
        }
        if shouldRunNow { reply() }
    }

    private func sendStatus(reqID: UInt32, code: UInt32, to writeHandle: FileHandle) {
        var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeUInt32(code); w.writeString(""); w.writeString("")
        sendFramed(w.framedPacket(type: .status), to: writeHandle)
    }

    private func sendFramed(_ data: Data, to writeHandle: FileHandle) {
        lock.withLock { guard !stopped else { return }; try? writeHandle.write(contentsOf: data) }
    }
}
