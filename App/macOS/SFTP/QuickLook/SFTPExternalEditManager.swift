import AppKit
import Darwin
import Foundation
import SSHMonCore
import SSHMonSSHMac

struct SFTPEditorJumpLocation: Equatable, Sendable {
    let line: Int?
    let column: Int?

    init(line: Int?, column: Int? = nil) {
        self.line = line.flatMap { $0 > 0 ? $0 : nil }
        self.column = column.flatMap { $0 > 0 ? $0 : nil }
    }

    var hasLineTarget: Bool { line != nil }
}

@MainActor
final class SFTPExternalEditManager {
    typealias UploadHandler = @MainActor (SFTPDirectoryEntry, URL, Data) async throws -> Void
    typealias FileUploadHandler = @MainActor (SFTPDirectoryEntry, URL, UInt64) async throws -> Void

    nonisolated static let maxExternalEditBytes: UInt64 = 32 * 1_024 * 1_024
    nonisolated static let fileTooLargeMessage = "文件较大（超过 32 MB），请直接下载到本地后编辑。"

    let sessionID: UUID
    let rootBaseDirectoryURL: URL
    let debounceInterval: TimeInterval

    var activeItems: [ExternalEditItem] = [] {
        didSet {
            if oldValue != activeItems {
                onItemsChanged?(activeItems)
            }
        }
    }

    var onItemsChanged: (([ExternalEditItem]) -> Void)?
    private var hasCustomApplicationOpener: Bool
    var applicationOpener: @MainActor (URL, URL?) async throws -> Void {
        didSet { hasCustomApplicationOpener = true }
    }
    var lineAwareApplicationOpener: (@MainActor (URL, URL?, SFTPEditorJumpLocation?) async throws -> Void)?
    private(set) var lastOpenedJumpLocation: SFTPEditorJumpLocation?

    final class WatchContext {
        let id: UUID
        let entry: SFTPDirectoryEntry
        let watchDirectoryURL: URL
        let localURL: URL
        var lastSyncedHash: String
        var trackedInode: ino_t
        var directorySource: DispatchSourceFileSystemObject?
        var fileSource: DispatchSourceFileSystemObject?
        var needsFileSourceRearm = false
        var debounceTask: Task<Void, Never>?
        var isUploading = false
        var pendingRecheckAfterUpload = false
        var isStopped = false
        let fileUploader: FileUploadHandler

        init(
            id: UUID,
            entry: SFTPDirectoryEntry,
            watchDirectoryURL: URL,
            localURL: URL,
            lastSyncedHash: String,
            trackedInode: ino_t,
            fileUploader: @escaping FileUploadHandler
        ) {
            self.id = id
            self.entry = entry
            self.watchDirectoryURL = watchDirectoryURL
            self.localURL = localURL
            self.lastSyncedHash = lastSyncedHash
            self.trackedInode = trackedInode
            self.fileUploader = fileUploader
        }
    }

    var watches: [UUID: WatchContext] = [:]

    /// Default user-private external-edit staging root inside `FileManager.default.temporaryDirectory`
    /// (sandbox container `Data/tmp` on MAS; per-user `/var/folders/.../T` on Direct — never shared `/tmp`).
    nonisolated static func defaultRootBaseDirectoryURL(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        uid: uid_t = getuid()
    ) -> URL {
        temporaryDirectory.appendingPathComponent("airtty-edit-\(uid)", isDirectory: true)
    }

    init(
        sessionID: UUID,
        rootBaseDirectoryURL: URL = SFTPExternalEditManager.defaultRootBaseDirectoryURL(),
        debounceInterval: TimeInterval = 0.25,
        applicationOpener: (@MainActor (URL, URL?) async throws -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.rootBaseDirectoryURL = rootBaseDirectoryURL
        self.debounceInterval = debounceInterval
        self.hasCustomApplicationOpener = (applicationOpener != nil)
        self.applicationOpener = applicationOpener ?? Self.defaultOpenInApplication
    }

    var sessionStagingDirectoryURL: URL {
        rootBaseDirectoryURL.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    @discardableResult
    func prepareSessionStagingDirectory() throws -> URL {
        let sessionDir = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: rootBaseDirectoryURL,
            components: [sessionID.uuidString]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: sessionDir)
        return sessionDir
    }

    static func defaultOpenInApplication(fileURL: URL, applicationURL: URL?) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let applicationURL {
            _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: applicationURL, configuration: config)
            return
        }
        if let resolvedApp = NSWorkspace.shared.urlForApplication(toOpen: fileURL) {
            _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: resolvedApp, configuration: config)
            return
        }
        if let textEditURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: textEditURL, configuration: config)
            return
        }
        guard NSWorkspace.shared.open(fileURL) else {
            throw SFTPError.localFileError("无法找到可打开「\(fileURL.lastPathComponent)」的本机应用。")
        }
    }

    @discardableResult
    func startExternalEdit(
        for entry: SFTPDirectoryEntry,
        applicationURL: URL? = nil,
        jumpLocation: SFTPEditorJumpLocation? = nil,
        launchApplication: Bool = true,
        downloader: @escaping @MainActor (SFTPDirectoryEntry, URL) async throws -> Void,
        uploader: @escaping UploadHandler
    ) async throws -> ExternalEditItem {
        try await startStreamingExternalEdit(
            for: entry,
            applicationURL: applicationURL,
            jumpLocation: jumpLocation,
            launchApplication: launchApplication,
            downloader: downloader,
            fileUploader: { targetEntry, localURL, _ in
                let localPath = localURL.path
                let maxBytes = Self.maxExternalEditBytes
                let data = try await Task.detached(priority: .utility) {
                    try SFTPExternalEditFileInspector.readVerifiedData(at: localPath, maxBytes: maxBytes)
                }.value
                try await uploader(targetEntry, localURL, data)
            }
        )
    }

    @discardableResult
    func startStreamingExternalEdit(
        for entry: SFTPDirectoryEntry,
        applicationURL: URL? = nil,
        jumpLocation: SFTPEditorJumpLocation? = nil,
        launchApplication: Bool = true,
        downloader: @escaping @MainActor (SFTPDirectoryEntry, URL) async throws -> Void,
        fileUploader: @escaping FileUploadHandler
    ) async throws -> ExternalEditItem {
        guard !entry.navigatesAsDirectory,
              entry.kind == .regularFile || (entry.kind == .symlink && !entry.targetIsDirectory) else {
            throw SFTPStagingSecurityError.unsupportedEntryKind
        }
        if let knownSize = entry.size, knownSize > Self.maxExternalEditBytes {
            throw SFTPStagingSecurityError.fileTooLargeForExternalEdit(Self.maxExternalEditBytes)
        }
        let safeName = try SFTPPath.validateSingleName(entry.name)

        if let existing = activeItems.first(where: { $0.remotePath == entry.path }) {
            stopWatching(existing.id)
        }

        let watchID = UUID()
        let watchDir = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: rootBaseDirectoryURL,
            components: [sessionID.uuidString, watchID.uuidString.lowercased()]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: sessionStagingDirectoryURL)
        let localURL = watchDir.appendingPathComponent(safeName, isDirectory: false)

        let initialHash: String
        let initialInode: ino_t
        do {
            try await downloader(entry, localURL)
            try Task.checkCancellation()
            let st = try SFTPSecureStaging.verifyRegularFile(at: localURL)
            let actualSize = UInt64(max(0, st.st_size))
            if actualSize > Self.maxExternalEditBytes {
                try? FileManager.default.removeItem(at: watchDir)
                throw SFTPStagingSecurityError.fileTooLargeForExternalEdit(Self.maxExternalEditBytes)
            }
            guard Darwin.chmod(localURL.path, mode_t(0o600)) == 0 else {
                throw SFTPStagingSecurityError.insecureStagedFile("无法设置 0600 文件权限")
            }
            let localPath = localURL.path
            let maxBytes = Self.maxExternalEditBytes
            let inspection: (byteCount: UInt64, sha256Hex: String)
            do {
                inspection = try await Task.detached(priority: .utility) {
                    try SFTPExternalEditFileInspector.inspectFile(at: localPath, maxBytes: maxBytes)
                }.value
            } catch SFTPError.fileTooLargeForEditor {
                throw SFTPStagingSecurityError.fileTooLargeForExternalEdit(Self.maxExternalEditBytes)
            }
            try Task.checkCancellation()
            initialHash = inspection.sha256Hex
            initialInode = st.st_ino
        } catch {
            try? FileManager.default.removeItem(at: watchDir)
            throw error
        }

        let context = WatchContext(
            id: watchID,
            entry: entry,
            watchDirectoryURL: watchDir,
            localURL: localURL,
            lastSyncedHash: initialHash,
            trackedInode: initialInode,
            fileUploader: fileUploader
        )
        watches[watchID] = context
        armDirectoryWatcher(for: context)
        armFileWatcher(for: context)

        let item = ExternalEditItem(
            id: watchID,
            remotePath: entry.path,
            fileName: safeName,
            localURL: localURL,
            permissions: entry.permissions
        )
        activeItems.insert(item, at: 0)
        lastOpenedJumpLocation = jumpLocation

        if launchApplication {
            do {
                if let lineAwareApplicationOpener {
                    try await lineAwareApplicationOpener(localURL, applicationURL, jumpLocation)
                } else if hasCustomApplicationOpener {
                    try await applicationOpener(localURL, applicationURL)
                } else if let jumpLocation, jumpLocation.hasLineTarget {
                    try await Self.openInCodeEditorAtLine(
                        fileURL: localURL,
                        applicationURL: applicationURL,
                        location: jumpLocation
                    )
                } else {
                    try await applicationOpener(localURL, applicationURL)
                }
            } catch {
                stopWatching(watchID)
                throw error
            }
        }

        return item
    }

    func stopWatching(_ id: UUID) {
        guard let context = watches.removeValue(forKey: id) else {
            activeItems.removeAll { $0.id == id }
            return
        }
        teardownContext(context, removeDirectory: true)
        activeItems.removeAll { $0.id == id }
    }

    func stopAll() {
        let allContexts = Array(watches.values)
        watches.removeAll()
        for context in allContexts {
            teardownContext(context, removeDirectory: false)
        }
        activeItems.removeAll()
        try? FileManager.default.removeItem(at: sessionStagingDirectoryURL)
    }
}
