import AppKit
import Darwin
import Foundation
import Quartz
import QuickLookUI
import SSHMonCore
import SSHMonSSHMac

@MainActor
final class SFTPQuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    nonisolated static let maxQuickLookBytes: UInt64 = 64 * 1_024 * 1_024
    nonisolated static let fileTooLargeMessage = "文件较大（超过 64 MB），请直接下载到本地后查看。"

    let sessionID: UUID
    let rootBaseDirectoryURL: URL

    private(set) var currentPreviewRemotePath: String?
    private(set) var currentPreviewURL: URL?
    private final class QuickLookItemBox: @unchecked Sendable {
        private let lock = NSLock()
        private var item: SFTPQuickLookPreviewItem?

        func get() -> SFTPQuickLookPreviewItem? { lock.withLock { item } }
        func set(_ newValue: SFTPQuickLookPreviewItem?) { lock.withLock { item = newValue } }
    }

    private(set) var isPreparingPreview = false {
        didSet {
            if oldValue != isPreparingPreview {
                onPreparingPreviewChanged?(isPreparingPreview)
            }
        }
    }

    var onPanelKeyDown: ((UInt16) -> Bool)?
    var onPreparingPreviewChanged: ((Bool) -> Void)?

    private let itemBox = QuickLookItemBox()
    private var previewTask: Task<URL?, Never>?
    private var requestToken = UUID()

    /// Default user-private Quick Look staging root inside `FileManager.default.temporaryDirectory`
    /// (sandbox container `Data/tmp` on MAS; per-user `/var/folders/.../T` on Direct — never shared `/tmp`).
    nonisolated static func defaultRootBaseDirectoryURL(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        uid: uid_t = getuid()
    ) -> URL {
        temporaryDirectory.appendingPathComponent("airtty-ql-\(uid)", isDirectory: true)
    }

    init(
        sessionID: UUID,
        rootBaseDirectoryURL: URL = SFTPQuickLookController.defaultRootBaseDirectoryURL()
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
