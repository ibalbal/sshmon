import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Terminal ⌘+Click Remote File -> SFTP External Editor / QuickLook Bridge

    enum TerminalRemoteFileOutcome: Equatable {
        case openedInEditor(ExternalEditItem)
        case openedInQuickLook(URL)
        case navigatedDirectory(String)
        case failed(String)
    }

    static func resolveRemotePath(
        _ rawPath: String,
        baseDirectory: String?,
        homeDirectory: String = "/"
    ) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        let normalizedHome = canonicalizePOSIXPath(SFTPPath.normalize(homeDirectory.isEmpty ? "/" : homeDirectory))
        let joined: String
        if trimmed == "~" {
            joined = normalizedHome
        } else if trimmed.hasPrefix("~/") {
            joined = SFTPPath.join(normalizedHome, String(trimmed.dropFirst(2)))
        } else if trimmed.hasPrefix("/") {
            joined = SFTPPath.normalize(trimmed)
        } else if let baseDirectory, !baseDirectory.isEmpty {
            let expandedBase: String
            if baseDirectory == "~" {
                expandedBase = normalizedHome
            } else if baseDirectory.hasPrefix("~/") {
                expandedBase = SFTPPath.join(normalizedHome, String(baseDirectory.dropFirst(2)))
            } else {
                expandedBase = baseDirectory
            }
            joined = SFTPPath.join(expandedBase, trimmed)
        } else {
            joined = SFTPPath.join(normalizedHome, trimmed)
        }
        return canonicalizePOSIXPath(joined)
    }

    private static func canonicalizePOSIXPath(_ path: String) -> String {
        var stack: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(String(part))
            }
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }

    /// Ensures the SFTP session is connected before staging or stat-ing a remote file clicked from the terminal.
    func ensureConnectedForTerminalAction() async throws {
        if isDemo {
            showPreview()
            return
        }
        if status == .connected, (client?.isConnected == true || activeTestingExternalSyncTransport?.isConnected == true) {
            return
        }
        if status != .connecting {
            start()
        }
        if let task = connectTask {
            await task.value
        }
        guard status == .connected, (client != nil || activeTestingExternalSyncTransport != nil) else {
            throw SFTPError.disconnected
        }
    }

    func openRemotePathFromTerminal(
        _ rawPath: String,
        baseDirectory: String?,
        line: Int? = nil,
        column: Int? = nil,
        preferQuickLook: Bool = false,
        launchApplication: Bool = true,
        onDirectoryOpenSFTPPane: (() -> Void)? = nil
    ) async -> TerminalRemoteFileOutcome {
        do {
            try await ensureConnectedForTerminalAction()
        } catch {
            let msg = SSHOutputSanitizer.clean(error.localizedDescription)
            errorMessage = msg
            return .failed(msg)
        }

        let resolvedPath = Self.resolveRemotePath(
            rawPath,
            baseDirectory: baseDirectory,
            homeDirectory: homeDirectory
        )

        let entry: SFTPDirectoryEntry
        if isDemo {
            entry = resolveDemoEntry(for: resolvedPath)
        } else if let activeClient = client {
            do {
                let canonical = (try? await activeClient.realPath(resolvedPath)) ?? resolvedPath
                let attrs = try await activeClient.stat(canonical, followSymlinks: true)
                let name = (canonical as NSString).lastPathComponent
                let kind: SFTPDirectoryEntry.Kind = attrs.isDirectory ? .directory : .regularFile
                entry = SFTPDirectoryEntry(
                    name: name.isEmpty ? "/" : name,
                    path: canonical,
                    kind: kind,
                    targetIsDirectory: attrs.isDirectory,
                    size: attrs.size,
                    permissions: attrs.permissions,
                    modifiedAt: attrs.modificationTime
                )
            } catch {
                let msg = SSHOutputSanitizer.clean(error.localizedDescription)
                errorMessage = msg
                return .failed(msg)
            }
        } else {
            let name = (resolvedPath as NSString).lastPathComponent
            entry = SFTPDirectoryEntry(
                name: name.isEmpty ? "file" : name,
                path: resolvedPath,
                kind: .regularFile
            )
        }

        if entry.navigatesAsDirectory {
            onDirectoryOpenSFTPPane?()
            navigate(to: entry.path)
            return .navigatedDirectory(entry.path)
        }

        if preferQuickLook {
            if let stagedURL = await previewInQuickLook(entry, presentPanel: launchApplication) {
                return .openedInQuickLook(stagedURL)
            }
            return .failed(errorMessage.isEmpty ? "无法快速预览远程文件。" : errorMessage)
        }

        let jump = SFTPEditorJumpLocation(line: line, column: column)
        if let item = await openInExternalEditor(
            entry,
            jumpLocation: jump.hasLineTarget ? jump : nil,
            launchApplication: launchApplication
        ) {
            return .openedInEditor(item)
        }
        return .failed(errorMessage.isEmpty ? "无法打开远程文件进行编辑。" : errorMessage)
    }

    private func resolveDemoEntry(for path: String) -> SFTPDirectoryEntry {
        if demoFileSystem[path] != nil {
            let name = (path as NSString).lastPathComponent
            return SFTPDirectoryEntry(
                name: name.isEmpty ? "/" : name,
                path: path,
                kind: .directory,
                targetIsDirectory: true,
                permissions: 0o040755
            )
        }
        let parent = SFTPPath.parent(of: path)
        if let found = demoFileSystem[parent]?.first(where: { $0.path == path }) {
            return found
        }
        let name = (path as NSString).lastPathComponent
        let syntheticData = demoBinaryContents[path] ?? Data((demoTextContents[path] ?? "# Demo file \(path)\n").utf8)
        return SFTPDirectoryEntry(
            name: name.isEmpty ? "file.txt" : name,
            path: path,
            kind: .regularFile,
            size: UInt64(syntheticData.count),
            permissions: 0o100644,
            modifiedAt: Date()
        )
    }
}
