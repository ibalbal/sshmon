import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SFTPAndWorkspaceLayoutTests: XCTestCase {
    func testWorkspaceColumnOrderingMoveAndPresets() throws {
        XCTAssertEqual(WorkspaceColumn.defaultOrder, [.monitor, .terminal, .sftp])
        XCTAssertEqual(WorkspaceColumn.presets.count, 6)

        // Default visibility when Monitor + SFTP are active (no Terminal): SFTP sits on Monitor's right
        let twoColVisible = WorkspaceColumn.visibleOrder(
            from: WorkspaceColumn.defaultOrder,
            active: [.monitor, .sftp]
        )
        XCTAssertEqual(twoColVisible, [.monitor, .sftp])

        // Moving SFTP left when only Monitor + SFTP are visible immediately swaps visible order on first click
        let movedLeftInTwoCol = WorkspaceColumn.moving(
            .sftp,
            by: -1,
            in: WorkspaceColumn.defaultOrder,
            visible: [.monitor, .sftp]
        )
        XCTAssertEqual(
            WorkspaceColumn.visibleOrder(from: movedLeftInTwoCol, active: [.monitor, .sftp]),
            [.sftp, .monitor]
        )

        // Moving SFTP step-by-step when all 3 columns are visible
        let allActive: Set<WorkspaceColumn> = [.monitor, .terminal, .sftp]
        let centerSFTP = WorkspaceColumn.moving(.sftp, by: -1, in: WorkspaceColumn.defaultOrder, visible: allActive)
        XCTAssertEqual(centerSFTP, [.monitor, .sftp, .terminal])
        let leadingSFTP = WorkspaceColumn.moving(.sftp, by: -1, in: centerSFTP, visible: allActive)
        XCTAssertEqual(leadingSFTP, [.sftp, .monitor, .terminal])

        // Placement helpers
        XCTAssertEqual(
            WorkspaceColumn.movingToPlacement(.terminal, placement: .leading, in: WorkspaceColumn.defaultOrder),
            [.terminal, .monitor, .sftp]
        )
        XCTAssertEqual(
            WorkspaceColumn.movingToPlacement(.monitor, placement: .center, in: [.monitor, .terminal, .sftp]),
            [.terminal, .monitor, .sftp]
        )
        XCTAssertEqual(
            WorkspaceColumn.movingToPlacement(.monitor, placement: .trailing, in: [.monitor, .terminal, .sftp]),
            [.terminal, .sftp, .monitor]
        )

        // Legacy PanelPreferences JSON without workspaceColumnOrder decodes to defaultOrder
        let legacyJSON = Data(#"{"appearance":"dark","width":320}"#.utf8)
        let decoded = try JSONDecoder().decode(PanelPreferences.self, from: legacyJSON)
        XCTAssertEqual(decoded.workspaceColumnOrder, [.monitor, .terminal, .sftp])
    }

    func testServerDetailLayoutGeometryForTwoAndThreeColumns() {
        let wideScreen = CGSize(width: 1440, height: 900)

        // Monitor only
        let monitorOnly = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: false, sftpExpanded: false, screen: wideScreen)
        XCTAssertEqual(monitorOnly.width, 320)

        // Monitor + SFTP (no terminal): Monitor keeps 320pt + 1pt divider + 320pt SFTP = 641pt
        let monitorAndSFTP = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: false, sftpExpanded: true, screen: wideScreen)
        XCTAssertEqual(monitorAndSFTP.width, 641)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: false, sftpExpanded: true), 320)

        // Monitor + Terminal + SFTP: 961 + 1 + 320 = 1282pt
        let allThree = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, sftpExpanded: true, screen: wideScreen)
        XCTAssertEqual(allThree.width, 1282)
        XCTAssertEqual(ServerDetailLayout.monitorColumnWidth(320, terminalExpanded: true, sftpExpanded: true), 240)
        XCTAssertEqual(
            ServerDetailLayout.minimumWindowWidth(monitorWidth: 320, terminalExpanded: true, monitorCollapsed: false, sftpExpanded: true),
            240 + 400 + 280 + 2
        )

        // Narrow screen clamps cleanly
        let narrowScreen = CGSize(width: 1080, height: 800)
        let clamped = ServerDetailLayout.size(monitorWidth: 320, terminalExpanded: true, sftpExpanded: true, screen: narrowScreen)
        XCTAssertEqual(clamped.width, 1080)
    }

    func testMonitorDockInteractionKeepsSFTPWorkspacePersistent() {
        let a = UUID(), b = UUID()
        var state = MonitorDockInteraction()
        var preferences = MonitorDockPreferences()
        preferences.hoverPreview = true
        state.synchronize(ids: [a, b], preferred: a, now: 0)
        state.choose(a, hold: false, now: 0)
        state.hover(a, entered: true, now: 0)
        state.tick(ids: [a, b], preferences: preferences, now: 0.3)
        XCTAssertEqual(state.previewID, a)

        // Opening SFTP locks preview so moving pointer out to Finder never auto-closes it
        state.setSFTPExpanded(true, now: 1)
        XCTAssertTrue(state.sftpExpanded)
        XCTAssertTrue(state.workspaceExpanded)
        XCTAssertTrue(state.held)
        state.pointer(dock: false, preview: false, now: 2)
        state.tick(ids: [a, b], preferences: preferences, now: 50)
        XCTAssertEqual(state.previewID, a)
        XCTAssertTrue(state.sftpExpanded)
    }

    func testSFTPPathNormalizationBreadcrumbsAndValidation() throws {
        XCTAssertEqual(SFTPPath.normalize(""), "/")
        XCTAssertEqual(SFTPPath.normalize("/home/deploy/../deploy/app/./"), "/home/deploy/app")
        XCTAssertEqual(SFTPPath.parent(of: "/home/deploy/app"), "/home/deploy")
        XCTAssertEqual(SFTPPath.parent(of: "/home"), "/")
        XCTAssertEqual(SFTPPath.parent(of: "/"), "/")
        XCTAssertEqual(SFTPPath.join("/home/deploy", "logs"), "/home/deploy/logs")
        XCTAssertEqual(SFTPPath.join("/", "etc"), "/etc")

        let crumbs = SFTPPath.breadcrumbs(for: "/var/log/nginx")
        XCTAssertEqual(crumbs.map(\.title), ["/", "var", "log", "nginx"])
        XCTAssertEqual(crumbs.map(\.path), ["/", "/var", "/var/log", "/var/log/nginx"])

        XCTAssertEqual(try SFTPPath.validateSingleName("  release-v1.tar.gz "), "release-v1.tar.gz")
        XCTAssertThrowsError(try SFTPPath.validateSingleName(""))
        XCTAssertThrowsError(try SFTPPath.validateSingleName(".."))
        XCTAssertThrowsError(try SFTPPath.validateSingleName("a/b"))

        // Cross-platform Windows peer path normalization & breadcrumbs
        XCTAssertEqual(SFTPPath.normalize("C:\\Users\\Alice\\..\\Bob"), "/C:/Users/Bob")
        XCTAssertEqual(SFTPPath.normalize("/C:\\Users\\Alice/Documents/"), "/C:/Users/Alice/Documents")
        XCTAssertEqual(SFTPPath.parent(of: "/C:/Users"), "/C:")
        XCTAssertEqual(SFTPPath.parent(of: "/C:"), "/")
        let winCrumbs = SFTPPath.breadcrumbs(for: "/C:/Users/Alice")
        XCTAssertEqual(winCrumbs.map(\.title), ["/", "C:", "Users", "Alice"])
        XCTAssertEqual(winCrumbs.map(\.path), ["/", "/C:", "/C:/Users", "/C:/Users/Alice"])

        // Peer direct error classification
        XCTAssertEqual(
            SSHSFTPClient.classifyPeerDirectFailure(
                stderr: #"sshmon-netd attach-sftp: unsupported stream kind "PEER_SFTP""#,
                fallback: SFTPError.disconnected
            ),
            .peerDirectFailed("对端或本机组件版本较旧，升级 SSH Mon 后即可使用直连 SFTP。")
        )
        XCTAssertEqual(
            SSHSFTPClient.classifyPeerDirectFailure(
                stderr: "sshmon-netd attach-sftp: host PTY shell disabled by target node self-policy",
                fallback: SFTPError.disconnected
            ),
            .peerDirectFailed("对端未开启本机终端 / SFTP 访问权限（请在组网设置或分享权限中开启终端访问）。")
        )
        XCTAssertEqual(
            SSHSFTPClient.classifyPeerDirectFailure(
                stderr: "sshmon-netd attach-sftp: grantTicket revoked",
                fallback: SFTPError.disconnected
            ),
            .peerDirectFailed("组网访问授权无效或已被撤销，无法建立直连 SFTP。")
        )
        XCTAssertEqual(
            SSHSFTPClient.classifyPeerDirectFailure(
                stderr: "sshmon-netd attach-sftp: bridge failed (HTTP 404): 404 page not found\n",
                fallback: SFTPError.disconnected
            ),
            .localMeshDaemonOutdated
        )
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible(""))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.6.1"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.0"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.1"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.2"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.3"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.4"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.5"))
        XCTAssertFalse(MeshDaemonStatus.isVersionCompatible("0.7.8"))
        XCTAssertTrue(MeshDaemonStatus.isVersionCompatible("0.7.9"))
        XCTAssertTrue(MeshDaemonStatus.isVersionCompatible("1.0.0"))
    }

    func testRealOpenSSHSFTPServerRoundTripOverLocalPipes() async throws {
        let candidates = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server", "/usr/lib/ssh/sftp-server"]
        guard let serverPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Local sftp-server binary not present on this host")
        }

        let sandboxDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-sftp-test-\(UUID().uuidString)", isDirectory: true)
        let externalSafeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshmon-sftp-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalSafeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: sandboxDir)
            try? FileManager.default.removeItem(at: externalSafeDir)
        }

        let sentinelURL = externalSafeDir.appendingPathComponent("must-survive.txt")
        try Data("do-not-delete".utf8).write(to: sentinelURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverPath)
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
        let resolvedSandbox = try await client.realPath(sandboxDir.path)
        XCTAssertTrue(resolvedSandbox.hasSuffix(sandboxDir.lastPathComponent))

        // 1. Create folder with CJK + spaces
        let remoteSubdir = SFTPPath.join(resolvedSandbox, "部署目录 2026")
        try await client.makeDirectory(remoteSubdir)

        // 2. Upload multi-chunk binary file (640 KiB > 8 * 32 KiB sliding window)
        let uploadSourceURL = sandboxDir.appendingPathComponent("local-source.bin")
        let payload = Data((0..<(640 * 1024)).map { UInt8(($0 * 31 + 7) & 0xFF) })
        try payload.write(to: uploadSourceURL)
        let remoteUploadedFile = SFTPPath.join(remoteSubdir, "uploaded payload.bin")
        try await client.uploadFile(localURL: uploadSourceURL, remotePath: remoteUploadedFile)

        // 3. List directory & verify size + chmod permissions update
        let listed = try await client.listDirectory(remoteSubdir)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed.first?.name, "uploaded payload.bin")
        XCTAssertEqual(listed.first?.size, UInt64(payload.count))
        try await client.setPermissions(remoteUploadedFile, permissions: 0o750)
        let chmodAttrs = try await client.stat(remoteUploadedFile)
        XCTAssertEqual((chmodAttrs.permissions ?? 0) & 0o777, 0o750)

        // 4. Oversized (> 512 KiB) and binary (NUL byte) files must be rejected; UTF-8 text file round-trips cleanly
        do {
            _ = try await client.readTextFile(remoteUploadedFile)
            XCTFail("640 KiB file must be rejected by readTextFile size cap")
        } catch let err as SFTPError {
            XCTAssertEqual(err, .fileTooLargeForEditor(SSHSFTPClient.maxEditableTextBytes))
        }
        let smallBinaryLocal = sandboxDir.appendingPathComponent("small-binary.bin")
        try Data([0x7F, 0x45, 0x4C, 0x46, 0x00, 0x01, 0x02, 0x03]).write(to: smallBinaryLocal)
        let remoteSmallBinary = SFTPPath.join(remoteSubdir, "small-binary.bin")
        try await client.uploadFile(localURL: smallBinaryLocal, remotePath: remoteSmallBinary)
        do {
            _ = try await client.readTextFile(remoteSmallBinary)
            XCTFail("Binary payload with NUL bytes must be rejected by readTextFile")
        } catch let err as SFTPError {
            XCTAssertEqual(err, .binaryFileNotEditable)
        }
        try await client.removeFile(remoteSmallBinary)
        let remoteConfigPath = SFTPPath.join(remoteSubdir, "service.yaml")
        try await client.writeTextFile("port: 8080\nenv: prod\n", to: remoteConfigPath, permissions: 0o640)
        let (loadedText, loadedPerms) = try await client.readTextFile(remoteConfigPath)
        XCTAssertEqual(loadedText, "port: 8080\nenv: prod\n")
        XCTAssertEqual((loadedPerms ?? 0) & 0o777, 0o640)
        try await client.writeTextFile("port: 9090\nenv: staging\n", to: remoteConfigPath, permissions: loadedPerms)
        let (updatedText, _) = try await client.readTextFile(remoteConfigPath)
        XCTAssertEqual(updatedText, "port: 9090\nenv: staging\n")

        // 5. Rename file & pipelined multi-chunk download verifying exact byte equality
        let renamedRemote = SFTPPath.join(remoteSubdir, "renamed.bin")
        try await client.rename(from: remoteUploadedFile, to: renamedRemote)

        let downloadedURL = sandboxDir.appendingPathComponent("downloaded-back.bin")
        try await client.downloadFile(remotePath: renamedRemote, localURL: downloadedURL)
        let downloadedData = try Data(contentsOf: downloadedURL)
        XCTAssertEqual(downloadedData, payload)

        // 6. Recursive directory download reports exact pre-scanned total bytes
        let downloadedDirURL = sandboxDir.appendingPathComponent("downloaded-folder", isDirectory: true)
        final class TotalBox: @unchecked Sendable {
            let lock = NSLock()
            var observedTotals: [UInt64] = []
        }
        let totalBox = TotalBox()
        try await client.downloadDirectory(remotePath: remoteSubdir, localDirectoryURL: downloadedDirURL) { _, total in
            if let total {
                totalBox.lock.withLock { totalBox.observedTotals.append(total) }
            }
        }
        let expectedDirTotal = UInt64(payload.count + "port: 9090\nenv: staging\n".utf8.count)
        XCTAssertTrue(totalBox.observedTotals.contains(expectedDirTotal))
        XCTAssertEqual(try Data(contentsOf: downloadedDirURL.appendingPathComponent("renamed.bin")), payload)

        // 7. Batched concurrent symlink resolution (30 symlinks across >2 batches of 12) + safe recursive delete
        for i in 0..<30 {
            let linkURL = URL(fileURLWithPath: remoteSubdir).appendingPathComponent("sym-\(i)")
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: externalSafeDir)
        }
        let symlinkInside = URL(fileURLWithPath: remoteSubdir).appendingPathComponent("external-link")
        try FileManager.default.createSymbolicLink(at: symlinkInside, withDestinationURL: externalSafeDir)
        let listedWithLink = try await client.listDirectory(remoteSubdir)
        let resolvedLinks = listedWithLink.filter { $0.kind == .symlink && $0.targetIsDirectory }
        XCTAssertEqual(resolvedLinks.count, 31)

        try await client.removeDirectoryRecursive(remoteSubdir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteSubdir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path),
                      "Recursive SFTP delete must never follow symlinks into external directories")
    }

    func testOctalPermissionParsingAndUniqueConflictRenaming() {
        XCTAssertEqual(SFTPDirectoryEntry.parseOctalPermissions("755"), 0o755)
        XCTAssertEqual(SFTPDirectoryEntry.parseOctalPermissions("0600"), 0o600)
        XCTAssertNil(SFTPDirectoryEntry.parseOctalPermissions("888"))
        XCTAssertNil(SFTPDirectoryEntry.parseOctalPermissions("75"))
        XCTAssertNil(SFTPDirectoryEntry.parseOctalPermissions("abc"))

        let existing: Set<String> = ["nginx.conf", "nginx-2.conf", ".env"]
        XCTAssertEqual(SFTPDirectoryEntry.uniqueNonConflictingName("nginx.conf", existingNames: existing), "nginx-3.conf")
        XCTAssertEqual(SFTPDirectoryEntry.uniqueNonConflictingName(".env", existingNames: existing), ".env-2")
        XCTAssertEqual(SFTPDirectoryEntry.uniqueNonConflictingName("fresh.txt", existingNames: existing), "fresh.txt")
    }

    func testListingFilterRejectsPathTraversalAndNullBytes() {
        XCTAssertTrue(SSHSFTPClient.isSafeListingName("release-v1.tar.gz"))
        XCTAssertTrue(SSHSFTPClient.isSafeListingName("  keep-surrounding-spaces.txt  "))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName(""))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName("."))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName(".."))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName("../escaped"))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName("nested/path"))
        XCTAssertFalse(SSHSFTPClient.isSafeListingName("bad\0name"))
    }
}
