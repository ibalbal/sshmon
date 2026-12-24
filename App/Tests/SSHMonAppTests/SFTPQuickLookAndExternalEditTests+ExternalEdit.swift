import SSHMonTestSupport
import AppKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension SFTPQuickLookAndExternalEditTests {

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
        let (handle, serverSocket) = try makeAppTestSFTPSocketPair()
        proc.standardInput = serverSocket
        proc.standardOutput = serverSocket
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer { if proc.isRunning { proc.terminate() } }
        try serverSocket.close()

        let client = SFTPStreamClient(handle: handle)
        defer { client.close() }
        try await client.performHandshake()
        let canonicalRemoteDir = try await client.realPath(remoteRoot.path)

        let server = ServerDefinition(
            id: UUID(), name: "extedit-node", host: "127.0.0.1", port: 22, username: "deploy"
        )
        let session = SSHSFTPSession(
            defaults: .init(),
            server: server, isDemo: false
        )

        var openedLaunches: [(fileURL: URL, appURL: URL?)] = []
        session.externalEditManager.applicationOpener = { fileURL, appURL in
            openedLaunches.append((fileURL, appURL))
        }

        await session.attachConnectedClientForTesting(client, currentDirectory: canonicalRemoteDir)
        let scriptEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        XCTAssertEqual(scriptEntry.octalPermissions, "755")

        let chosenApp = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let maybeEditItem = await session.openInExternalEditor(scriptEntry, applicationURL: chosenApp)
        let editItem = try XCTUnwrap(maybeEditItem)
        XCTAssertEqual(openedLaunches.count, 1)
        XCTAssertEqual(openedLaunches.first?.fileURL, editItem.localURL)
        XCTAssertEqual(openedLaunches.first?.appURL, chosenApp)

        let expectedEditRootDir = SFTPExternalEditManager.defaultRootBaseDirectoryURL().path
        let expectedEditSessionDir = SFTPExternalEditManager.defaultRootBaseDirectoryURL()
            .appendingPathComponent(session.id.uuidString, isDirectory: true).path
        XCTAssertTrue(editItem.localURL.path.hasPrefix(expectedEditSessionDir + "/"))
        XCTAssertTrue(
            LocalWorkspaceFileProvider.isPath(
                URL(fileURLWithPath: expectedEditRootDir).resolvingSymlinksInPath().path,
                insideCanonicalRoot: FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            ),
            "External-edit staging root must live inside FileManager.default.temporaryDirectory"
        )
        XCTAssertEqual(editItem.localURL.lastPathComponent, "deploy.sh")
        assertSecureDirectory0700(atPath: expectedEditRootDir)
        assertSecureDirectory0700(atPath: expectedEditSessionDir)
        assertSecureDirectory0700(atPath: editItem.localURL.deletingLastPathComponent().path)
        assertSecureRegularFile0600(atPath: editItem.localURL.path)
        XCTAssertEqual(session.activeExternalEdits.count, 1)
        XCTAssertEqual(session.activeExternalEdits.first?.syncedCount, 0)

        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: editItem.localURL.path)
        let sameHandle = try FileHandle(forWritingTo: editItem.localURL)
        try sameHandle.truncate(atOffset: 0)
        try sameHandle.write(contentsOf: Data(initialContent.utf8))
        try sameHandle.close()
        await session.externalEditManager.evaluateAndSyncIfNeeded(watchID: editItem.id)
        XCTAssertEqual(
            session.activeExternalEdits.first?.syncedCount,
            0,
            "Opening/touching or saving identical SHA-256 content must NOT re-upload"
        )

        let originalInode = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        for idx in 1...3 {
            let fh = try FileHandle(forWritingTo: editItem.localURL)
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data("#!/usr/bin/env bash\necho burst-\(idx)\n".utf8))
            try fh.close()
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

        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") {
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

        let externalTemp1 = remoteRoot.appendingPathComponent(".tmp-atomic-1")
        let atomicContent1 = "#!/usr/bin/env bash\necho v3-atomic-replaceItemAt\n"
        try Data(atomicContent1.utf8).write(to: externalTemp1)
        _ = try FileManager.default.replaceItemAt(editItem.localURL, withItemAt: externalTemp1)
        let replacedInode1 = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        XCTAssertNotEqual(replacedInode1, originalInode, "Atomic replaceItemAt replaces the file inode")

        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") {
            session.activeExternalEdits.first?.syncedCount == 2
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), atomicContent1)
        XCTAssertEqual(lstat(remoteScriptURL.path, &remoteStat), 0)
        XCTAssertEqual(remoteStat.st_mode & 0o777, 0o755)

        let watchDir = editItem.localURL.deletingLastPathComponent()
        let siblingTemp = watchDir.appendingPathComponent(".deploy.sh.vscode-tmp")
        let atomicContent2 = "#!/usr/bin/env bash\necho v4-atomic-posix-rename\n"
        try Data(atomicContent2.utf8).write(to: siblingTemp)
        XCTAssertEqual(Darwin.rename(siblingTemp.path, editItem.localURL.path), 0)
        let replacedInode2 = try SFTPSecureStaging.verifyRegularFile(at: editItem.localURL).st_ino
        XCTAssertNotEqual(replacedInode2, replacedInode1)

        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") {
            session.activeExternalEdits.first?.syncedCount == 3
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), atomicContent2)

        let postRenameInPlace = "#!/usr/bin/env bash\necho v5-inplace-after-atomic-rename\n"
        do {
            let fh = try FileHandle(forWritingTo: editItem.localURL)
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data(postRenameInPlace.utf8))
            try fh.close()
        }
        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") {
            session.activeExternalEdits.first?.syncedCount == 4
        }
        XCTAssertEqual(try String(contentsOf: remoteScriptURL, encoding: .utf8), postRenameInPlace)

        let oversizedEntry = SFTPDirectoryEntry(
            name: "huge.tar",
            path: SFTPPath.join(canonicalRemoteDir, "huge.tar"),
            kind: .regularFile,
            size: SFTPExternalEditManager.maxExternalEditBytes + 1_024
        )
        let rejectedEdit = await session.openInExternalEditor(oversizedEntry, launchApplication: false)
        XCTAssertNil(rejectedEdit)
        XCTAssertEqual(session.errorMessage, SFTPExternalEditManager.fileTooLargeMessage)

        session.stop()
        XCTAssertTrue(session.activeExternalEdits.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedEditSessionDir),
            "session.stop() must completely remove airtty-edit-<uid>/<sessionID>/"
        )
    }

    @MainActor
    func testQuickLookSelectionSwitchingMultiWatchStopAndSymlinkSwapDefense() async throws {
        let server = ServerDefinition(id: UUID(), name: "prod-multi", host: "10.0.0.8", port: 22, username: "deploy")
        let session = SSHSFTPSession(defaults: .init(), server: server, isDemo: true)
        session.externalEditManager.applicationOpener = { _, _ in }
        session.activate()
        session.navigate(to: "/home/deploy/app")

        let yamlEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "config.yaml" }))
        let binEntry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "server.bin" }))

        session.toggleQuickLook(for: yamlEntry, presentPanel: false)
        try await waitForAirTTYTerminalState("Quick Look staged") {
            session.statusMessage == "快速预览：\(yamlEntry.name)"
        }
        XCTAssertEqual(session.quickLookController.currentPreviewRemotePath, yamlEntry.path)
        XCTAssertEqual(session.quickLookController.currentPreviewURL?.lastPathComponent, "config.yaml")

        let binURL = await session.previewInQuickLook(binEntry, presentPanel: false)
        XCTAssertEqual(binURL?.lastPathComponent, "server.bin")
        XCTAssertEqual(session.quickLookController.currentPreviewRemotePath, binEntry.path)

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

        try FileManager.default.removeItem(at: item1.localURL)
        try FileManager.default.createSymbolicLink(at: item1.localURL, withDestinationURL: secretOutside)
        try await waitForAirTTYTerminalState("reject staging symlink") {
            session.activeExternalEdits.first(where: { $0.id == item1.id })?.lastError != nil
        }
        let postSwapItem1 = try XCTUnwrap(session.activeExternalEdits.first(where: { $0.id == item1.id }))
        XCTAssertEqual(postSwapItem1.syncedCount, 0, "Symlink swap in /tmp staging must never be uploaded to remote server")
        XCTAssertNotNil(postSwapItem1.lastError)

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

    @MainActor
    private func runExternalEditorAssertionsInDemoMode() async throws {
        let server = ServerDefinition(id: UUID(), name: "demo-edit", host: "127.0.0.1", port: 22, username: "deploy")
        let session = SSHSFTPSession(defaults: .init(), server: server, isDemo: true)
        session.externalEditManager.applicationOpener = { _, _ in }
        session.activate()
        session.navigate(to: "/home/deploy")

        let entry = try XCTUnwrap(session.filteredEntries.first(where: { $0.name == "deploy.sh" }))
        let maybeDemoEditItem = await session.openInExternalEditor(entry)
        let editItem = try XCTUnwrap(maybeDemoEditItem)
        let expectedSessionDir = SFTPExternalEditManager.defaultRootBaseDirectoryURL()
            .appendingPathComponent(session.id.uuidString, isDirectory: true).path
        assertSecureDirectory0700(atPath: expectedSessionDir)
        assertSecureRegularFile0600(atPath: editItem.localURL.path)

        let fh = try FileHandle(forWritingTo: editItem.localURL)
        try fh.truncate(atOffset: 0)
        try fh.write(contentsOf: Data("#!/bin/sh\necho updated-inplace\n".utf8))
        try fh.close()
        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") { session.activeExternalEdits.first?.syncedCount == 1 }

        let sibling = editItem.localURL.deletingLastPathComponent().appendingPathComponent(".tmp-save")
        try Data("#!/bin/sh\necho updated-atomic\n".utf8).write(to: sibling)
        XCTAssertEqual(Darwin.rename(sibling.path, editItem.localURL.path), 0)
        try await waitForAirTTYTerminalState("SFTP transfer or editor sync") { session.activeExternalEdits.first?.syncedCount == 2 }
        XCTAssertEqual(session.statusMessage, "已自动回传远端：deploy.sh")

        session.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedSessionDir))
    }
}
