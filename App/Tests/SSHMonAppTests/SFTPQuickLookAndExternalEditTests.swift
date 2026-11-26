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
            id: UUID(),
            name: "sftp-sleep-test",
            host: "127.0.0.1",
            port: 22,
            username: "deploy"
        )

        // Demo session must never hold macOS idle system sleep assertions.
        let demoSession = SSHSFTPSession(
            server: testServer,
            isDemo: true,
            presenter: AuthenticationPresenter()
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

        // Non-demo session backed by a controllable SFTP v3 pipe server so we can deterministically inspect
        // queued + running states without timing races.
        let mockServer = ControllablePipeSFTPServer()
        mockServer.setHoldDataTransfers(true)
        let client = mockServer.startClient()
        defer {
            client.close()
            mockServer.stop()
        }
        try await client.performHandshake()

        let session = SSHSFTPSession(
            server: testServer,
            isDemo: false,
            presenter: AuthenticationPresenter()
        )
        await session.attachConnectedClientForTesting(client, currentDirectory: "/remote")
        XCTAssertFalse(session.isPreventingSystemSleep)

        let entry1 = SFTPDirectoryEntry(name: "backup-1.bin", path: "/remote/backup-1.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)
        let entry2 = SFTPDirectoryEntry(name: "backup-2.bin", path: "/remote/backup-2.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)
        let entry3 = SFTPDirectoryEntry(name: "backup-3.bin", path: "/remote/backup-3.bin", kind: .regularFile, size: 1_024, permissions: 0o100644)

        // Enqueue 3 concurrent downloads (maxConcurrentTransfers == 2 -> 2 running + 1 queued)
        session.downloadSingleEntry(entry1, toExactLocalURL: tempDir.appendingPathComponent("b1.bin"))
        session.downloadSingleEntry(entry2, toExactLocalURL: tempDir.appendingPathComponent("b2.bin"))
        session.downloadSingleEntry(entry3, toExactLocalURL: tempDir.appendingPathComponent("b3.bin"))

        XCTAssertEqual(session.transfers.filter(\.isRunning).count, 2)
        XCTAssertEqual(session.transfers.filter { $0.state == .queued }.count, 1)
        XCTAssertTrue(session.isPreventingSystemSleep, "Must prevent macOS idle sleep while transfers are running/queued")

        // Cancel the queued transfer and one running transfer -> 1 transfer still running -> sleep still prevented
        let queuedID = try XCTUnwrap(session.transfers.first(where: { $0.state == .queued })?.id)
        let firstRunningID = try XCTUnwrap(session.transfers.first(where: \.isRunning)?.id)
        session.cancelTransfer(queuedID)
        session.cancelTransfer(firstRunningID)
        XCTAssertTrue(session.isPreventingSystemSleep, "Sleep assertion must remain active while remaining transfer runs")

        // Release server gate so the remaining running transfer finishes -> sleep assertion must release immediately
        mockServer.setHoldDataTransfers(false)
        try await waitUntil(timeoutSeconds: 3.0) {
            !session.transfers.contains(where: \.isActive)
        }
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release as soon as all active transfers finish")

        // Start a new gated transfer and cancel it directly -> sleep assertion releases immediately on cancellation
        mockServer.setHoldDataTransfers(true)
        session.downloadSingleEntry(entry1, toExactLocalURL: tempDir.appendingPathComponent("b1-cancel.bin"))
        XCTAssertTrue(session.isPreventingSystemSleep)
        let cancelID = try XCTUnwrap(session.transfers.first(where: \.isActive)?.id)
        session.cancelTransfer(cancelID)
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release immediately when last transfer is cancelled")

        // Start another gated transfer and call stop() -> sleep assertion releases immediately on stop()
        let localUpload = tempDir.appendingPathComponent("upload-large.bin")
        try Data(repeating: 0xAB, count: 4_096).write(to: localUpload)
        session.uploadURLs([localUpload], destinationDirectory: "/remote")
        XCTAssertTrue(session.isPreventingSystemSleep)
        session.stop()
        XCTAssertFalse(session.isPreventingSystemSleep, "Sleep assertion must release immediately when session.stop() is called")
    }

    // MARK: - 2. Native Quick Look Staging, 0700 Permissions, >64 MB Guard & Cleanup

    @MainActor
    func testQuickLookStagingPermissionsOversizeGuardDemoPreviewAndCleanupOnStop() async throws {
        let server = ServerDefinition(
            id: UUID(),
            name: "prod-ql",
            host: "10.0.0.12",
            port: 22,
            username: "deploy"
        )
        let session = SSHSFTPSession(
            server: server,
            isDemo: true,
            presenter: AuthenticationPresenter()
        )
        session.activate()
        session.navigate(to: "/home/deploy")

        let composeEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "docker-compose.yml" }))
        let maybeComposeURL = await session.previewInQuickLook(composeEntry, presentPanel: false)
        let stagedComposeURL = try XCTUnwrap(maybeComposeURL)

        // Verify staging path lives under /tmp/sm-ql-<uid>/<sessionID>/<slot>/docker-compose.yml
        let expectedSessionDirPath = "/tmp/sm-ql-\(getuid())/\(session.id.uuidString)"
        XCTAssertEqual(session.quickLookController.sessionStagingDirectoryURL.path, expectedSessionDirPath)
        XCTAssertTrue(stagedComposeURL.path.hasPrefix(expectedSessionDirPath + "/"))
        XCTAssertEqual(stagedComposeURL.lastPathComponent, "docker-compose.yml", "Exact filename must be preserved for Quick Look UTType inference")

        // Verify 0700 directory permissions, non-symlink, and uid ownership on root, session, and slot directories
        assertSecureDirectory0700(atPath: "/tmp/sm-ql-\(getuid())")
        assertSecureDirectory0700(atPath: expectedSessionDirPath)
        assertSecureDirectory0700(atPath: stagedComposeURL.deletingLastPathComponent().path)
        assertSecureRegularFile0600(atPath: stagedComposeURL.path)

        let previewText = try String(contentsOf: stagedComposeURL, encoding: .utf8)
        XCTAssertTrue(previewText.contains("ghcr.io/acme/api"))

        // Verify QLPreviewPanelDataSource returns the staged item
        XCTAssertEqual(session.quickLookController.numberOfPreviewItems(in: nil), 1)
        let qlItem = try XCTUnwrap(session.quickLookController.previewPanel(nil, previewItemAt: 0))
        XCTAssertEqual(qlItem.previewItemURL, stagedComposeURL)

        // Previewing a second file updates currentPreviewURL and prunes the previous slot directory
        let previousSlotDir = stagedComposeURL.deletingLastPathComponent()
        let deployScript = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        let maybeScriptURL = await session.previewInQuickLook(deployScript, presentPanel: false)
        let stagedScriptURL = try XCTUnwrap(maybeScriptURL)
        XCTAssertEqual(stagedScriptURL.lastPathComponent, "deploy.sh")
        XCTAssertFalse(FileManager.default.fileExists(atPath: previousSlotDir.path), "Previous preview slot should be pruned")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedScriptURL.path))

        // >64 MB size guard must reject oversized files cleanly with friendly message and without staging
        session.navigate(to: "/home/deploy/backups")
        let hugeDump = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "postgres-2026-11.sql.gz" }))
        XCTAssertGreaterThan(hugeDump.size ?? 0, SFTPQuickLookController.maxQuickLookBytes)
        let rejectedURL = await session.previewInQuickLook(hugeDump, presentPanel: false)
        XCTAssertNil(rejectedURL)
        XCTAssertEqual(session.errorMessage, "文件较大（超过 64 MB），请直接下载到本地后查看。")

        // Symlink defence check on staging directory helper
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

        // Calling stop() must completely remove /tmp/sm-ql-<uid>/<sessionID>/
        session.stop()
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedSessionDirPath),
            "session.stop() must completely remove the session's Quick Look staging directory"
        )
        XCTAssertEqual(session.quickLookController.numberOfPreviewItems(in: nil), 0)
        XCTAssertNil(session.quickLookController.currentPreviewURL)
    }

    // MARK: - 3. External Local Editor Watcher (In-Place + Atomic Rename + Debounce + Unchanged Guard + Cleanup)

    @MainActor
    func testExternalEditorInPlaceAndAtomicRenameAutoReuploadDebouncingAndStopCleanup() async throws {
        let candidates = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server", "/usr/lib/ssh/sftp-server"]
        guard let sftpServerPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            try await runExternalEditorAssertionsInDemoMode()
            return
        }

        let remoteRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-extedit-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteRoot) }

        let remoteScriptURL = remoteRoot.appendingPathComponent("deploy.sh")
        let initialContent = "#!/usr/bin/env bash\necho v1\n"
        try Data(initialContent.utf8).write(to: remoteScriptURL)
        _ = Darwin.chmod(remoteScriptURL.path, mode_t(0o755))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sftpServerPath)
        let toServer = Pipe()
        let fromServer = Pipe()
        proc.standardInput = toServer
        proc.standardOutput = fromServer
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        try? toServer.fileHandleForReading.close()
        try? fromServer.fileHandleForWriting.close()

        let client = SSHSFTPClient(
            writeHandle: toServer.fileHandleForWriting,
            readHandle: fromServer.fileHandleForReading,
            process: proc
        )
        defer { client.close() }
        try await client.performHandshake()
        let canonicalRemoteDir = try await client.realPath(remoteRoot.path)

        let server = ServerDefinition(
            id: UUID(),
            name: "extedit-node",
            host: "127.0.0.1",
            port: 22,
            username: "deploy"
        )
        let session = SSHSFTPSession(
            server: server,
            isDemo: false,
            presenter: AuthenticationPresenter()
        )

        var openedLaunches: [(fileURL: URL, appURL: URL?)] = []
        session.externalEditManager.applicationOpener = { fileURL, appURL in
            openedLaunches.append((fileURL, appURL))
        }

        await session.attachConnectedClientForTesting(client, currentDirectory: canonicalRemoteDir)
        let scriptEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        XCTAssertEqual(scriptEntry.octalPermissions, "755")

        // 1. Open in external editor (simulating custom application selection)
        let chosenApp = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let maybeEditItem = await session.openInExternalEditor(scriptEntry, applicationURL: chosenApp)
        let editItem = try XCTUnwrap(maybeEditItem)
        XCTAssertEqual(openedLaunches.count, 1)
        XCTAssertEqual(openedLaunches.first?.fileURL, editItem.localURL)
        XCTAssertEqual(openedLaunches.first?.appURL, chosenApp)

        let expectedEditSessionDir = "/tmp/sm-edit-\(getuid())/\(session.id.uuidString)"
        XCTAssertTrue(editItem.localURL.path.hasPrefix(expectedEditSessionDir + "/"))
        XCTAssertEqual(editItem.localURL.lastPathComponent, "deploy.sh")
        assertSecureDirectory0700(atPath: "/tmp/sm-edit-\(getuid())")
        assertSecureDirectory0700(atPath: expectedEditSessionDir)
        assertSecureDirectory0700(atPath: editItem.localURL.deletingLastPathComponent().path)
        assertSecureRegularFile0600(atPath: editItem.localURL.path)
        XCTAssertEqual(session.activeExternalEdits.count, 1)
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 0)

        // 2. Touching attributes or saving identical content must NOT trigger spurious upload
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: editItem.localURL.path)
        let sameHandle = try FileHandle(forWritingTo: editItem.localURL)
        try sameHandle.truncate(atOffset: 0)
        try sameHandle.write(contentsOf: Data(initialContent.utf8))
        try sameHandle.close()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(
            session.activeExternalEdits.first?.syncedCount,
            0,
            "Opening/touching or saving identical SHA-256 content must NOT re-upload"
        )

        // 3. Rapid burst of in-place writes coalesces via 250ms debounce and uploads final content preserving 0755 permissions
        let originalInode = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        for idx in 1...3 {
            let fh = try FileHandle(forWritingTo: editItem.localURL)
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data("#!/usr/bin/env bash\necho burst-\(idx)\n".utf8))
            try fh.close()
            try await Task.sleep(for: .milliseconds(30))
        }
        let inPlaceFinal = "#!/usr/bin/env bash\necho v2-inplace-final\n"
        do {
            let fh = try FileHandle(forWritingTo: editItem.localURL)
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data(inPlaceFinal.utf8))
            try fh.close()
        }
        let afterInPlaceInode = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        XCTAssertEqual(afterInPlaceInode, originalInode, "In-place write keeps the same inode")

        try await waitUntil(timeoutSeconds: 3.0) {
            session.activeExternalEdits.first?.syncedCount == 1
        }
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 1, "Rapid writes within debounce window must coalesce into 1 upload")
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), inPlaceFinal)
        XCTAssertEqual(session.statusMessage, "已自动回传远端：deploy.sh")
        var remoteStat = stat()
        XCTAssertEqual(lstat(remoteScriptURL.path, &remoteStat), 0)
        XCTAssertEqual(remoteStat.st_mode & 0o777, 0o755, "Remote executable permissions (0755) must be preserved after re-upload")
        XCTAssertEqual(
            session.filteredEntries.first(where: { $0.name == "deploy.sh" })?.size,
            UInt64(inPlaceFinal.utf8.count),
            "Directory listing size must refresh automatically when viewing parent directory"
        )

        // 4. Atomic save #1 via FileManager.replaceItemAt (replaces inode like Cocoa / NSDocument editors)
        let externalTemp1 = remoteRoot.appendingPathComponent(".tmp-atomic-1")
        let atomicContent1 = "#!/usr/bin/env bash\necho v3-atomic-replaceItemAt\n"
        try Data(atomicContent1.utf8).write(to: externalTemp1)
        _ = try FileManager.default.replaceItemAt(editItem.localURL, withItemAt: externalTemp1)
        let replacedInode1 = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        XCTAssertNotEqual(replacedInode1, originalInode, "Atomic replaceItemAt replaces the file inode")

        try await waitUntil(timeoutSeconds: 3.0) {
            session.activeExternalEdits.first?.syncedCount == 2
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), atomicContent1)
        XCTAssertEqual(lstat(remoteScriptURL.path, &remoteStat), 0)
        XCTAssertEqual(remoteStat.st_mode & 0o777, 0o755)

        // 5. Atomic save #2 via sibling temp file + POSIX rename(2) (VS Code / Cursor / Zed / Vim pattern)
        let watchDir = editItem.localURL.deletingLastPathComponent()
        let siblingTemp = watchDir.appendingPathComponent(".deploy.sh.vscode-tmp")
        let atomicContent2 = "#!/usr/bin/env bash\necho v4-atomic-posix-rename\n"
        try Data(atomicContent2.utf8).write(to: siblingTemp)
        XCTAssertEqual(Darwin.rename(siblingTemp.path, editItem.localURL.path), 0)
        let replacedInode2 = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        XCTAssertNotEqual(replacedInode2, replacedInode1)

        try await waitUntil(timeoutSeconds: 3.0) {
            session.activeExternalEdits.first?.syncedCount == 3
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), atomicContent2)

        // 6. Subsequent in-place write AFTER atomic renames proves fileSource was re-armed onto the new inode
        let postRenameInPlace = "#!/usr/bin/env bash\necho v5-inplace-after-atomic-rename\n"
        do {
            let fh = try FileHandle(forWritingTo: editItem.localURL)
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data(postRenameInPlace.utf8))
            try fh.close()
        }
        try await waitUntil(timeoutSeconds: 3.0) {
            session.activeExternalEdits.first?.syncedCount == 4
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), postRenameInPlace)

        // 7. Oversized (>32 MB) file guard for external editor
        let oversizedEntry = SFTPDirectoryEntry(
            name: "huge.tar",
            path: SFTPPath.join(canonicalRemoteDir, "huge.tar"),
            kind: .regularFile,
            size: SFTPExternalEditManager.maxExternalEditBytes + 1_024
        )
        let rejectedEdit = await session.openInExternalEditor(oversizedEntry, launchApplication: false)
        XCTAssertNil(rejectedEdit)
        XCTAssertEqual(session.errorMessage, SFTPExternalEditManager.fileTooLargeMessage)

        // 8. session.stop() tears down watchers and deletes /tmp/sm-edit-<uid>/<sessionID>/
        session.stop()
        XCTAssertTrue(session.activeExternalEdits.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedEditSessionDir),
            "session.stop() must completely remove /tmp/sm-edit-<uid>/<sessionID>/"
        )
    }

    @MainActor
    func testQuickLookSelectionSwitchingMultiWatchStopAndSymlinkSwapDefense() async throws {
        let server = ServerDefinition(id: UUID(), name: "prod-multi", host: "10.0.0.8", port: 22, username: "deploy")
        let session = SSHSFTPSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.externalEditManager.applicationOpener = { _, _ in }
        session.activate()
        session.navigate(to: "/home/deploy/app")

        // 1. Verify Quick Look preserves exact extensions across selection switches (.yaml -> .bin)
        let yamlEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "config.yaml" }))
        let binEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "server.bin" }))

        session.toggleQuickLook(for: yamlEntry, presentPanel: false)
        try await waitUntil(timeoutSeconds: 2.0) {
            session.quickLookController.currentPreviewRemotePath == yamlEntry.path
        }
        XCTAssertEqual(session.quickLookController.currentPreviewURL?.lastPathComponent, "config.yaml")

        let binURL = await session.previewInQuickLook(binEntry, presentPanel: false)
        XCTAssertEqual(binURL?.lastPathComponent, "server.bin")
        XCTAssertEqual(session.quickLookController.currentPreviewRemotePath, binEntry.path)

        // 2. Multi-file external edit + individual stopExternalEdit + symlink-swap upload rejection
        let secretOutside = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-outside-secret-\(UUID().uuidString).txt")
        try Data("DO_NOT_EXFILTRATE".utf8).write(to: secretOutside)
        defer { try? FileManager.default.removeItem(at: secretOutside) }

        let rawItem1 = await session.openInExternalEditor(yamlEntry)
        let item1 = try XCTUnwrap(rawItem1)
        session.showHiddenFiles = true
        let envEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == ".env.production" }))
        let rawItem2 = await session.openInExternalEditor(envEntry)
        let item2 = try XCTUnwrap(rawItem2)
        XCTAssertEqual(session.activeExternalEdits.count, 2)

        // Replace item1.localURL with a symlink pointing outside staging -> must be rejected by lstat!
        try FileManager.default.removeItem(at: item1.localURL)
        try FileManager.default.createSymbolicLink(at: item1.localURL, withDestinationURL: secretOutside)
        try await Task.sleep(for: .milliseconds(450))
        let postSwapItem1 = try XCTUnwrap(session.activeExternalEdits.first(where: { $0.id == item1.id }))
        XCTAssertEqual(postSwapItem1.syncedCount, 0, "Symlink swap in /tmp staging must never be uploaded to remote server")
        XCTAssertNotNil(postSwapItem1.lastError)

        // Stop single watch removes only its watch directory while keeping item2 active
        let item1WatchDir = item1.localURL.deletingLastPathComponent()
        let item2WatchDir = item2.localURL.deletingLastPathComponent()
        session.stopExternalEdit(item1.id)
        XCTAssertEqual(session.activeExternalEdits.map(\.id), [item2.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: item1WatchDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item2WatchDir.path))

        session.stopAllExternalEdits()
        XCTAssertTrue(session.activeExternalEdits.isEmpty)
        session.stop()
    }

    // MARK: - Helpers

    @MainActor
    private func runExternalEditorAssertionsInDemoMode() async throws {
        let server = ServerDefinition(id: UUID(), name: "demo-edit", host: "127.0.0.1", port: 22, username: "deploy")
        let session = SSHSFTPSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.externalEditManager.applicationOpener = { _, _ in }
        session.activate()
        session.navigate(to: "/home/deploy")

        let entry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        let maybeDemoEditItem = await session.openInExternalEditor(entry)
        let editItem = try XCTUnwrap(maybeDemoEditItem)
        let expectedSessionDir = "/tmp/sm-edit-\(getuid())/\(session.id.uuidString)"
        assertSecureDirectory0700(atPath: expectedSessionDir)
        assertSecureRegularFile0600(atPath: editItem.localURL.path)

        let fh = try FileHandle(forWritingTo: editItem.localURL)
        try fh.truncate(atOffset: 0)
        try fh.write(contentsOf: Data("#!/bin/sh\necho updated-inplace\n".utf8))
        try fh.close()
        try await waitUntil(timeoutSeconds: 3.0) { session.activeExternalEdits.first?.syncedCount == 1 }

        let sibling = editItem.localURL.deletingLastPathComponent().appendingPathComponent(".tmp-save")
        try Data("#!/bin/sh\necho updated-atomic\n".utf8).write(to: sibling)
        XCTAssertEqual(Darwin.rename(sibling.path, editItem.localURL.path), 0)
        try await waitUntil(timeoutSeconds: 3.0) { session.activeExternalEdits.first?.syncedCount == 2 }
        XCTAssertEqual(session.statusMessage, "已自动回传远端：deploy.sh")

        session.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedSessionDir))
    }

    private func assertSecureDirectory0700(atPath path: String, file: StaticString = #filePath, line: UInt = #line) {
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0, "Expected directory at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR, "Expected real directory (not symlink) at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_uid, getuid(), "Expected directory owner == getuid()", file: file, line: line)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "Expected 0700 permissions on \(path)", file: file, line: line)
    }

    private func assertSecureRegularFile0600(atPath path: String, file: StaticString = #filePath, line: UInt = #line) {
        var st = stat()
        XCTAssertEqual(lstat(path, &st), 0, "Expected regular file at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG, "Expected regular file (not symlink) at \(path)", file: file, line: line)
        XCTAssertEqual(st.st_uid, getuid(), "Expected file owner == getuid()", file: file, line: line)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "Expected 0600 permissions on \(path)", file: file, line: line)
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(), "Timed out waiting for expected condition")
    }
}

// MARK: - Minimal Controllable SFTP v3 Pipe Responder for Deterministic Transfer Queue & Sleep Tests

private final class ControllablePipeSFTPServer: @unchecked Sendable {
    private let lock = NSLock()
    private var holdDataTransfers = false
    private var heldReplies: [() -> Void] = []
    private var stopped = false
    private var serverReadHandle: FileHandle?
    private var serverWriteHandle: FileHandle?

    func setHoldDataTransfers(_ hold: Bool) {
        let pendingToRelease: [() -> Void] = lock.withLock {
            holdDataTransfers = hold
            guard !hold else { return [] }
            let copy = heldReplies
            heldReplies.removeAll()
            return copy
        }
        for reply in pendingToRelease {
            reply()
        }
    }

    func startClient() -> SSHSFTPClient {
        let clientToServer = Pipe()
        let serverToClient = Pipe()
        let sRead = clientToServer.fileHandleForReading
        let sWrite = serverToClient.fileHandleForWriting
        _ = fcntl(sWrite.fileDescriptor, F_SETNOSIGPIPE, 1)
        lock.withLock {
            serverReadHandle = sRead
            serverWriteHandle = sWrite
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serveLoop(readHandle: sRead, writeHandle: sWrite)
        }

        return SSHSFTPClient(
            writeHandle: clientToServer.fileHandleForWriting,
            readHandle: serverToClient.fileHandleForReading
        )
    }

    func stop() {
        let (r, w, pending) = lock.withLock { () -> (FileHandle?, FileHandle?, [() -> Void]) in
            stopped = true
            let copy = heldReplies
            heldReplies.removeAll()
            return (serverReadHandle, serverWriteHandle, copy)
        }
        for item in pending { item() }
        try? r?.close()
        try? w?.close()
    }

    private func serveLoop(readHandle: FileHandle, writeHandle: FileHandle) {
        var buffer = Data()
        while true {
            let isStopped = lock.withLock { stopped }
            if isStopped { break }
            let chunk = readHandle.availableData
            guard !chunk.isEmpty else {
                break
            }
            buffer.append(chunk)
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
                handlePacket(type: typeByte, payload: payload, writeHandle: writeHandle)
            }
        }
    }

    private func handlePacket(type: UInt8, payload: Data, writeHandle: FileHandle) {
        switch type {
        case 1: // SSH_FXP_INIT
            var w = SFTPBufferWriter()
            w.writeUInt32(3)
            sendFramed(w.framedPacket(type: .version), to: writeHandle)

        case 16: // SSH_FXP_REALPATH
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32(), let path = try? r.readString() else { return }
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID)
            w.writeUInt32(1)
            w.writeString(SFTPPath.normalize(path == "." ? "/remote" : path))
            w.writeString("")
            w.writeAttributes(SFTPFileAttributes(permissions: 0o040755))
            sendFramed(w.framedPacket(type: .name), to: writeHandle)

        case 11: // SSH_FXP_OPENDIR
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID)
            w.writeData(Data("dir".utf8))
            sendFramed(w.framedPacket(type: .handle), to: writeHandle)

        case 12: // SSH_FXP_READDIR -> EOF
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            sendStatus(reqID: reqID, code: SFTPError.statusEOF, to: writeHandle)

        case 3: // SSH_FXP_OPEN
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID)
            w.writeData(Data("file".utf8))
            sendFramed(w.framedPacket(type: .handle), to: writeHandle)

        case 4: // SSH_FXP_CLOSE
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle)

        case 5: // SSH_FXP_READ
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32(),
                  (try? r.readData()) != nil,
                  let offset = try? r.readUInt64() else { return }
            let respond = { [weak self] in
                guard let self else { return }
                if offset == 0 {
                    var w = SFTPBufferWriter()
                    w.writeUInt32(reqID)
                    w.writeData(Data(repeating: 0x41, count: 1_024))
                    self.sendFramed(w.framedPacket(type: .data), to: writeHandle)
                } else {
                    self.sendStatus(reqID: reqID, code: SFTPError.statusEOF, to: writeHandle)
                }
            }
            enqueueOrRunDataReply(respond)

        case 6: // SSH_FXP_WRITE
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            let respond: () -> Void = { [weak self] in
                self?.sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle)
            }
            enqueueOrRunDataReply(respond)

        case 17, 7: // SSH_FXP_STAT / LSTAT
            var r = SFTPBufferReader(payload)
            guard let reqID = try? r.readUInt32() else { return }
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID)
            w.writeAttributes(SFTPFileAttributes(size: 1_024, permissions: 0o100644))
            sendFramed(w.framedPacket(type: .attrs), to: writeHandle)

        default:
            var r = SFTPBufferReader(payload)
            if let reqID = try? r.readUInt32() {
                sendStatus(reqID: reqID, code: SFTPError.statusOK, to: writeHandle)
            }
        }
    }

    private func enqueueOrRunDataReply(_ reply: @escaping () -> Void) {
        let shouldRunNow = lock.withLock { () -> Bool in
            if holdDataTransfers && !stopped {
                heldReplies.append(reply)
                return false
            }
            return !stopped
        }
        if shouldRunNow {
            reply()
        }
    }

    private func sendStatus(reqID: UInt32, code: UInt32, to writeHandle: FileHandle) {
        var w = SFTPBufferWriter()
        w.writeUInt32(reqID)
        w.writeUInt32(code)
        w.writeString("")
        w.writeString("")
        sendFramed(w.framedPacket(type: .status), to: writeHandle)
    }

    private func sendFramed(_ data: Data, to writeHandle: FileHandle) {
        lock.withLock {
            guard !stopped else { return }
            try? writeHandle.write(contentsOf: data)
        }
    }
}
