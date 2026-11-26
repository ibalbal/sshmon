import AppKit
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SFTPStagingAndAutoReconnectTests: XCTestCase {

    // MARK: - 1. Crash-Safe owner.json PID Stamping & Orphan Staging Sweep

    func testSweepStagingDirectoriesRemovesDeadPIDSecretsAndEmptyParentsWhilePreservingLiveSessions() throws {
        let sandboxRoot = URL(fileURLWithPath: "/tmp/sm-staging-sweep-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }

        let uid = getuid()
        let deadPID: pid_t = 999_999
        let qlParent = sandboxRoot.appendingPathComponent("sm-ql-\(uid)", isDirectory: true)
        let editParent = sandboxRoot.appendingPathComponent("sm-edit-\(uid)", isDirectory: true)

        // Phase A: Only dead-PID sessions exist -> secrets + session dirs + empty parent dirs removed via rmdir.
        let deadQLSession = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: qlParent,
            components: [UUID().uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: deadQLSession, appPID: deadPID)
        let deadQLSlot = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: deadQLSession,
            components: [UUID().uuidString.lowercased()]
        )
        let deadQLSecret = deadQLSlot.appendingPathComponent(".env.production")
        try Data("DB_PASSWORD=top-secret-ql\n".utf8).write(to: deadQLSecret)
        _ = Darwin.chmod(deadQLSecret.path, mode_t(0o600))

        let deadEditSession = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: editParent,
            components: [UUID().uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: deadEditSession, appPID: deadPID)
        let deadEditSlot = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: deadEditSession,
            components: [UUID().uuidString.lowercased()]
        )
        let deadEditSecret = deadEditSlot.appendingPathComponent(".env.production")
        try Data("API_SECRET=top-secret-edit\n".utf8).write(to: deadEditSecret)
        _ = Darwin.chmod(deadEditSecret.path, mode_t(0o600))

        var ownerStat = stat()
        XCTAssertEqual(Darwin.lstat(deadEditSession.appendingPathComponent(SSHOrphanSweeper.ownerFileName).path, &ownerStat), 0)
        XCTAssertEqual(ownerStat.st_mode & 0o777, 0o600, "owner.json must be stamped with 0600 permissions")

        SSHOrphanSweeper.sweepStagingDirectories(in: sandboxRoot, currentPID: getpid())

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadQLSecret.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadQLSession.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: qlParent.path), "Empty sm-ql-<uid> parent must be removed via rmdir")

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadEditSecret.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadEditSession.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: editParent.path), "Empty sm-edit-<uid> parent must be removed via rmdir")

        // Phase B: Mixed dead-PID, >12h stale unowned, and live currentPID sessions -> live sessions preserved untouched.
        let liveQLSession = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: qlParent,
            components: [UUID().uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: liveQLSession, appPID: getpid())
        let liveQLSlot = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: liveQLSession,
            components: [UUID().uuidString.lowercased()]
        )
        let liveQLSecret = liveQLSlot.appendingPathComponent(".env.production")
        try Data("LIVE_QL=keep\n".utf8).write(to: liveQLSecret)

        let deadQLSession2 = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: qlParent,
            components: [UUID().uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: deadQLSession2, appPID: deadPID)

        let liveEditSession = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: editParent,
            components: [UUID().uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: liveEditSession, appPID: getpid())
        let liveEditSlot = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: liveEditSession,
            components: [UUID().uuidString.lowercased()]
        )
        let liveEditSecret = liveEditSlot.appendingPathComponent(".env.production")
        try Data("LIVE_EDIT=keep\n".utf8).write(to: liveEditSecret)

        let staleUnownedEditSession = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: editParent,
            components: [UUID().uuidString]
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-13 * 3_600)],
            ofItemAtPath: staleUnownedEditSession.path
        )

        let muxTempSandbox = sandboxRoot.appendingPathComponent("temp-mux", isDirectory: true)
        try FileManager.default.createDirectory(at: muxTempSandbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        SSHOrphanSweeper.sweep(in: muxTempSandbox, currentPID: getpid(), stagingRootDirectory: sandboxRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadQLSession2.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleUnownedEditSession.path))

        XCTAssertTrue(FileManager.default.fileExists(atPath: liveQLSecret.path))
        XCTAssertEqual(try String(contentsOf: liveQLSecret, encoding: .utf8), "LIVE_QL=keep\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: liveEditSecret.path))
        XCTAssertEqual(try String(contentsOf: liveEditSecret, encoding: .utf8), "LIVE_EDIT=keep\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: qlParent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: editParent.path))
    }

    // MARK: - 2. Off-MainActor Streaming SHA-256 File Inspector

    func testStreamingFileInspectorRejectsSymlinksAndOversizeAndHashesMultiMegabyteFileOffMainThread() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-inspector-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. O_NOFOLLOW rejects symlinks for both inspectFile and readVerifiedData
        let targetFile = tempDir.appendingPathComponent("real.txt")
        try Data("sensitive-payload".utf8).write(to: targetFile)
        let symlinkFile = tempDir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: targetFile)

        XCTAssertThrowsError(try SFTPExternalEditFileInspector.inspectFile(at: symlinkFile.path, maxBytes: 1_024 * 1_024)) { error in
            guard case SFTPStagingSecurityError.insecureStagedFile = error else {
                XCTFail("Expected SFTPStagingSecurityError.insecureStagedFile, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try SFTPExternalEditFileInspector.readVerifiedData(at: symlinkFile.path, maxBytes: 1_024 * 1_024)) { error in
            guard case SFTPStagingSecurityError.insecureStagedFile = error else {
                XCTFail("Expected SFTPStagingSecurityError.insecureStagedFile, got \(error)")
                return
            }
        }

        // 2. Oversized file throws SFTPError.fileTooLargeForEditor(maxBytes)
        let oversizedURL = tempDir.appendingPathComponent("oversized.bin")
        try Data(repeating: 0x5A, count: 8_193).write(to: oversizedURL)
        XCTAssertThrowsError(try SFTPExternalEditFileInspector.inspectFile(at: oversizedURL.path, maxBytes: 8_192)) { error in
            guard case SFTPError.fileTooLargeForEditor(let limit) = error else {
                XCTFail("Expected SFTPError.fileTooLargeForEditor, got \(error)")
                return
            }
            XCTAssertEqual(limit, 8_192)
        }

        // 3. Multi-megabyte file (>12 chunks of 256 KB + partial tail) hashes accurately off the main thread
        let multiMBSize = 3 * 1_024 * 1_024 + 137_913
        var pattern = [UInt8](repeating: 0, count: multiMBSize)
        for idx in 0..<multiMBSize {
            pattern[idx] = UInt8(truncatingIfNeeded: (idx &* 31) ^ (idx >> 9))
        }
        let payload = Data(pattern)
        let expectedHex = SFTPSecureStaging.sha256Hex(of: payload)
        let largeURL = tempDir.appendingPathComponent("bundle.bin")
        try payload.write(to: largeURL, options: .atomic)

        let largePath = largeURL.path
        let maxBytes = SFTPExternalEditManager.maxExternalEditBytes
        let (ranOnMainThread, byteCount, actualHex) = try await Task.detached(priority: .utility) {
            let onMain = (Darwin.pthread_main_np() != 0)
            let inspected = try SFTPExternalEditFileInspector.inspectFile(at: largePath, maxBytes: maxBytes)
            return (onMain, inspected.byteCount, inspected.sha256Hex)
        }.value

        XCTAssertFalse(ranOnMainThread, "Streaming SHA-256 inspection inside Task.detached must run off the main thread")
        XCTAssertEqual(byteCount, UInt64(multiMBSize))
        XCTAssertEqual(actualHex, expectedHex)
    }

    // MARK: - 3. QuickLook & ExternalEditManager owner.json Stamping & Legacy Uploader Compatibility

    @MainActor
    func testQuickLookAndExternalEditStampOwnerRecordAndPreserveOwnerAcrossSlotPruning() async throws {
        let tempDir = URL(fileURLWithPath: "/tmp/sm-ql-edit-owner-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let qlRoot = tempDir.appendingPathComponent("sm-ql-\(getuid())", isDirectory: true)
        let qlSessionID = UUID()
        let quickLook = SFTPQuickLookController(sessionID: qlSessionID, rootBaseDirectoryURL: qlRoot)

        let entryA = SFTPDirectoryEntry(
            name: "alpha.conf",
            path: "/etc/alpha.conf",
            kind: .regularFile,
            size: 16,
            permissions: 0o100644,
            modifiedAt: Date()
        )
        let entryB = SFTPDirectoryEntry(
            name: "beta.conf",
            path: "/etc/beta.conf",
            kind: .regularFile,
            size: 16,
            permissions: 0o100644,
            modifiedAt: Date()
        )

        let stagedA = try await quickLook.stagePreviewFile(for: entryA) { _, dest in
            try Data("alpha=1\n".utf8).write(to: dest)
        }
        let qlOwnerURL = quickLook.sessionStagingDirectoryURL.appendingPathComponent(SSHOrphanSweeper.ownerFileName)
        let qlOwner = try JSONDecoder().decode(SSHOrphanSweeper.OwnerRecord.self, from: Data(contentsOf: qlOwnerURL))
        XCTAssertEqual(qlOwner.appPID, getpid())

        // Staging a second preview prunes the older slot while keeping owner.json intact.
        let stagedB = try await quickLook.stagePreviewFile(for: entryB) { _, dest in
            try Data("beta=2\n".utf8).write(to: dest)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedB.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: qlOwnerURL.path), "owner.json must survive preview slot pruning")

        quickLook.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: quickLook.sessionStagingDirectoryURL.path))

        // Verify SFTPExternalEditManager stamps owner.json and preserves Data-based UploadHandler compatibility.
        let editRoot = tempDir.appendingPathComponent("sm-edit-\(getuid())", isDirectory: true)
        let editManager = SFTPExternalEditManager(
            sessionID: UUID(),
            rootBaseDirectoryURL: editRoot,
            debounceInterval: 0.03
        )
        var uploadedPayloads: [Data] = []
        let envEntry = SFTPDirectoryEntry(
            name: ".env.production",
            path: "/srv/app/.env.production",
            kind: .regularFile,
            size: 12,
            permissions: 0o100600,
            modifiedAt: Date()
        )

        let item = try await editManager.startExternalEdit(
            for: envEntry,
            launchApplication: false,
            downloader: { _, localURL in
                try Data("PORT=8080\n".utf8).write(to: localURL)
            },
            uploader: { _, _, data in
                uploadedPayloads.append(data)
            }
        )

        let editOwnerURL = editManager.sessionStagingDirectoryURL.appendingPathComponent(SSHOrphanSweeper.ownerFileName)
        var editOwnerStat = stat()
        XCTAssertEqual(Darwin.lstat(editOwnerURL.path, &editOwnerStat), 0)
        XCTAssertEqual(editOwnerStat.st_mode & 0o777, 0o600)
        let editOwner = try JSONDecoder().decode(SSHOrphanSweeper.OwnerRecord.self, from: Data(contentsOf: editOwnerURL))
        XCTAssertEqual(editOwner.appPID, getpid())

        // Saving identical bytes must not trigger spurious uploads.
        try Data("PORT=8080\n".utf8).write(to: item.localURL, options: .atomic)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(uploadedPayloads.count, 0)

        // Saving modified bytes triggers off-MainActor hash detection and invokes uploader.
        try Data("PORT=9090\n".utf8).write(to: item.localURL, options: .atomic)
        for _ in 0..<60 {
            if editManager.activeItems.first?.syncedCount == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(editManager.activeItems.first?.syncedCount, 1)
        XCTAssertEqual(uploadedPayloads, [Data("PORT=9090\n".utf8)])

        editManager.stopAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: editManager.sessionStagingDirectoryURL.path))
    }

    // MARK: - 4. SFTP External Edit Auto-Reconnect on Idle Disconnect & Broken Pipe Retry

    @MainActor
    func testExternalEditAutoReconnectsOnIdleDisconnectAndBrokenPipeSingleRetry() async throws {
        _ = NSApplication.shared
        let tempDir = URL(fileURLWithPath: "/tmp/sm-sftp-autoreconn-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.sshmon.tests.sftp.autoreconn.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let server = ServerDefinition(
            name: "prod-sftp",
            host: "10.0.0.21",
            username: "deploy",
            authentication: .agent,
            usesSSHConfig: false
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            initialServers: [server]
        )
        let workspace = WorkspaceWindowController(model: model, initialHostID: server.id)
        workspace.openSFTP(for: server.id, focus: false)
        let session = try XCTUnwrap(workspace.sftpSession)
        session.stop()

        let transport1 = MockExternalSyncTransport(initialRemoteContent: "NODE_ENV=production\n")
        var queuedReconnectTransports: [MockExternalSyncTransport] = []
        var reconnectCount = 0

        session.externalSyncTransportConnectOverride = {
            reconnectCount += 1
            guard !queuedReconnectTransports.isEmpty else {
                throw SFTPError.disconnected
            }
            return queuedReconnectTransports.removeFirst()
        }
        session.attachTestingExternalSyncTransport(transport1, currentDirectory: "/home/deploy/app")

        let entry = SFTPDirectoryEntry(
            name: ".env.production",
            path: "/home/deploy/app/.env.production",
            kind: .regularFile,
            size: 20,
            permissions: 0o100600,
            modifiedAt: Date()
        )
        let openedItem = await session.openInExternalEditor(entry, launchApplication: false)
        let item = try XCTUnwrap(openedItem)
        let ownerURL = session.externalEditManager.sessionStagingDirectoryURL
            .appendingPathComponent(SSHOrphanSweeper.ownerFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownerURL.path))

        // 1. Idle SFTP disconnect while external editor is open -> saving auto-reconnects and uploads cleanly.
        transport1.isConnected = false
        let transport2 = MockExternalSyncTransport()
        queuedReconnectTransports.append(transport2)

        try Data("NODE_ENV=production\nWORKERS=8\n".utf8).write(to: item.localURL, options: .atomic)
        for _ in 0..<80 {
            if session.activeExternalEdits.first?.syncedCount == 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(reconnectCount, 1)
        XCTAssertEqual(session.status, .connected)
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 1)
        XCTAssertNil(session.activeExternalEdits.first?.lastError)
        XCTAssertEqual(transport2.uploadedStrings, ["NODE_ENV=production\nWORKERS=8\n"])
        XCTAssertEqual(transport2.appliedPermissions, [0o600])

        // 2. Active transport pipe breaks right on write() -> stops broken client, reconnects ONCE, and retries upload.
        transport2.failNextUploadWithBrokenPipe = true
        let transport3 = MockExternalSyncTransport()
        queuedReconnectTransports.append(transport3)

        try Data("NODE_ENV=production\nWORKERS=16\n".utf8).write(to: item.localURL, options: .atomic)
        for _ in 0..<80 {
            if session.activeExternalEdits.first?.syncedCount == 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(transport2.uploadAttempts, 2, "transport2 must see the failed broken-pipe write attempt")
        XCTAssertGreaterThanOrEqual(transport2.closeCount, 1, "Broken transport must be closed before reconnecting")
        XCTAssertEqual(reconnectCount, 2, "Must reconnect exactly once to recover from broken pipe")
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 2)
        XCTAssertNil(session.activeExternalEdits.first?.lastError)
        XCTAssertEqual(transport3.uploadedStrings, ["NODE_ENV=production\nWORKERS=16\n"])

        // 3. Bounded retry: if both initial write and reconnected retry break, reconnects only once (no infinite loop).
        transport3.failNextUploadWithBrokenPipe = true
        let transport4 = MockExternalSyncTransport()
        transport4.failNextUploadWithBrokenPipe = true
        queuedReconnectTransports.append(transport4)

        try Data("NODE_ENV=production\nWORKERS=32\n".utf8).write(to: item.localURL, options: .atomic)
        for _ in 0..<80 {
            if let active = session.activeExternalEdits.first,
               !active.isSyncing,
               active.lastError != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(reconnectCount, 3, "Must only attempt one reconnect per save, never looping endlessly")
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 2)
        XCTAssertNotNil(session.activeExternalEdits.first?.lastError)

        session.stop()
        workspace.forceCloseAndDisconnect()
        await model.shutdown()
    }
}

@MainActor
private final class MockExternalSyncTransport: SFTPExternalSyncTransport {
    var isConnected: Bool = true
    var failNextUploadWithBrokenPipe = false
    private let initialRemoteContent: String
    private(set) var uploadAttempts = 0
    private(set) var uploadedStrings: [String] = []
    private(set) var appliedPermissions: [UInt32] = []
    private(set) var closeCount = 0

    init(initialRemoteContent: String = "") {
        self.initialRemoteContent = initialRemoteContent
    }

    func downloadExternallyEdited(remotePath: String, expectedSize: UInt64?, localURL: URL) async throws {
        guard isConnected else { throw SFTPError.disconnected }
        try FileManager.default.createDirectory(
            at: localURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(initialRemoteContent.utf8).write(to: localURL, options: .atomic)
    }

    func uploadExternallyEdited(localURL: URL, remotePath: String) async throws {
        uploadAttempts += 1
        if failNextUploadWithBrokenPipe {
            failNextUploadWithBrokenPipe = false
            isConnected = false
            throw SFTPError.localFileError("Broken pipe while streaming SFTP write")
        }
        guard isConnected else {
            throw SFTPError.disconnected
        }
        let data = try Data(contentsOf: localURL)
        uploadedStrings.append(String(decoding: data, as: UTF8.self))
    }

    func applyPermissions(_ permissions: UInt32, remotePath: String) async throws {
        guard isConnected else { throw SFTPError.disconnected }
        appliedPermissions.append(permissions)
    }

    func close() {
        closeCount += 1
        isConnected = false
    }
}
