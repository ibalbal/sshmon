import AppKit
import CryptoKit
import Darwin
import Foundation
import Quartz
import QuickLookUI
import UniformTypeIdentifiers
import SSHMonCore

enum SFTPStagingSecurityError: LocalizedError, Equatable {
    case insecureStagingDirectory(String)
    case insecureStagedFile(String)
    case fileTooLargeForQuickLook(UInt64)
    case fileTooLargeForExternalEdit(UInt64)
    case unsupportedEntryKind

    var errorDescription: String? {
        switch self {
        case .insecureStagingDirectory(let reason):
            return "本地安全暂存目录校验失败：\(reason)"
        case .insecureStagedFile(let reason):
            return "本地暂存文件安全校验失败：\(reason)"
        case .fileTooLargeForQuickLook:
            return SFTPQuickLookController.fileTooLargeMessage
        case .fileTooLargeForExternalEdit:
            return SFTPExternalEditManager.fileTooLargeMessage
        case .unsupportedEntryKind:
            return "仅支持对普通文件执行此操作。"
        }
    }
}

enum SFTPSecureStaging {
    static func ensureSecureDirectoryChain(
        root: URL,
        components: [String],
        expectedUID: uid_t = getuid()
    ) throws -> URL {
        try createOrVerifyDirectory(at: root, expectedUID: expectedUID)
        var current = root
        for component in components {
            guard !component.isEmpty,
                  component != ".",
                  component != "..",
                  !component.contains("/"),
                  !component.contains("\0") else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("目录组件非法")
            }
            current = current.appendingPathComponent(component, isDirectory: true)
            try createOrVerifyDirectory(at: current, expectedUID: expectedUID)
        }
        return current
    }

    static func createOrVerifyDirectory(at url: URL, expectedUID: uid_t = getuid()) throws {
        let path = url.path
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("路径不是普通目录或存在符号链接（\(url.lastPathComponent)）")
            }
            guard st.st_uid == expectedUID else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("目录所有者与当前用户不匹配（\(url.lastPathComponent)）")
            }
            guard Darwin.chmod(path, mode_t(0o700)) == 0 else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法设置 0700 目录权限（\(url.lastPathComponent)）")
            }
        } else {
            guard errno == ENOENT else {
                let errText = String(cString: strerror(errno))
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法检查目录状态：\(errText)")
            }
            if Darwin.mkdir(path, mode_t(0o700)) != 0 && errno != EEXIST {
                let errText = String(cString: strerror(errno))
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法创建安全暂存目录：\(errText)")
            }
            guard Darwin.chmod(path, mode_t(0o700)) == 0 else {
                throw SFTPStagingSecurityError.insecureStagingDirectory("无法设置 0700 目录权限（\(url.lastPathComponent)）")
            }
        }

        var verified = stat()
        guard lstat(path, &verified) == 0,
              (verified.st_mode & S_IFMT) == S_IFDIR,
              verified.st_uid == expectedUID,
              (verified.st_mode & 0o777) == 0o700 else {
            throw SFTPStagingSecurityError.insecureStagingDirectory("安全暂存目录权限或属主复核未通过（\(url.lastPathComponent)）")
        }
    }

    @discardableResult
    static func verifyRegularFile(at url: URL, expectedUID: uid_t = getuid()) throws -> stat {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件不存在")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        return st
    }

    static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return hexString(of: digest)
    }

    static func hexString(of digest: SHA256.Digest) -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var hexBytes: [UInt8] = []
        hexBytes.reserveCapacity(64)
        for byte in digest {
            hexBytes.append(hexDigits[Int(byte >> 4)])
            hexBytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: hexBytes, as: UTF8.self)
    }
}

enum SFTPExternalEditFileInspector {
    static let streamChunkBytes = 256 * 1_024

    static func inspectFile(
        at path: String,
        maxBytes: UInt64,
        expectedUID: uid_t = getuid()
    ) throws -> (byteCount: UInt64, sha256Hex: String) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
            }
            if err == ENOENT {
                throw POSIXError(.ENOENT)
            }
            throw SFTPStagingSecurityError.insecureStagedFile("无法打开暂存文件：\(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("无法读取暂存文件状态")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        let statBytes = UInt64(max(0, st.st_size))
        if statBytes > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: streamChunkBytes, alignment: 16)
        defer { buffer.deallocate() }

        var hasher = SHA256()
        var totalBytes: UInt64 = 0
        while true {
            try Task.checkCancellation()
            var bytesRead = 0
            while true {
                bytesRead = Darwin.read(fd, buffer, streamChunkBytes)
                if bytesRead < 0 && errno == EINTR {
                    continue
                }
                break
            }
            if bytesRead < 0 {
                throw SFTPStagingSecurityError.insecureStagedFile("读取暂存文件失败：\(String(cString: strerror(errno)))")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += UInt64(bytesRead)
            if totalBytes > maxBytes {
                throw SFTPError.fileTooLargeForEditor(maxBytes)
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
        }

        let sha256Hex = SFTPSecureStaging.hexString(of: hasher.finalize())
        return (byteCount: totalBytes, sha256Hex: sha256Hex)
    }

    static func readVerifiedData(
        at path: String,
        maxBytes: UInt64,
        expectedUID: uid_t = getuid()
    ) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
            }
            if err == ENOENT {
                throw POSIXError(.ENOENT)
            }
            throw SFTPStagingSecurityError.insecureStagedFile("无法打开暂存文件：\(String(cString: strerror(err)))")
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw SFTPStagingSecurityError.insecureStagedFile("无法读取暂存文件状态")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存路径不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == expectedUID else {
            throw SFTPStagingSecurityError.insecureStagedFile("暂存文件所有者不匹配")
        }
        let statBytes = UInt64(max(0, st.st_size))
        if statBytes > maxBytes {
            throw SFTPError.fileTooLargeForEditor(maxBytes)
        }

        var result = Data()
        result.reserveCapacity(Int(min(statBytes, maxBytes)))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: streamChunkBytes, alignment: 16)
        defer { buffer.deallocate() }

        var totalBytes: UInt64 = 0
        while true {
            try Task.checkCancellation()
            var bytesRead = 0
            while true {
                bytesRead = Darwin.read(fd, buffer, streamChunkBytes)
                if bytesRead < 0 && errno == EINTR {
                    continue
                }
                break
            }
            if bytesRead < 0 {
                throw SFTPStagingSecurityError.insecureStagedFile("读取暂存文件失败：\(String(cString: strerror(errno)))")
            }
            if bytesRead == 0 {
                break
            }
            totalBytes += UInt64(bytesRead)
            if totalBytes > maxBytes {
                throw SFTPError.fileTooLargeForEditor(maxBytes)
            }
            result.append(buffer.assumingMemoryBound(to: UInt8.self), count: bytesRead)
        }

        return result
    }
}

// MARK: - Native macOS Quick Look Controller

final class SFTPQuickLookPreviewItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        self.previewItemURL = url
        self.previewItemTitle = title
        super.init()
    }
}

private final class QuickLookItemBox: @unchecked Sendable {
    private let lock = NSLock()
    private var item: SFTPQuickLookPreviewItem?

    func get() -> SFTPQuickLookPreviewItem? {
        lock.withLock { item }
    }

    func set(_ newValue: SFTPQuickLookPreviewItem?) {
        lock.withLock { item = newValue }
    }
}

@MainActor
final class SFTPQuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    nonisolated static let maxQuickLookBytes: UInt64 = 64 * 1_024 * 1_024
    nonisolated static let fileTooLargeMessage = "文件较大（超过 64 MB），请直接下载到本地后查看。"

    let sessionID: UUID
    let rootBaseDirectoryURL: URL

    private(set) var currentPreviewRemotePath: String?
    private(set) var currentPreviewURL: URL?
    private(set) var isPreparingPreview = false

    var onPanelKeyDown: ((UInt16) -> Bool)?

    private let itemBox = QuickLookItemBox()
    private var previewTask: Task<URL?, Never>?
    private var requestToken = UUID()

    init(
        sessionID: UUID,
        rootBaseDirectoryURL: URL = URL(fileURLWithPath: "/tmp/sm-ql-\(getuid())", isDirectory: true)
    ) {
        self.sessionID = sessionID
        self.rootBaseDirectoryURL = rootBaseDirectoryURL
        super.init()
    }

    var sessionStagingDirectoryURL: URL {
        rootBaseDirectoryURL.appendingPathComponent(sessionID.uuidString, isDirectory: true)
    }

    var isPanelVisible: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return false
        }
        return panel.isVisible
    }

    var isControllingVisiblePanel: Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return false
        }
        return panel.isVisible && (panel.dataSource as AnyObject?) === self
    }

    func shouldCloseOnToggle(for entry: SFTPDirectoryEntry) -> Bool {
        isControllingVisiblePanel && currentPreviewRemotePath == entry.path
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

    func stagePreviewFile(
        for entry: SFTPDirectoryEntry,
        displayTitle: String? = nil,
        downloader: @escaping @MainActor (SFTPDirectoryEntry, URL) async throws -> Void
    ) async throws -> URL {
        guard !entry.navigatesAsDirectory,
              entry.kind == .regularFile || (entry.kind == .symlink && !entry.targetIsDirectory) else {
            throw SFTPStagingSecurityError.unsupportedEntryKind
        }
        if let knownSize = entry.size, knownSize > Self.maxQuickLookBytes {
            throw SFTPStagingSecurityError.fileTooLargeForQuickLook(Self.maxQuickLookBytes)
        }
        let safeName = try SFTPPath.validateSingleName(entry.name)
        let slotName = UUID().uuidString.lowercased()
        let itemDirectory = try SFTPSecureStaging.ensureSecureDirectoryChain(
            root: rootBaseDirectoryURL,
            components: [sessionID.uuidString, slotName]
        )
        SSHOrphanSweeper.writeOwnerRecord(in: sessionStagingDirectoryURL)
        let stagedURL = itemDirectory.appendingPathComponent(safeName, isDirectory: false)

        do {
            try await downloader(entry, stagedURL)
            try Task.checkCancellation()
            let st = try SFTPSecureStaging.verifyRegularFile(at: stagedURL)
            let actualBytes = UInt64(max(0, st.st_size))
            if actualBytes > Self.maxQuickLookBytes {
                try? FileManager.default.removeItem(at: itemDirectory)
                throw SFTPStagingSecurityError.fileTooLargeForQuickLook(Self.maxQuickLookBytes)
            }
            _ = Darwin.chmod(stagedURL.path, mode_t(0o600))
        } catch {
            try? FileManager.default.removeItem(at: itemDirectory)
            throw error
        }

        pruneOlderPreviewSlots(keepingSlotNamed: slotName)
        let title = displayTitle ?? entry.name
        itemBox.set(SFTPQuickLookPreviewItem(url: stagedURL, title: title))
        currentPreviewURL = stagedURL
        currentPreviewRemotePath = entry.path
        return stagedURL
    }

    func beginPreviewRequest(
        for entry: SFTPDirectoryEntry,
        displayTitle: String? = nil,
        presentPanel: Bool,
        downloader: @escaping @MainActor (SFTPDirectoryEntry, URL) async throws -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async -> URL? {
        previewTask?.cancel()
        let token = UUID()
        requestToken = token
        isPreparingPreview = true
        defer {
            if requestToken == token {
                isPreparingPreview = false
                previewTask = nil
            }
        }

        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            do {
                let url = try await self.stagePreviewFile(
                    for: entry,
                    displayTitle: displayTitle,
                    downloader: downloader
                )
                guard !Task.isCancelled, self.requestToken == token else { return nil }
                if presentPanel {
                    self.presentOrReloadPanel(makeKeyAndOrderFront: !self.isPanelVisible)
                }
                return url
            } catch {
                guard !Task.isCancelled, self.requestToken == token else { return nil }
                if error is CancellationError { return nil }
                if case SFTPError.cancelled = error { return nil }
                onError(error)
                return nil
            }
        }
        previewTask = task
        return await task.value
    }

    func presentOrReloadPanel(makeKeyAndOrderFront: Bool = true) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if makeKeyAndOrderFront || !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func closePanel() {
        guard QLPreviewPanel.sharedPreviewPanelExists(),
              let panel = QLPreviewPanel.shared() else {
            return
        }
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func cleanup() {
        requestToken = UUID()
        previewTask?.cancel()
        previewTask = nil
        isPreparingPreview = false

        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(),
           (panel.dataSource as AnyObject?) === self {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            panel.dataSource = nil
            panel.delegate = nil
        }

        itemBox.set(nil)
        currentPreviewURL = nil
        currentPreviewRemotePath = nil
        try? FileManager.default.removeItem(at: sessionStagingDirectoryURL)
    }

    private func pruneOlderPreviewSlots(keepingSlotNamed activeSlot: String) {
        let sessionDir = sessionStagingDirectoryURL
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: sessionDir,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for child in children {
            let name = child.lastPathComponent
            guard name != activeSlot, name != SSHOrphanSweeper.ownerFileName else { continue }
            try? FileManager.default.removeItem(at: child)
        }
    }

    // MARK: - QLPreviewPanelDataSource & QLPreviewPanelDelegate

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        itemBox.get() == nil ? 0 : 1
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0 else { return nil }
        return itemBox.get()
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown, Thread.isMainThread else { return false }
        let keyCode = event.keyCode
        return MainActor.assumeIsolated {
            self.onPanelKeyDown?(keyCode) ?? false
        }
    }
}

// MARK: - External Local Editor with Automatic Re-Upload on Save

struct ExternalEditItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let remotePath: String
    let fileName: String
    let localURL: URL
    let permissions: UInt32?
    var syncedCount: Int = 0
    var isSyncing: Bool = false
    var lastSyncedAt: Date?
    var lastError: String?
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

    private(set) var activeItems: [ExternalEditItem] = [] {
        didSet {
            if oldValue != activeItems {
                onItemsChanged?(activeItems)
            }
        }
    }

    var onItemsChanged: (([ExternalEditItem]) -> Void)?
    var applicationOpener: @MainActor (URL, URL?) async throws -> Void

    private final class WatchContext {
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

    private var watches: [UUID: WatchContext] = [:]

    init(
        sessionID: UUID,
        rootBaseDirectoryURL: URL = URL(fileURLWithPath: "/tmp/sm-edit-\(getuid())", isDirectory: true),
        debounceInterval: TimeInterval = 0.25,
        applicationOpener: (@MainActor (URL, URL?) async throws -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.rootBaseDirectoryURL = rootBaseDirectoryURL
        self.debounceInterval = debounceInterval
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
        launchApplication: Bool = true,
        downloader: @escaping @MainActor (SFTPDirectoryEntry, URL) async throws -> Void,
        uploader: @escaping UploadHandler
    ) async throws -> ExternalEditItem {
        try await startStreamingExternalEdit(
            for: entry,
            applicationURL: applicationURL,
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

        // Replace any existing watcher for the same remote file cleanly.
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

        if launchApplication {
            do {
                try await applicationOpener(localURL, applicationURL)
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

    // MARK: - DispatchSource Dual Directory + File Watcher

    private func armDirectoryWatcher(for context: WatchContext) {
        context.directorySource?.cancel()
        context.directorySource = nil

        let dirFD = Darwin.open(context.watchDirectoryURL.path, O_EVTONLY)
        guard dirFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD,
            eventMask: [.write, .rename, .attrib, .extend],
            queue: .main
        )
        let watchID = context.id
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduleDebouncedSync(for: watchID)
            }
        }
        source.setCancelHandler {
            Darwin.close(dirFD)
        }
        context.directorySource = source
        source.resume()
    }

    private func armFileWatcher(for context: WatchContext) {
        context.fileSource?.cancel()
        context.fileSource = nil
        context.needsFileSourceRearm = false

        var st = stat()
        guard lstat(context.localURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            context.needsFileSourceRearm = true
            return
        }
        if (st.st_mode & 0o077) != 0 {
            _ = Darwin.chmod(context.localURL.path, mode_t(0o600))
        }
        context.trackedInode = st.st_ino

        let fileFD = Darwin.open(context.localURL.path, O_EVTONLY)
        guard fileFD >= 0 else {
            context.needsFileSourceRearm = true
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .extend, .attrib, .rename, .delete, .link, .revoke],
            queue: .main
        )
        let watchID = context.id
        source.setEventHandler { [weak self, weak source] in
            let flags = source?.data ?? []
            MainActor.assumeIsolated {
                guard let self, let ctx = self.watches[watchID], !ctx.isStopped else { return }
                if !flags.intersection([.rename, .delete, .link, .revoke]).isEmpty {
                    ctx.needsFileSourceRearm = true
                }
                self.scheduleDebouncedSync(for: watchID)
            }
        }
        source.setCancelHandler {
            Darwin.close(fileFD)
        }
        context.fileSource = source
        source.resume()
    }

    private func scheduleDebouncedSync(for watchID: UUID) {
        guard let context = watches[watchID], !context.isStopped else { return }
        context.debounceTask?.cancel()
        let delayNanoseconds = UInt64(max(0.02, debounceInterval) * 1_000_000_000)
        context.debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.evaluateAndSyncIfNeeded(watchID: watchID)
        }
    }

    private func evaluateAndSyncIfNeeded(watchID: UUID) async {
        guard let context = watches[watchID], !context.isStopped else { return }

        // If an atomic-save editor briefly unlinked the target before renaming the temp file into place,
        // wait once briefly; directorySource will also fire again when rename completes.
        var fileStat = stat()
        if lstat(context.localURL.path, &fileStat) != 0 {
            context.needsFileSourceRearm = true
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, watches[watchID] != nil, !context.isStopped else { return }
            guard lstat(context.localURL.path, &fileStat) == 0 else { return }
        }

        // Security check: refuse symlinks, non-regular files, or foreign-owned files.
        guard (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == getuid() else {
            updateItemState(id: watchID) {
                $0.lastError = "本地暂存文件安全校验未通过，已跳过回传。"
            }
            return
        }

        let currentSize = UInt64(max(0, fileStat.st_size))
        guard currentSize <= Self.maxExternalEditBytes else {
            updateItemState(id: watchID) {
                $0.lastError = Self.fileTooLargeMessage
            }
            return
        }

        // Re-arm file descriptor watcher whenever the inode changed (atomic temp-file + rename save!)
        // or if the previous descriptor observed delete/rename/revoke.
        if fileStat.st_ino != context.trackedInode || context.needsFileSourceRearm || context.fileSource == nil {
            armFileWatcher(for: context)
        }

        if context.isUploading {
            context.pendingRecheckAfterUpload = true
            return
        }

        let localPath = context.localURL.path
        let maxBytes = Self.maxExternalEditBytes
        let inspection: (byteCount: UInt64, sha256Hex: String)
        do {
            inspection = try await Task.detached(priority: .utility) {
                try SFTPExternalEditFileInspector.inspectFile(at: localPath, maxBytes: maxBytes)
            }.value
        } catch SFTPError.fileTooLargeForEditor {
            guard watches[watchID] === context, !context.isStopped else { return }
            updateItemState(id: watchID) {
                $0.lastError = Self.fileTooLargeMessage
            }
            return
        } catch SFTPStagingSecurityError.insecureStagedFile {
            guard watches[watchID] === context, !context.isStopped else { return }
            updateItemState(id: watchID) {
                $0.lastError = "本地暂存文件安全校验未通过，已跳过回传。"
            }
            return
        } catch {
            return
        }

        guard watches[watchID] === context, !context.isStopped else { return }
        guard inspection.sha256Hex != context.lastSyncedHash else {
            // File was merely opened, touched, or saved with identical bytes — never spuriously upload.
            return
        }

        if context.isUploading {
            context.pendingRecheckAfterUpload = true
            return
        }

        let candidateHash = inspection.sha256Hex
        context.isUploading = true
        updateItemState(id: watchID) {
            $0.isSyncing = true
            $0.lastError = nil
        }

        do {
            try await context.fileUploader(context.entry, context.localURL, inspection.byteCount)
            guard watches[watchID] != nil, !context.isStopped else { return }
            context.lastSyncedHash = candidateHash
            context.isUploading = false
            let now = Date()
            updateItemState(id: watchID) {
                $0.isSyncing = false
                $0.syncedCount += 1
                $0.lastSyncedAt = now
                $0.lastError = nil
            }
        } catch {
            guard watches[watchID] != nil, !context.isStopped else { return }
            context.isUploading = false
            if !(error is CancellationError) {
                let message = SSHOutputSanitizer.clean(error.localizedDescription)
                updateItemState(id: watchID) {
                    $0.isSyncing = false
                    $0.lastError = message
                }
            } else {
                updateItemState(id: watchID) {
                    $0.isSyncing = false
                }
            }
        }

        if context.pendingRecheckAfterUpload, !context.isStopped {
            context.pendingRecheckAfterUpload = false
            await evaluateAndSyncIfNeeded(watchID: watchID)
        }
    }

    private func updateItemState(id: UUID, mutate: (inout ExternalEditItem) -> Void) {
        guard let idx = activeItems.firstIndex(where: { $0.id == id }) else { return }
        var updated = activeItems[idx]
        mutate(&updated)
        activeItems[idx] = updated
    }

    private func teardownContext(_ context: WatchContext, removeDirectory: Bool) {
        context.isStopped = true
        context.debounceTask?.cancel()
        context.debounceTask = nil
        context.fileSource?.cancel()
        context.fileSource = nil
        context.directorySource?.cancel()
        context.directorySource = nil
        if removeDirectory {
            try? FileManager.default.removeItem(at: context.watchDirectoryURL)
        }
    }
}
