import CryptoKit
import Darwin
import Foundation
import OSLog
import SSHMonCore

public enum TerminalWorkspaceLayoutStoreError: Error, Sendable, Equatable {
    case invalidAccountID
    case symlinkRejected
    case fileTooLarge
    case ioFailed(Int32)
}

/// Non-secret iOS/iPadOS workspace layout snapshot persisted per verified account.
/// Contains strictly tab ordering, split-tree geometry, companion pane state, and
/// non-secret session routing hints (zero passwords, private keys, tokens, or screen content).
public struct TerminalWorkspaceLayoutSnapshot: Codable, Equatable, Sendable {
    public struct SessionHint: Codable, Equatable, Sendable {
        public let sessionID: UUID
        public let title: String
        public let subtitle: String
        public let serverID: UUID?
        public let host: String
        public let port: Int
        public let username: String
        public let peerNodeID: String?
        public let peerService: AirTTYPeerService?
        public let hostNodeID: String
        public let ptySessionID: String?
        public let temporaryFontSizeOffset: Double

        public init(
            sessionID: UUID,
            title: String,
            subtitle: String,
            serverID: UUID?,
            host: String,
            port: Int,
            username: String,
            peerNodeID: String?,
            peerService: AirTTYPeerService?,
            hostNodeID: String,
            ptySessionID: String?,
            temporaryFontSizeOffset: Double = 0
        ) {
            self.sessionID = sessionID
            self.title = title
            self.subtitle = subtitle
            self.serverID = serverID
            self.host = host
            self.port = port
            self.username = username
            self.peerNodeID = peerNodeID
            self.peerService = peerService
            self.hostNodeID = hostNodeID
            self.ptySessionID = ptySessionID
            self.temporaryFontSizeOffset = temporaryFontSizeOffset.isFinite ? temporaryFontSizeOffset : 0
        }

        public var nonSecretTarget: AirTTYConnectionTarget {
            let serverKey = serverID?.uuidString ?? peerNodeID ?? sessionID.uuidString
            return AirTTYConnectionTarget(
                serverID: serverKey,
                local: false,
                host: host,
                port: (1...65535).contains(port) ? port : 22,
                username: username,
                peerNodeID: peerNodeID,
                peerService: peerService
            )
        }
    }

    public static let currentVersion = 1

    public let version: Int
    public let splitTree: TerminalSplitTree?
    public let companionPane: TerminalStore.CompanionPaneKind?
    public let companionFraction: Double
    public let activeSessionID: UUID?
    public let sessionOrder: [UUID]
    public let sessionHints: [SessionHint]

    public init(
        splitTree: TerminalSplitTree?,
        companionPane: TerminalStore.CompanionPaneKind?,
        companionFraction: Double,
        activeSessionID: UUID?,
        sessionOrder: [UUID],
        sessionHints: [SessionHint]
    ) {
        self.version = Self.currentVersion
        self.splitTree = splitTree
        self.companionPane = companionPane
        self.companionFraction = companionFraction.isFinite ? min(0.72, max(0.28, companionFraction)) : 0.50
        self.activeSessionID = activeSessionID
        self.sessionOrder = sessionOrder
        self.sessionHints = sessionHints
    }
}

/// Account-isolated, owner-only (`0600`), symlink-safe, backup-excluded storage for iOS terminal
/// workspace layout and non-secret session restoration hints (P2-06C-D).
public final class TerminalWorkspaceLayoutStore: Sendable {
    private static let logger = Logger(subsystem: "com.airtty", category: "terminal-layout-store")
    private static let maxFileBytes = 512 * 1024

    public let directoryURL: URL

    public init(directoryURL: URL = TerminalWorkspaceLayoutStore.defaultDirectoryURL()) {
        self.directoryURL = directoryURL
    }

    public static func defaultDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("AirTTY", isDirectory: true)
            .appendingPathComponent("terminal-workspace-layout", isDirectory: true)
    }

    public static func accountFileStem(for accountID: String) -> String? {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func fileURL(for accountID: String) throws -> URL {
        guard let stem = Self.accountFileStem(for: accountID) else {
            throw TerminalWorkspaceLayoutStoreError.invalidAccountID
        }
        return directoryURL.appendingPathComponent("\(stem).json", isDirectory: false)
    }

    public func load(for accountID: String) throws -> TerminalWorkspaceLayoutSnapshot? {
        let targetURL = try fileURL(for: accountID)
        try ensureNotSymlinkIfPresent(directoryURL)
        let fd = Darwin.open(targetURL.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            if err == ELOOP { throw TerminalWorkspaceLayoutStoreError.symlinkRejected }
            throw TerminalWorkspaceLayoutStoreError.ioFailed(err)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw TerminalWorkspaceLayoutStoreError.symlinkRejected
        }
        guard st.st_size >= 0, st.st_size <= Int64(Self.maxFileBytes) else {
            throw TerminalWorkspaceLayoutStoreError.fileTooLarge
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.readToEnd(), !data.isEmpty else { return nil }
        let decoded = try JSONDecoder().decode(TerminalWorkspaceLayoutSnapshot.self, from: data)
        guard decoded.version == TerminalWorkspaceLayoutSnapshot.currentVersion else { return nil }
        return decoded
    }

    public func save(_ snapshot: TerminalWorkspaceLayoutSnapshot, for accountID: String) throws {
        let targetURL = try fileURL(for: accountID)
        try prepareSecureDirectory()
        try ensureNotSymlinkIfPresent(targetURL)

        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maxFileBytes else {
            throw TerminalWorkspaceLayoutStoreError.fileTooLarge
        }

        let stagingURL = directoryURL.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        let fd = Darwin.open(stagingURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        if fd < 0 {
            throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                _ = Darwin.unlink(stagingURL.path)
            }
        }

        do {
            try writeAll(data, to: fd)
            if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
                throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
            }
            if Darwin.fsync(fd) != 0 {
                throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
            }
            if Darwin.close(fd) != 0 {
                closed = true
                throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
            }
            closed = true

            try applyProtectionAndBackupExclusion(to: stagingURL)
            if Darwin.rename(stagingURL.path, targetURL.path) != 0 {
                throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
            }
            try applyProtectionAndBackupExclusion(to: targetURL)
            if Darwin.chmod(targetURL.path, mode_t(0o600)) != 0 {
                throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
            }
        } catch {
            Self.logger.error("Layout store save failed, code \((error as NSError).code)")
            throw error
        }
    }

    public func clear(for accountID: String) throws {
        let targetURL = try fileURL(for: accountID)
        var st = stat()
        if Darwin.lstat(targetURL.path, &st) != 0 {
            if errno == ENOENT { return }
            throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw TerminalWorkspaceLayoutStoreError.symlinkRejected
        }
        if Darwin.unlink(targetURL.path) != 0, errno != ENOENT {
            throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
        }
    }

    private func prepareSecureDirectory() throws {
        try ensureNotSymlinkIfPresent(directoryURL)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try ensureNotSymlinkIfPresent(directoryURL)
        if Darwin.chmod(directoryURL.path, mode_t(0o700)) != 0 {
            throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = directoryURL
        try mutableDir.setResourceValues(resourceValues)
    }

    private func ensureNotSymlinkIfPresent(_ url: URL) throws {
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw TerminalWorkspaceLayoutStoreError.symlinkRejected
        }
    }

    private func applyProtectionAndBackupExclusion(to url: URL) throws {
        try FileManager.default.setAttributes(
            [
                .posixPermissions: 0o600,
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            ],
            ofItemAtPath: url.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw TerminalWorkspaceLayoutStoreError.ioFailed(errno)
                }
                remaining -= written
                offset += written
            }
        }
    }
}
