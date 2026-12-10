import Foundation
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPSession {
    // MARK: - Follow Terminal Path

    func toggleAutoFollowTerminal() {
        setAutoFollowTerminal(!autoFollowTerminal)
    }

    func setAutoFollowTerminal(_ enabled: Bool) {
        guard autoFollowTerminal != enabled else {
            if enabled {
                followTerminalPath(silentIfUnavailable: false)
            }
            return
        }
        autoFollowTerminal = enabled
        errorMessage = ""
        if enabled {
            statusMessage = "已开启跟随终端目录"
            followTerminalPath(silentIfUnavailable: true)
        } else {
            statusMessage = "已关闭跟随终端目录"
        }
    }

    func resolveTerminalPathCandidate(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return currentPath }
        if trimmed == "-" {
            return backHistory.last ?? currentPath
        }
        if trimmed == "~" {
            return SFTPPath.normalize(homeDirectory)
        }
        if trimmed.hasPrefix("~/") || trimmed.hasPrefix("~\\") {
            let suffix = String(trimmed.dropFirst(2)).replacingOccurrences(of: "\\", with: "/")
            return SFTPPath.join(homeDirectory, suffix)
        }
        let normalized = SFTPPath.normalize(trimmed)
        if normalized.hasPrefix("/") {
            return normalized
        }
        return SFTPPath.join(currentPath, trimmed.replacingOccurrences(of: "\\", with: "/"))
    }

    func followTerminalPath(silentIfUnavailable: Bool = false) {
        Task { @MainActor [weak self] in
            guard let self, self.isDemo || self.status == .connected || !silentIfUnavailable else { return }
            let generation = self.generation
            guard let terminal = self.activeTerminalProvider?() else {
                if silentIfUnavailable {
                    self.statusMessage = "已开启跟随（打开终端后自动同步目录）"
                } else {
                    self.errorMessage = "尚未开启此服务器的 SSH 终端，无法获取终端当前目录。"
                }
                return
            }
            if !terminal.isDemo && terminal.status != .connected && terminal.fullRemoteDirectory.isEmpty {
                if silentIfUnavailable {
                    self.statusMessage = "已开启跟随（终端连接后自动同步目录）"
                } else {
                    self.errorMessage = "SSH 终端尚未连接，请先连接终端后再同步目录。"
                }
                return
            }
            let previousStatus = self.statusMessage
            if !silentIfUnavailable {
                self.statusMessage = "正在读取终端路径…"
            }
            guard let directory = await terminal.resolveCurrentRemoteDirectory(), !directory.isEmpty else {
                if silentIfUnavailable {
                    self.statusMessage = self.autoFollowTerminal ? "跟随终端已开启" : previousStatus
                } else {
                    self.statusMessage = previousStatus
                    self.errorMessage = "暂时无法读取终端当前路径。"
                }
                return
            }
            guard self.generation == generation, self.status != .failed else { return }
            let resolved = self.resolveTerminalPathCandidate(directory)
            self.errorMessage = ""
            self.statusMessage = self.autoFollowTerminal ? "跟随中：\(resolved)" : "已同步终端路径：\(resolved)"
            self.navigate(to: resolved)
        }
    }

    func handleTerminalDirectoryChanged(_ path: String, verified: Bool = true) {
        guard autoFollowTerminal, isPresented, isDemo || status == .connected, !path.isEmpty else { return }
        let resolved = resolveTerminalPathCandidate(path)
        guard !resolved.isEmpty, resolved != currentPath else { return }
        if isDemo || verified {
            statusMessage = "跟随中：\(resolved)"
            navigate(to: resolved)
            if !verified {
                activeTerminalProvider?()?.recordSyncedDirectoryFromSFTP(resolved)
            }
            return
        }
        // Unverified heuristic `cd <arg>` (e.g. minimal PEER_PTY shell without OSC 7):
        // verify the target directory actually exists before navigating so failed `cd` commands never show errors.
        guard status == .connected, let activeClient = client, activeClient.isConnected else { return }
        directoryTask?.cancel()
        let token = UUID()
        directoryToken = token
        directoryTask = Task { [weak self] in
            guard let self else { return }
            let canonical: String
            do {
                let rawCanonical = try await activeClient.realPath(resolved)
                canonical = try await self.canonicalizedLockedDirectory(rawCanonical, client: activeClient)
                let attrs = try await activeClient.stat(canonical, followSymlinks: true)
                guard attrs.isDirectory else { return }
            } catch {
                // A heuristic terminal path may not exist. The connection observer handles stream errors.
                return
            }
            guard !Task.isCancelled, self.directoryToken == token, canonical != self.currentPath else { return }
            self.statusMessage = "跟随中：\(canonical)"
            self.activeTerminalProvider?()?.recordSyncedDirectoryFromSFTP(canonical)
            await self.loadDirectoryInternal(path: canonical, recordHistory: true, token: token)
        }
    }
}
