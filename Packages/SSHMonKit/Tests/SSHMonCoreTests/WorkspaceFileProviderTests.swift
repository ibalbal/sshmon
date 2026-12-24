import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class WorkspaceFileProviderTests: XCTestCase {
    func testScopeAndSessionKeyAndEntryRoundTrip() throws {
        let hostID = UUID()
        let wsID = UUID()
        let sessID = TerminalTabID()

        let defaultKey = SFTPSessionKey.host(hostID)
        XCTAssertTrue(defaultKey.isHostDefault)
        XCTAssertEqual(defaultKey, SFTPSessionKey(hostID: hostID, workspaceID: nil, sessionID: nil))

        let wsKey = SFTPSessionKey.workspace(hostID: hostID, workspaceID: wsID, sessionID: sessID)
        XCTAssertFalse(wsKey.isHostDefault)
        XCTAssertNotEqual(defaultKey, wsKey)
        let encodedKey = try JSONEncoder().encode(wsKey)
        XCTAssertEqual(try JSONDecoder().decode(SFTPSessionKey.self, from: encodedKey), wsKey)

        let localScope = WorkspaceFileScope.local(rootPath: "/Users/dev/wt")
        let sshScope = WorkspaceFileScope.remoteSFTP(hostID: hostID, workspaceID: wsID, rootPath: "/srv/wt")
        let meshScope = WorkspaceFileScope.meshPeerSFTP(nodeID: "node-1", workspaceID: wsID, rootPath: "/opt/wt")
        XCTAssertTrue(localScope.isLocal)
        XCTAssertTrue(sshScope.isRemote)
        XCTAssertEqual(sshScope.workspaceID, wsID)
        XCTAssertEqual(meshScope.rootPath, "/opt/wt")

        let sftp = SFTPDirectoryEntry(
            name: "README.md",
            path: "/srv/wt/README.md",
            kind: .regularFile,
            size: 128,
            permissions: 0o100644,
            modifiedAt: Date(timeIntervalSince1970: 1_740_000_000)
        )
        let entry = WorkspaceFileEntry(sftpEntry: sftp)
        XCTAssertEqual(entry.sftpEntry, sftp)
        XCTAssertFalse(entry.isHidden)
        XCTAssertFalse(entry.navigatesAsDirectory)
    }

    func testLocalWorkspaceFileProviderCRUDAndTransfer() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ws-fp-crud-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let provider = LocalWorkspaceFileProvider(rootURL: root, isLockedToRoot: true)
        XCTAssertTrue(provider.scope.isLocal)
        XCTAssertTrue(provider.isLockedToRoot)

        try await provider.makeDirectory("src/core", permissions: 0o755)
        try await provider.writeText("print(\"hi\")\n", to: "src/core/main.swift", permissions: 0o644)

        let (text, perms) = try await provider.readText("src/core/main.swift")
        XCTAssertEqual(text, "print(\"hi\")\n")
        XCTAssertEqual((perms ?? 0) & 0o777, 0o644)

        let entries = try await provider.listDirectory("src/core")
        XCTAssertEqual(entries.map(\.name), ["main.swift"])
        XCTAssertEqual(entries.first?.kind, .regularFile)

        try await provider.rename(from: "src/core/main.swift", to: "src/core/app.swift")
        let renamedStat = try await provider.stat("src/core/app.swift")
        XCTAssertEqual(renamedStat.name, "app.swift")

        let externalOut = base.appendingPathComponent("downloaded.swift")
        try await provider.downloadFile(from: "src/core/app.swift", to: externalOut)
        XCTAssertEqual(try String(contentsOf: externalOut, encoding: .utf8), "print(\"hi\")\n")

        let externalIn = base.appendingPathComponent("uploaded.txt")
        try Data("from-outside".utf8).write(to: externalIn)
        try await provider.uploadFile(from: externalIn, to: "src/uploaded.txt")
        let uploadedText = try await provider.readText("src/uploaded.txt").text
        XCTAssertEqual(uploadedText, "from-outside")

        try await provider.remove("src/uploaded.txt")
        do {
            _ = try await provider.stat("src/uploaded.txt")
            XCTFail("Expected notFound after removal")
        } catch WorkspaceFileProviderError.notFound {}
    }

    func testLocalWorkspaceFileProviderCanonicalRootJailBlocksTraversalAndSymlinkEscapes() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ws-fp-jail-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("wt", isDirectory: true)
        let siblingEvil = base.appendingPathComponent("wt-evil", isDirectory: true)
        let outsideDir = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: siblingEvil, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let secretFile = outsideDir.appendingPathComponent("secret.env")
        try Data("TOKEN=super-secret".utf8).write(to: secretFile)
        let siblingSecret = siblingEvil.appendingPathComponent("sibling.txt")
        try Data("SIBLING".utf8).write(to: siblingSecret)
        let insideFile = root.appendingPathComponent("inside.txt")
        try Data("OK".utf8).write(to: insideFile)

        // Symlinks inside worktree:
        let linkToOutsideFile = root.appendingPathComponent("escape-file")
        let linkToOutsideDir = root.appendingPathComponent("escape-dir")
        let danglingOutside = root.appendingPathComponent("dangling-escape")
        let linkInside = root.appendingPathComponent("safe-link")
        try FileManager.default.createSymbolicLink(at: linkToOutsideFile, withDestinationURL: secretFile)
        try FileManager.default.createSymbolicLink(at: linkToOutsideDir, withDestinationURL: outsideDir)
        try FileManager.default.createSymbolicLink(
            at: danglingOutside,
            withDestinationURL: outsideDir.appendingPathComponent("nonexistent-target.txt")
        )
        try FileManager.default.createSymbolicLink(at: linkInside, withDestinationURL: insideFile)

        let locked = LocalWorkspaceFileProvider(rootURL: root, isLockedToRoot: true)

        // 1. Lexical traversal & sibling prefix trap must be rejected.
        for bad in ["../outside/secret.env", secretFile.path, siblingSecret.path, "/etc/hosts"] {
            do {
                _ = try await locked.readText(bad)
                XCTFail("Locked provider must block \(bad)")
            } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        }

        // 2. Escaping file symlink must be blocked on read & stat(followSymlinks: true).
        do {
            _ = try await locked.readText("escape-file")
            XCTFail("Locked provider must block symlink escaping root")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        // 3. Escaping dir symlink must be blocked on list, write, mkdir, upload.
        do {
            _ = try await locked.listDirectory("escape-dir")
            XCTFail("Locked provider must block listing through symlinked dir outside root")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do {
            try await locked.writeText("pwn", to: "escape-dir/pwned.txt")
            XCTFail("Locked provider must block write through symlinked dir outside root")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do {
            try await locked.makeDirectory("escape-dir/nested")
            XCTFail("Locked provider must block mkdir through symlinked dir outside root")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        // 4. Dangling symlink, chained dangling symlink, dangling+`..`, trailing slashes, and symlink loop!
        let chainedHop = root.appendingPathComponent("hop-escape")
        try FileManager.default.createSymbolicLink(atPath: chainedHop.path, withDestinationPath: "dangling-escape/sub/file.txt")
        let loopA = root.appendingPathComponent("loop-a")
        let loopB = root.appendingPathComponent("loop-b")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loop-b")
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loop-a")

        for badLink in ["dangling-escape", "dangling-escape///", "hop-escape", "dangling-escape/.."] {
            do {
                _ = try await locked.resolvePath(badLink)
                XCTFail("Locked provider must block \(badLink)")
            } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        }
        do {
            _ = try await locked.resolvePath("loop-a")
            XCTFail("Expected invalidPath for symlink cycle")
        } catch WorkspaceFileProviderError.invalidPath {}
        do {
            try await locked.writeText("pwn", to: "dangling-escape")
            XCTFail("Locked provider must refuse writing onto a symlink leaf")
        } catch WorkspaceFileProviderError.symlinkRejected {}
        do {
            try await locked.makeDirectory("dangling-escape")
            XCTFail("Locked provider must refuse mkdir onto a symlink leaf")
        } catch WorkspaceFileProviderError.symlinkRejected {}
        do {
            _ = try await locked.readData("inside.txt", maxBytes: 1)
            XCTFail("Expected fileTooLarge for bounded readData")
        } catch WorkspaceFileProviderError.fileTooLarge(limit: 1) {}

        // 5. listDirectory must NOT leak size/targetIsDirectory of escaping symlinks.
        let listing = try await locked.listDirectory(".")
        let escapedDirEntry = try XCTUnwrap(listing.first(where: { $0.name == "escape-dir" }))
        XCTAssertEqual(escapedDirEntry.kind, .symlink)
        XCTAssertFalse(escapedDirEntry.targetIsDirectory)
        XCTAssertNil(escapedDirEntry.size)

        // 6. Symlink staying inside worktree remains readable!
        let (safeText, _) = try await locked.readText("safe-link")
        XCTAssertEqual(safeText, "OK")

        // 7. Root directory itself cannot be removed or renamed while locked.
        do {
            try await locked.remove(".", recursive: true)
            XCTFail("Locked provider must refuse removing workspaceRoot")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        // 8. Unlocked provider allows reading sibling file.
        let unlocked = LocalWorkspaceFileProvider(rootURL: root, isLockedToRoot: false)
        let unlockedText = try await unlocked.readText(siblingSecret.path).text
        XCTAssertEqual(unlockedText, "SIBLING")
    }

    func testSFTPWorkspaceFileProviderEnforcesLexicalRootJail() async throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { _ = Darwin.close(fds[1]) }
        let client = SFTPStreamClient(handle: try SFTPSocketPairHandle(owning: fds[0]))
        defer { client.close() }

        let meshProvider = SFTPWorkspaceFileProvider.meshPeerSFTP(
            nodeID: "peer-alpha",
            workspaceID: UUID(),
            rootPath: "/srv/worktrees/feat-a",
            client: client,
            isLockedToRoot: true
        )
        XCTAssertTrue(meshProvider.scope.isRemote)

        do {
            _ = try await meshProvider.listDirectory("/srv/worktrees/feat-a-evil")
            XCTFail("Expected sibling prefix escape rejection")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        do {
            _ = try await meshProvider.readText("../../etc/passwd")
            XCTFail("Expected relative traversal rejection")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        do {
            try await meshProvider.remove("/srv/worktrees/feat-a", recursive: true)
            XCTFail("Expected root removal rejection")
        } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
    }

    func testSFTPWorkspaceFileProviderFailClosedCanonicalJailAndSymlinkDefenses() async throws {
        let fs = SFTPUploadMockFS()
        let root = "/srv/worktrees/feat-a"
        fs.entries[root] = .init(data: Data(), permissions: 0o040755, isSymlink: false, isDirectory: true)
        fs.entries["\(root)/inside.txt"] = .init(data: Data("0123456789".utf8), permissions: 0o100644, isSymlink: false, isDirectory: false)
        fs.entries["\(root)/escape-dir"] = .init(data: Data(), permissions: 0o120777, isSymlink: true, isDirectory: false)
        fs.entries["\(root)/leaf-link"] = .init(data: Data(), permissions: 0o120777, isSymlink: true, isDirectory: false)
        fs.entries["/etc/passwd"] = .init(data: Data("root:x:0:0".utf8), permissions: 0o100644, isSymlink: false, isDirectory: false)
        fs.realPathMap[root] = root
        fs.realPathMap["\(root)/escape-dir"] = "/etc"
        fs.realPathMap["\(root)/escape-dir/passwd"] = "/etc/passwd"
        fs.realPathMap["\(root)/leaf-link"] = "/etc/passwd"
        fs.failRealPathFor["\(root)/broken-dir"] = SFTPError.statusFailure

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        var noSigPipe: Int32 = 1
        _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let done = expectation(description: "mock jail SFTP server")
        DispatchQueue.global().async {
            defer { _ = Darwin.close(serverFD); done.fulfill() }
            SFTPUploadMockFS.runServer(fd: serverFD, fs: fs, config: .init(advertisePosixRename: false))
        }
        let client = try await SFTPSocketPairHandle.connect(owning: clientFD)
        let provider = SFTPWorkspaceFileProvider.remoteSFTP(
            hostID: UUID(),
            rootPath: root,
            client: client,
            isLockedToRoot: true
        )

        // Escaping symlink dir blocked across list, lstat, write, mkdir, rename, remove.
        do { _ = try await provider.listDirectory("escape-dir"); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { _ = try await provider.stat("escape-dir/passwd", followSymlinks: false); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { try await provider.writeText("x", to: "escape-dir/pwn"); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { try await provider.makeDirectory("escape-dir/sub"); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { try await provider.rename(from: "inside.txt", to: "escape-dir/pwn"); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { try await provider.rename(from: "inside.txt", to: root); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}
        do { try await provider.remove("escape-dir/passwd"); XCTFail() } catch WorkspaceFileProviderError.pathEscapesWorkspaceRoot {}

        // REALPATH failure fails closed (never proceeds on error).
        do { _ = try await provider.listDirectory("broken-dir"); XCTFail() } catch SFTPError.remoteStatus(code: SFTPError.statusFailure, _) {}

        // writeText refuses symlink leaf inside root.
        do { try await provider.writeText("x", to: "leaf-link"); XCTFail() } catch WorkspaceFileProviderError.symlinkRejected {}

        // Bounded readData rejects oversize without unbounded temp download.
        do { _ = try await provider.readData("inside.txt", maxBytes: 4); XCTFail() } catch WorkspaceFileProviderError.fileTooLarge(limit: 4) {}
        let okData = try await provider.readData("inside.txt", maxBytes: 64)
        XCTAssertEqual(okData, Data("0123456789".utf8))

        // remove(recursive: true) on a symlink MUST unlink symlink via removeFile, NEVER openDir!
        try await provider.remove("escape-dir", recursive: true)
        fs.lock.withLock {
            XCTAssertTrue(fs.openDirCalls.isEmpty, "Recursive remove of symlink must never call OPENDIR")
            XCTAssertEqual(fs.removeCalls, ["\(root)/escape-dir"])
            XCTAssertNotNil(fs.entries["/etc/passwd"], "External target must remain untouched")
        }

        client.close()
        await fulfillment(of: [done], timeout: 5)
    }
}
