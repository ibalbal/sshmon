import AppKit
import Darwin
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension AppModel {
    // MARK: - Single-Click Permanent ~/.ssh Bookmark & Optional ~/.ssh/config Importer

    static let sshDirectoryBookmarkDefaultsKey = "ssh.directory-bookmark.v1"
    private static let maxSSHConfigBytes = 1_048_576
    private static let maxImportedKeyBytes = 256 * 1024

    struct SSHConfigDiscoveryResult: Equatable {
        var entries: [ImportedSSHHostEntry]
        var authorizedDirectoryPath: String?
        var bookmarkAuthorized: Bool
        var message: String?
    }

    var hasAuthorizedSSHDirectoryBookmark: Bool {
        guard !isDemo else { return true }
        return (defaults.data(forKey: Self.sshDirectoryBookmarkDefaultsKey)?.isEmpty == false)
    }

    static func realUserHomeDirectoryURL() -> URL {
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            let path = String(cString: dirPtr)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    func defaultSSHDirectoryURL() -> URL {
        Self.realUserHomeDirectoryURL().appendingPathComponent(".ssh", isDirectory: true)
    }

    /// Reads `~/.ssh/config` silently ONLY if the user previously authorized the `.ssh` folder bookmark.
    /// Never opens `NSOpenPanel` or prompts during startup.
    func loadDiscoveredSSHConfigHostsFromSavedBookmark() -> SSHConfigDiscoveryResult {
        if isDemo {
            return SSHConfigDiscoveryResult(
                entries: [
                    ImportedSSHHostEntry(alias: "prod-api-01", hostName: "10.0.1.12", port: 22, username: "deploy", identityFile: "~/.ssh/id_ed25519"),
                    ImportedSSHHostEntry(alias: "gpu-train-02", hostName: "192.168.50.88", port: 2222, username: "ubuntu", identityFile: "~/.ssh/id_ed25519"),
                    ImportedSSHHostEntry(alias: "staging-db", hostName: "db.staging.internal", port: 22, username: "postgres", proxyJump: "bastion")
                ],
                authorizedDirectoryPath: "~/.ssh",
                bookmarkAuthorized: true,
                message: nil
            )
        }
        guard let bookmarkData = defaults.data(forKey: Self.sshDirectoryBookmarkDefaultsKey),
              !bookmarkData.isEmpty else {
            return SSHConfigDiscoveryResult(entries: [], authorizedDirectoryPath: nil, bookmarkAuthorized: false, message: nil)
        }
        guard let resolved = resolveSecurityScopedBookmark(bookmarkData) else {
            return SSHConfigDiscoveryResult(
                entries: [],
                authorizedDirectoryPath: nil,
                bookmarkAuthorized: false,
                message: "之前的 ~/.ssh 授权书签已失效，请重新关联一次。"
            )
        }
        let url = resolved.url
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        if resolved.isStale, let refreshed = makeReadOnlyBookmark(for: url) {
            defaults.set(refreshed, forKey: Self.sshDirectoryBookmarkDefaultsKey)
        }
        return readAndParseSSHConfig(at: url, bookmarkAuthorized: true)
    }

    func authorizeSSHDirectoryAndParseConfig(
        completion: @escaping @MainActor (SSHConfigDiscoveryResult) -> Void
    ) {
        if isDemo {
            completion(loadDiscoveredSSHConfigHostsFromSavedBookmark())
            return
        }
        let picker = NSOpenPanel()
        picker.title = "授权访问 ~/.ssh 目录"
        picker.message = "选择 .ssh 文件夹（仅需授权一次，之后自动可用），或直接选择单个 SSH config 文件。"
        picker.prompt = "授权访问 .ssh"
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        let sshDir = defaultSSHDirectoryURL()
        picker.directoryURL = FileManager.default.fileExists(atPath: sshDir.path)
            ? sshDir
            : Self.realUserHomeDirectoryURL()
        picker.presentNonBlocking { [weak self] response in
            guard let self, response == .OK, let selectedURL = picker.url else { return }
            let started = selectedURL.startAccessingSecurityScopedResource()
            defer {
                if started { selectedURL.stopAccessingSecurityScopedResource() }
            }
            let isDir = (try? selectedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            var savedBookmark = false
            if isDir, let bookmarkData = self.makeReadOnlyBookmark(for: selectedURL) {
                self.defaults.set(bookmarkData, forKey: Self.sshDirectoryBookmarkDefaultsKey)
                savedBookmark = true
            }
            let result = self.readAndParseSSHConfig(at: selectedURL, bookmarkAuthorized: savedBookmark || self.hasAuthorizedSSHDirectoryBookmark)
            completion(result)
        }
    }

    @discardableResult
    func importSSHConfigHosts(
        _ entries: [ImportedSSHHostEntry],
        selectedIDs: Set<String>
    ) -> (added: Int, skipped: Int, keysImportedToKeychain: Int) {
        let chosen = entries.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return (0, 0, 0) }

        var scopedDirURL: URL?
        var startedScope = false
        if !isDemo,
           let bookmarkData = defaults.data(forKey: Self.sshDirectoryBookmarkDefaultsKey),
           let resolved = resolveSecurityScopedBookmark(bookmarkData) {
            scopedDirURL = resolved.url
            startedScope = resolved.url.startAccessingSecurityScopedResource()
        }
        defer {
            if startedScope, let scopedDirURL {
                scopedDirURL.stopAccessingSecurityScopedResource()
            }
        }

        let realHome = Self.realUserHomeDirectoryURL().path
        var added = 0
        var skipped = 0
        var keysImported = 0

        let plan = SSHConfigImporter.synthesizeImportPlan(
            entries: entries,
            selectedAliases: Set(chosen.map(\.alias)),
            existingJumpChannels: jumpChannels
        )

        var addedJumps = false
        for var jump in plan.synthesizedJumpChannels {
            if !jump.identityFile.isEmpty {
                let secured = resolveAndSecureImportedJumpKey(
                    rawKeyPath: jump.identityFile,
                    channelID: jump.id,
                    authorizedSSHDir: scopedDirURL,
                    realHome: realHome
                )
                if let kcPath = secured.keychainPath {
                    jump.identityFile = kcPath
                    jump.privateKeyBookmarkBase64 = nil
                    keysImported += 1
                } else if let bm = secured.bookmarkBase64 {
                    jump.identityFile = secured.resolvedPath
                    jump.privateKeyBookmarkBase64 = bm
                }
            }
            if let rawCert = jump.certificatePath, !rawCert.isEmpty {
                let certURL = resolveImportedPathURL(rawPath: rawCert, authorizedSSHDir: scopedDirURL, realHome: realHome)
                jump.certificatePath = certURL.path
                jump.certificateBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: certURL)
            }
            jumpChannels.append(jump)
            addedJumps = true
        }
        if addedJumps {
            persistJumpChannels()
        }

        for var server in plan.servers {
            let duplicate = servers.contains {
                !$0.isPeerSelfHost
                    && $0.jumpChannelID == server.jumpChannelID
                    && $0.peerNodeID == nil
                    && $0.host.caseInsensitiveCompare(server.host) == .orderedSame
                    && $0.port == server.port
                    && $0.username == server.username
            }
            if duplicate {
                skipped += 1
                continue
            }

            if !server.privateKeyPath.isEmpty {
                let imported = resolveAndSecureImportedKey(
                    rawKeyPath: server.privateKeyPath,
                    serverID: server.id,
                    authorizedSSHDir: scopedDirURL,
                    realHome: realHome
                )
                if let keychainPath = imported.keychainPath {
                    server.privateKeyPath = keychainPath
                    server.privateKeyBookmarkBase64 = nil
                    keysImported += 1
                } else if let bookmark = imported.bookmarkBase64 {
                    server.privateKeyPath = imported.resolvedPath
                    server.privateKeyBookmarkBase64 = bookmark
                }
            }
            if let rawCert = server.certificatePath, !rawCert.isEmpty {
                let certURL = resolveImportedPathURL(rawPath: rawCert, authorizedSSHDir: scopedDirURL, realHome: realHome)
                server.certificatePath = certURL.path
                server.certificateBookmarkBase64 = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: certURL)
            }

            // Publishing consumes the pending Keychain revision. Give the live session
            // exactly the record that will be loaded on the next launch.
            let index = servers.endIndex
            servers.append(server)
            createSession(servers[index])
            added += 1
        }

        if selectedID == nil {
            selectedID = servers.first?.id
        }
        if added > 0 {
            persist()
            synchronizeStripIfNeeded()
            meshController.notifyServerStateChanged()
        }
        return (added, skipped, keysImported)
    }

    // MARK: - Private Helpers

    private func readAndParseSSHConfig(at url: URL, bookmarkAuthorized: Bool) -> SSHConfigDiscoveryResult {
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let configURL = isDir ? url.appendingPathComponent("config", isDirectory: false) : url
        let dirPath = isDir ? url.path : url.deletingLastPathComponent().path

        guard FileManager.default.isReadableFile(atPath: configURL.path) else {
            return SSHConfigDiscoveryResult(
                entries: [],
                authorizedDirectoryPath: dirPath,
                bookmarkAuthorized: bookmarkAuthorized,
                message: "已授权目录，但未找到可读的 config 文件（\(configURL.lastPathComponent)）。"
            )
        }
        if let size = (try? configURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > Self.maxSSHConfigBytes {
            return SSHConfigDiscoveryResult(
                entries: [],
                authorizedDirectoryPath: dirPath,
                bookmarkAuthorized: bookmarkAuthorized,
                message: "SSH config 文件超过 1 MB 限制，已停止解析。"
            )
        }
        guard let data = try? Data(contentsOf: configURL),
              data.count <= Self.maxSSHConfigBytes,
              String(data: data, encoding: .utf8) != nil else {
            return SSHConfigDiscoveryResult(
                entries: [],
                authorizedDirectoryPath: dirPath,
                bookmarkAuthorized: bookmarkAuthorized,
                message: "无法读取 SSH config 文件内容。"
            )
        }
        let parsed = SSHConfigImporter.parseFile(
            at: configURL,
            homeDirectory: Self.realUserHomeDirectoryURL().path
        )
        return SSHConfigDiscoveryResult(
            entries: parsed,
            authorizedDirectoryPath: dirPath,
            bookmarkAuthorized: bookmarkAuthorized,
            message: parsed.isEmpty ? "未在配置文件中发现具体的 Host 条目（已忽略仅含通配符的 Host *）。" : nil
        )
    }

    private func resolveImportedPathURL(rawPath: String, authorizedSSHDir: URL?, realHome: String) -> URL {
        let expanded = SSHConfigImporter.expandTilde(rawPath, homeDirectory: realHome)
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded)
        }
        if let authorizedSSHDir {
            return authorizedSSHDir.appendingPathComponent(expanded)
        }
        return URL(fileURLWithPath: expanded)
    }

    private func resolveAndSecureImportedJumpKey(
        rawKeyPath: String,
        channelID: UUID,
        authorizedSSHDir: URL?,
        realHome: String
    ) -> (keychainPath: String?, bookmarkBase64: String?, resolvedPath: String) {
        let candidateURL = resolveImportedPathURL(rawPath: rawKeyPath, authorizedSSHDir: authorizedSSHDir, realHome: realHome)
        if !isDemo,
           let pem = readBoundedUTF8(at: candidateURL, maxBytes: Self.maxImportedKeyBytes),
           pem.contains("PRIVATE KEY") {
            do {
                try storeSSHPrivateKey(pem, for: .jump(channelID), interactive: false)
                let pubURL = URL(fileURLWithPath: candidateURL.path + ".pub")
                if let pub = readBoundedUTF8(at: pubURL, maxBytes: 16 * 1024) {
                    cacheKeychainPublicKey(pub, fingerprint: "", for: channelID)
                }
                return (SSHJumpChannel.keychainPrivateKeyPath(for: channelID), nil, candidateURL.path)
            } catch {
                // Fall back to security-scoped bookmark below.
            }
        }
        let bookmark = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: candidateURL)
        return (nil, bookmark, candidateURL.path)
    }

    private func resolveAndSecureImportedKey(
        rawKeyPath: String,
        serverID: UUID,
        authorizedSSHDir: URL?,
        realHome: String
    ) -> (keychainPath: String?, bookmarkBase64: String?, resolvedPath: String) {
        let expanded = SSHConfigImporter.expandTilde(rawKeyPath, homeDirectory: realHome)
        let candidateURL: URL
        if expanded.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: expanded)
        } else if let authorizedSSHDir {
            candidateURL = authorizedSSHDir.appendingPathComponent(expanded)
        } else {
            candidateURL = URL(fileURLWithPath: expanded)
        }

        if !isDemo,
           let pem = readBoundedUTF8(at: candidateURL, maxBytes: Self.maxImportedKeyBytes),
           pem.contains("PRIVATE KEY") {
            do {
                try storeSSHPrivateKey(pem, for: .server(serverID), interactive: false)
                let pubURL = URL(fileURLWithPath: candidateURL.path + ".pub")
                if let pub = readBoundedUTF8(at: pubURL, maxBytes: 16 * 1024) {
                    cacheKeychainPublicKey(pub, fingerprint: "", for: serverID)
                }
                return (ServerDefinition.keychainPrivateKeyPath(for: serverID), nil, candidateURL.path)
            } catch {
                // Fall through to Security-Scoped Bookmark below if Keychain write fails.
            }
        }
        let bookmark = try? CredentialsStore.makeSecurityScopedBookmarkBase64(for: candidateURL)
        return (nil, bookmark, candidateURL.path)
    }

    private func readBoundedUTF8(at url: URL, maxBytes: Int) -> String? {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) {
            if values.isRegularFile == false { return nil }
            if let size = values.fileSize, size > maxBytes { return nil }
        }
        guard let data = try? Data(contentsOf: url),
              data.count <= maxBytes,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private func makeReadOnlyBookmark(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return scoped
        }
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func resolveSecurityScopedBookmark(_ data: Data) -> (url: URL, isStale: Bool)? {
        var isStale = false
        if let scoped = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return (scoped, isStale)
        }
        isStale = false
        if let plain = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return (plain, isStale)
        }
        return nil
    }
}
