import AppKit
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class SFTPWorkspaceAppTests: XCTestCase {
    @MainActor
    func testSFTPOpensRightOfMonitorAndRightOfTerminalAndClosesIndependently() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let hostID = model.servers[0].id

        // 1. Hover/open Server Info only (320 pt)
        dock.session.open(hostID)
        try await settle(dock.presentation)
        let monitorOnlyWidth = dock.preview.frame.width
        XCTAssertEqual(monitorOnlyWidth, 320, accuracy: 1)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertFalse(dock.session.sftpExpanded)

        // 2. Click SFTP on Monitor -> opens SFTP on Monitor's right (641 pt) and stays persistent on app switch (Finder drag)
        dock.openSFTP(for: hostID)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.session.sftpExpanded)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertEqual(dock.preview.frame.width, 641, accuracy: 2)
        XCTAssertNotNil(dock.presentation.sftp)
        dock.applicationActivated(processIdentifier: -1)
        dock.closeIfOutside()
        XCTAssertEqual(dock.session.previewID, hostID, "Expanded SFTP preview must stay open when switching to Finder to drag files")
        XCTAssertTrue(dock.preview.isVisible)

        // 3. Open SSH Terminal -> expands to 3-column workspace [Monitor | Terminal | SFTP]
        dock.openTerminal(for: hostID)
        try await settle(dock.presentation)
        XCTAssertTrue(dock.session.terminalExpanded)
        XCTAssertTrue(dock.session.sftpExpanded)
        XCTAssertNotNil(dock.presentation.terminal)
        XCTAssertNotNil(dock.presentation.sftp)
        XCTAssertGreaterThan(dock.preview.frame.width, 1000)

        // 4. Close Terminal ONLY -> returns to [Monitor | SFTP] (641 pt) without closing SFTP
        dock.session.closeTerminalPane()
        try await settle(dock.presentation)
        XCTAssertFalse(dock.session.terminalExpanded)
        XCTAssertTrue(dock.session.sftpExpanded)
        XCTAssertNil(dock.presentation.terminal)
        XCTAssertNotNil(dock.presentation.sftp)
        XCTAssertEqual(dock.preview.frame.width, 641, accuracy: 2)

        // 5. Reopen Terminal, then close SFTP ONLY -> returns to [Monitor | Terminal] (961 pt) without closing Terminal
        dock.openTerminal(for: hostID)
        try await settle(dock.presentation)
        dock.session.closeSFTPPane()
        try await settle(dock.presentation)
        XCTAssertTrue(dock.session.terminalExpanded)
        XCTAssertFalse(dock.session.sftpExpanded)
        XCTAssertNotNil(dock.presentation.terminal)
        XCTAssertNil(dock.presentation.sftp)
        XCTAssertEqual(dock.preview.frame.width, 961, accuracy: 2)

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testFollowTerminalLongPathAutoFollowAndDemoFileOperations() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = model.servers[0].id
        let terminal = try XCTUnwrap(model.terminalSession(for: hostID))
        let sftp = try XCTUnwrap(model.sftpSession(for: hostID))
        sftp.isPresented = true
        sftp.activate()
        XCTAssertEqual(sftp.currentPath, "/home/deploy")

        // Feed an OSC 7 path longer than 64 characters to verify fullRemoteDirectory is NOT truncated
        let deepPath = "/var/lib/docker/volumes/production-microservices-release-2026-11/_data/config/nginx"
        XCTAssertGreaterThan(deepPath.count, 75)
        terminal.hostCurrentDirectoryUpdate(source: terminal.terminal, directory: "file://prod-01\(deepPath)")
        XCTAssertEqual(terminal.remoteDirectory.count, 64, "Status bar display path remains compact")
        XCTAssertEqual(terminal.fullRemoteDirectory, deepPath, "Full path for SFTP sync must never truncate at 64 chars")

        // One-click Follow Terminal Path
        sftp.followTerminalPath()
        for _ in 0..<40 {
            if sftp.currentPath == deepPath { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(sftp.currentPath, deepPath)

        // Auto-follow mode updates SFTP immediately when terminal changes directory
        sftp.autoFollowTerminal = true
        terminal.hostCurrentDirectoryUpdate(source: terminal.terminal, directory: "file://prod-01/etc/nginx")
        XCTAssertEqual(sftp.currentPath, "/etc/nginx")
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "nginx.conf" })

        // Create folder, rename, drag-upload, and download to custom path
        let created = await sftp.createFolder(named: "sites-enabled")
        XCTAssertTrue(created)
        let folderEntry = try XCTUnwrap(sftp.filteredEntries.first { $0.name == "sites-enabled" })
        let renamed = await sftp.renameEntry(folderEntry, to: "conf.d")
        XCTAssertTrue(renamed)
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "conf.d" })

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-sftp-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localUpload = tempDir.appendingPathComponent("app.conf")
        try Data("server { listen 80; }".utf8).write(to: localUpload)
        sftp.uploadURLs([localUpload])
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "app.conf" })

        let nginxConf = try XCTUnwrap(sftp.filteredEntries.first { $0.name == "nginx.conf" })
        let downloadDest = tempDir.appendingPathComponent("downloaded-nginx.conf")
        sftp.downloadSingleEntry(nginxConf, toExactLocalURL: downloadDest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadDest.path))

        await model.shutdown()
    }

    @MainActor
    func testDetachingThreeColumnWorkspaceHandsOffBothTerminalAndSFTPAndPreservesCustomColumnOrder() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.panel.orderFrontRegardless()
        let hostID = model.servers[0].id
        let state = try XCTUnwrap(model.states[hostID])

        // Customize column order to [SFTP, Monitor, Terminal]
        state.updatePreferences {
            $0.workspaceColumnOrder = [.sftp, .monitor, .terminal]
        }
        XCTAssertEqual(state.preferences.workspaceColumnOrder, [.sftp, .monitor, .terminal])

        dock.openTerminal(for: hostID)
        dock.openSFTP(for: hostID)
        try await settle(dock.presentation)

        // Detach from hover preview into standalone floating panel
        dock.session.detach(hostID)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertTrue(model.detachedHostIDs.contains(hostID))
        let sftp = try XCTUnwrap(model.existingSFTPSession(for: hostID))
        let terminal = try XCTUnwrap(model.existingTerminalSession(for: hostID))
        XCTAssertTrue(sftp.isPresented)
        XCTAssertTrue(terminal.isPresented)

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    private func settle(_ presentation: ServerDetailPresentation) async throws {
        for _ in 0..<80 {
            if !presentation.isAnimating { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        presentation.finish()
    }
}
