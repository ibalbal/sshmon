import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SFTPWorkspaceAppTests: XCTestCase {
    @MainActor
    func testSFTPOpensRightOfMonitorAndRightOfTerminalAndClosesIndependently() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let hostID = model.servers[0].id

        // 1. Hover/open Server Info only (320 pt floating preview)
        dock.session.open(hostID)
        try await settle(dock.presentation)
        let monitorOnlyWidth = dock.preview.frame.width
        XCTAssertEqual(monitorOnlyWidth, 320, accuracy: 1)
        XCTAssertFalse(model.hasOpenStandardWorkspaceWindows)

        // 2. Click SFTP on Monitor -> dismisses hover preview & opens unified WorkbenchWindow on `文件` inspector tab
        dock.openSFTP(for: hostID)
        XCTAssertFalse(dock.preview.isVisible, "Opening SFTP must dismiss floating hover preview")
        XCTAssertTrue(model.workspaceWindows.isEmpty, "Default routing must open WorkbenchWindow, not legacy WorkspaceWindowController")
        XCTAssertEqual(model.workbenchWindows.count, 1)
        let workbench = try XCTUnwrap(model.workbenchWindows.last)
        XCTAssertTrue(workbench.window.canBecomeMain)
        XCTAssertTrue(workbench.window.styleMask.contains(.miniaturizable))
        XCTAssertEqual(workbench.window.level, .normal)
        XCTAssertTrue(workbench.state.companionVisible)
        XCTAssertEqual(workbench.state.companionTab, .files)
        XCTAssertTrue(model.existingSFTPSession(for: hostID)?.isPresented ?? false)
        XCTAssertNil(model.existingTerminalSession(for: hostID))
        XCTAssertTrue(workbench.window.isVisible)

        // 3. Open SSH Terminal -> merges into same unified WorkbenchWindow with terminal stage + SFTP inspector
        dock.openTerminal(for: hostID)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        XCTAssertTrue(model.existingTerminalSession(for: hostID)?.isPresented ?? false)
        XCTAssertTrue(workbench.state.companionVisible)
        XCTAssertEqual(workbench.state.companionTab, .files)
        XCTAssertGreaterThan(workbench.window.frame.width, 900)

        // 4. Close Terminal tab ONLY while SFTP is open -> keeps SFTP inspector open in WorkbenchWindow
        let openedTerm = try XCTUnwrap(model.existingTerminalSession(for: hostID))
        model.requestCloseRemoteTab(openedTerm.tabID, in: nil)
        XCTAssertNil(model.existingTerminalSession(for: hostID))
        XCTAssertTrue(workbench.state.companionVisible)
        XCTAssertEqual(workbench.state.companionTab, .files)

        // 5. Reopen Terminal, then close SFTP inspector ONLY -> terminal stays open and visible
        dock.openTerminal(for: hostID)
        model.workbenchRouter.toggleInspectorTab(.files, in: workbench)
        XCTAssertTrue(model.existingTerminalSession(for: hostID)?.isPresented ?? false)
        XCTAssertFalse(workbench.state.companionVisible)
        XCTAssertTrue(workbench.window.isVisible)

        workbench.detachAndClose()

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
        terminal.publishVerifiedDirectory(deepPath)
        XCTAssertEqual(terminal.remoteDirectory.count, 64, "Status bar display path remains compact")
        XCTAssertEqual(terminal.fullRemoteDirectory, deepPath, "Full path for SFTP sync must never truncate at 64 chars")

        // One-click Follow Terminal Path
        sftp.followTerminalPath()
        for _ in 0..<40 {
            if sftp.currentPath == deepPath { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(sftp.currentPath, deepPath)

        // Auto-follow toggle button turns ON continuous live syncing (OSC 7, directory updates, and tab switches)
        XCTAssertFalse(sftp.autoFollowTerminal)
        terminal.publishVerifiedDirectory("/var/log")
        sftp.toggleAutoFollowTerminal()
        XCTAssertTrue(sftp.autoFollowTerminal, "Toolbar button must enable persistent live-follow mode")
        for _ in 0..<40 {
            if sftp.currentPath == "/var/log" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(sftp.currentPath, "/var/log", "Turning ON follow must immediately sync to current terminal directory")

        // 1) Verified directory update syncs SFTP immediately
        terminal.publishVerifiedDirectory("/etc/nginx")
        XCTAssertEqual(sftp.currentPath, "/etc/nginx")
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "nginx.conf" })

        // 2) Tilde directory expands to SFTP homeDirectory and syncs
        terminal.publishVerifiedDirectory("~/app")
        XCTAssertEqual(sftp.currentPath, "/home/deploy/app")

        // 3) Further directory updates sync SFTP continuously
        terminal.publishVerifiedDirectory("/home/deploy")
        XCTAssertEqual(sftp.currentPath, "/home/deploy")
        terminal.publishVerifiedDirectory("/etc/nginx")
        XCTAssertEqual(sftp.currentPath, "/etc/nginx")

        // 4) Switching active terminal tab on the same server syncs SFTP to that tab's directory
        let secondTab = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostID))
        secondTab.publishVerifiedDirectory("/var/log")
        XCTAssertEqual(sftp.currentPath, "/var/log")
        model.setActiveTerminalTab(terminal.tabID)
        for _ in 0..<40 {
            if sftp.currentPath == "/etc/nginx" { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(sftp.currentPath, "/etc/nginx")

        // 5) Toggling OFF stops following terminal directory changes
        sftp.toggleAutoFollowTerminal()
        XCTAssertFalse(sftp.autoFollowTerminal)
        terminal.publishVerifiedDirectory("/var/log")
        XCTAssertEqual(sftp.currentPath, "/etc/nginx", "When toggled OFF, terminal directory change must no longer move SFTP")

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
        dock.revealDrawer(focus: false, animated: false)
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

        // Detach from hover preview routes into unified standard workspace window (no retired per-host floating panel)
        dock.session.detach(hostID)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(dock.preview.isVisible)
        XCTAssertFalse(model.detachedHostIDs.contains(hostID))
        let sftp = try XCTUnwrap(model.existingSFTPSession(for: hostID))
        let terminal = try XCTUnwrap(model.existingTerminalSession(for: hostID))
        XCTAssertTrue(sftp.isPresented)
        XCTAssertTrue(terminal.isPresented)
        model.workbenchWindows.forEach { $0.detachAndClose() }

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testUploadConflictResolutionChmodOnlineTextEditorDragOutPromiseAndDividerResize() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let hostID = model.servers[0].id
        dock.openTerminal(for: hostID)
        dock.openSFTP(for: hostID)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        let workbench = try XCTUnwrap(model.workbenchWindows.last)
        defer { workbench.detachAndClose() }

        // 1. Interactive divider column width adjustment (persisted on WorkbenchState & clamped safely)
        workbench.state.sidebarWidth = 260
        workbench.state.setPreferredInspectorWidth(380)
        let resolved = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: 1280,
            sidebarVisible: true,
            inspectorVisible: true,
            preferredSidebar: workbench.state.sidebarWidth,
            preferredInspector: workbench.state.preferredInspectorWidth
        )
        XCTAssertEqual(resolved.sidebarWidth, 260, accuracy: 0.5)
        XCTAssertEqual(resolved.inspectorWidth, 380, accuracy: 0.5)

        let sftp = try XCTUnwrap(model.existingSFTPSession(for: hostID))
        sftp.navigate(to: "/etc/nginx")

        // 2. Upload conflict detection & Keep Both resolution
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-sftp-polish-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let conflictingUpload = tempDir.appendingPathComponent("nginx.conf")
        try Data("user nginx;\n".utf8).write(to: conflictingUpload)
        let freshUpload = tempDir.appendingPathComponent("upstream.conf")
        try Data("upstream backend { server 127.0.0.1:8080; }\n".utf8).write(to: freshUpload)

        sftp.requestUploadURLs([conflictingUpload, freshUpload])
        let conflict = try XCTUnwrap(sftp.pendingUploadConflict)
        XCTAssertEqual(conflict.conflictingNames, ["nginx.conf"])

        sftp.resolveUploadConflict(.keepBoth)
        XCTAssertNil(sftp.pendingUploadConflict)
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "nginx.conf" })
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "nginx-2.conf" })
        XCTAssertTrue(sftp.filteredEntries.contains { $0.name == "upstream.conf" })

        // 3. Chmod permission change
        let upstreamEntry = try XCTUnwrap(sftp.filteredEntries.first { $0.name == "upstream.conf" })
        let chmodOK = await sftp.changePermissions(for: upstreamEntry, octalString: "600")
        XCTAssertTrue(chmodOK)
        let updatedUpstream = try XCTUnwrap(sftp.filteredEntries.first { $0.name == "upstream.conf" })
        XCTAssertEqual(updatedUpstream.octalPermissions, "600")

        // 4. Online text quick-look & save round-trip
        sftp.openTextEditor(for: updatedUpstream)
        XCTAssertNotNil(sftp.editingDocument)
        XCTAssertFalse(sftp.editingDocument?.isModified ?? true)
        sftp.editingDocument?.draftText = "upstream backend { server 127.0.0.1:9000; }\n"
        XCTAssertTrue(sftp.editingDocument?.isModified ?? false)
        let saved = await sftp.saveEditingDocument()
        XCTAssertTrue(saved)
        XCTAssertFalse(sftp.editingDocument?.isModified ?? true)
        sftp.closeTextEditor()

        // 5. Finder drag-out promise download verifies saved edited text content
        let dragOutTarget = tempDir.appendingPathComponent("dragged-out-upstream.conf")
        let refreshedUpstream = try XCTUnwrap(sftp.filteredEntries.first { $0.name == "upstream.conf" })
        try await sftp.downloadEntryForFilePromise(refreshedUpstream, toExactLocalURL: dragOutTarget)
        let draggedOutContent = try String(contentsOf: dragOutTarget, encoding: .utf8)
        XCTAssertEqual(draggedOutContent, "upstream backend { server 127.0.0.1:9000; }\n")

        let dragProvider = SFTPFilePromiseItemProvider.make(for: refreshedUpstream) { targetEntry, destinationURL in
            try await sftp.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
        XCTAssertEqual(dragProvider.suggestedName, "upstream.conf")
        XCTAssertEqual(dragProvider.registeredTypeIdentifiers.first, UTType.data.identifier)
        XCTAssertTrue(dragProvider.hasItemConformingToTypeIdentifier(UTType.data.identifier))
        XCTAssertTrue(dragProvider.canLoadObject(ofClass: NSString.self))
        let (stagingDir, stagedURL) = try await SFTPFilePromiseItemProvider.stagePromisedFile(
            for: refreshedUpstream,
            in: tempDir
        ) { targetEntry, destinationURL in
            try await sftp.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        XCTAssertEqual(stagedURL.lastPathComponent, "upstream.conf")
        let promisedCopy = try String(contentsOf: stagedURL, encoding: .utf8)
        XCTAssertEqual(promisedCopy, "upstream backend { server 127.0.0.1:9000; }\n")

        // 6. Progress throttler suppresses sub-80ms spam while always emitting 100% completion
        let throttler = TransferProgressThrottler(minInterval: 0.5)
        XCTAssertNotNil(throttler.record(transferred: 32_768, total: 1_000_000))
        XCTAssertNil(throttler.record(transferred: 65_536, total: 1_000_000))
        let finalSample = throttler.record(transferred: 1_000_000, total: 1_000_000)
        XCTAssertEqual(finalSample?.bytes, 1_000_000)

        dock.shutdown()
        await model.shutdown()
    }

    @MainActor
    func testMacClientOptimizationsTabShortcutsMultilinePasteRecursiveFolderDragAndOpsBridge() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let dock = MultiHostStripController(model: model)
        dock.revealDrawer(focus: false, animated: false)
        let hostID = model.servers[0].id
        dock.openTerminal(for: hostID)
        dock.openSFTP(for: hostID)
        XCTAssertEqual(model.workbenchWindows.count, 1)
        let workbench = try XCTUnwrap(model.workbenchWindows.last)
        defer { workbench.detachAndClose() }
        workbench.window.contentView?.layoutSubtreeIfNeeded()

        // 1. Shell path escaping for Finder & SFTP drag-into-terminal
        XCTAssertEqual(
            SSHShellView.shellEscapePath("/var/log/app server/it's.log\n"),
            "'/var/log/app server/it'\\''s.log'"
        )

        // 2. Non-blocking inline multi-line paste confirmation bar & disable-future-prompts toggle
        let firstTab = try XCTUnwrap(model.existingTerminalSession(for: hostID))
        firstTab.showPreview()
        try await waitForAirTTYTerminalState("demo preview writable target ready") {
            firstTab.core?.writeTarget != nil
        }
        let target = try XCTUnwrap(firstTab.core?.writeTarget)
        XCTAssertTrue(firstTab.confirmMultilinePaste)
        firstTab.stageMultilinePaste(MacTerminalPastePipeline.makePendingPaste(sanitized: "cd /etc/nginx\nls -la\n", target: target))
        XCTAssertEqual(firstTab.pendingMultilinePaste?.lineCount, 2)
        firstTab.cancelPendingMultilinePaste()
        XCTAssertNil(firstTab.pendingMultilinePaste)

        firstTab.stageMultilinePaste(MacTerminalPastePipeline.makePendingPaste(sanitized: "echo one\necho two\necho three", target: target))
        XCTAssertEqual(firstTab.pendingMultilinePaste?.lineCount, 3)
        firstTab.confirmPendingMultilinePaste(disableFuturePrompts: true)
        XCTAssertNil(firstTab.pendingMultilinePaste)
        XCTAssertFalse(firstTab.confirmMultilinePaste)
        XCTAssertFalse(firstTab.terminal.confirmMultilinePasteEnabled)

        // 3. iTerm2 terminal tab keyboard shortcuts (Cmd+T, Cmd+Shift+[/], Cmd+1..9, Cmd+W)
        try await Task.sleep(for: .milliseconds(50))
        workbench.window.contentView?.layoutSubtreeIfNeeded()
        firstTab.onTabShortcut?(.newSameServerTab)
        let hostTabs = model.sessions(for: hostID)
        XCTAssertEqual(hostTabs.count, 2)
        let secondTab = try XCTUnwrap(hostTabs.last)
        XCTAssertEqual(workbench.state.selectedSessionID, secondTab.tabID)

        try await Task.sleep(for: .milliseconds(30))
        workbench.window.contentView?.layoutSubtreeIfNeeded()
        secondTab.onTabShortcut?(.stepTab(-1))
        XCTAssertEqual(workbench.state.selectedSessionID, firstTab.tabID)

        firstTab.onTabShortcut?(.selectIndex(9)) // Cmd+9 jumps to last tab
        XCTAssertEqual(workbench.state.selectedSessionID, secondTab.tabID)

        secondTab.onTabShortcut?(.closeCurrentTab) // Cmd+W closes only active tab
        XCTAssertEqual(model.sessions(for: hostID).map(\.id), [firstTab.id])
        XCTAssertEqual(workbench.state.selectedSessionID, firstTab.tabID)

        // 4. Monitoring -> Terminal closed-loop command dispatch
        model.runTerminalCommand(for: hostID, command: "docker logs -f --tail 100 'api-server'", execute: true)
        XCTAssertEqual(firstTab.activeCommand, "docker logs -f --tail")

        // 5. Drag-to-reorder servers in expanded dock preserving favorite boundaries
        if model.orderedDockServers.count >= 2 {
            let initialIDs = model.orderedDockServers.map(\.id)
            model.reorderDockServer(fromID: initialIDs[0], toID: initialIDs[1])
            let reorderedIDs = model.orderedDockServers.map(\.id)
            XCTAssertEqual(reorderedIDs[0], initialIDs[1])
            XCTAssertEqual(reorderedIDs[1], initialIDs[0])
        }

        // 6. Recursive folder drag-out from SFTP to Finder
        let sftp = try XCTUnwrap(model.existingSFTPSession(for: hostID))
        sftp.navigate(to: "/etc")
        let nginxDirEntry = try XCTUnwrap(sftp.filteredEntries.first(where: { $0.name == "nginx" && $0.navigatesAsDirectory }))
        let folderProvider = SFTPFilePromiseItemProvider.make(for: nginxDirEntry) { targetEntry, destinationURL in
            try await sftp.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
        XCTAssertTrue(folderProvider.hasItemConformingToTypeIdentifier(UTType.folder.identifier))
        XCTAssertTrue(folderProvider.canLoadObject(ofClass: NSString.self))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-folder-drag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (stagingDir, stagedFolderURL) = try await SFTPFilePromiseItemProvider.stagePromisedFile(
            for: nginxDirEntry,
            in: tempDir
        ) { targetEntry, destinationURL in
            try await sftp.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
        defer { try? FileManager.default.removeItem(at: stagingDir) }
        XCTAssertEqual(stagedFolderURL.lastPathComponent, "nginx")
        let exportedConf = stagedFolderURL.appendingPathComponent("nginx.conf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedConf.path))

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
