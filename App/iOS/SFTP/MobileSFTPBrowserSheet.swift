import QuickLook
import SSHMonCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS SFTP File Browser & Transfer Sheet:
/// - Connects over `SMMobile_OpenSFTPFD` (`MobileSFTPFDClient`) across Direct, Jump, and Mesh routes
/// - Bounded 2-way concurrent background transfer queue (`MobileSFTPTransferQueue`) never blocking upload
/// - Inline read-only syntax preview (<= 256 KiB in-memory), QuickLook preview, upload, and export
struct MobileSFTPBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let transport: MobileChannelTransport
    let sshConfig: MobileBridgeSSHConfig
    let peerNodeID: String?
    var initialPath: String?
    var isEmbedded: Bool = false

    @State var client: MobileSFTPFDClient?
    @State var currentPath: String = "/"
    @State var entries: [SFTPDirectoryEntry] = []
    @State var isLoading: Bool = true
    @State var errorMessage: String = ""
    @State private var searchQuery: String = ""
    @State private var showHiddenFiles: Bool = false

    // 2-way concurrent background transfer queue
    @State var transferQueue = MobileSFTPTransferQueue(maxConcurrent: 2)
    @State var completedDownloads: [UUID: (url: URL, forQuickLook: Bool)] = [:]
    @State var sessionLifetime = MobileSFTPSessionLifetime()
    @State var sessionPreviewDir: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("SSHMonSFTPPreview-\(UUID().uuidString)", isDirectory: true)

    // Inline Preview, QuickLook, Share & File Importer
    @State var inlinePreviewEntry: SFTPDirectoryEntry?
    @State var quickLookURL: URL?
    @State var sharingFileURL: IdentifiableSFTPFileURL?
    @State var isImportingFiles: Bool = false

    // Dialogs
    @State private var showingNewFolderAlert: Bool = false
    @State private var newFolderName: String = ""
    @State private var renamingEntry: SFTPDirectoryEntry?
    @State private var renameDraft: String = ""
    @State private var deletingEntry: SFTPDirectoryEntry?
    @State var meshDemandToken: UUID?

    private var hasPresentedModal: Bool {
        quickLookURL != nil || sharingFileURL != nil || inlinePreviewEntry != nil || isImportingFiles
    }

    private var filteredEntries: [SFTPDirectoryEntry] {
        entries.filter { entry in
            if !showHiddenFiles && entry.isHidden { return false }
            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            return q.isEmpty || entry.name.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                breadcrumbBar

                if !transferQueue.items.isEmpty {
                    MobileSFTPTransferBannerView(
                        queue: transferQueue,
                        onOpenCompletedDownload: { openCompletedDownload(id: $0) },
                        hasLocalDownload: { completedDownloads[$0] != nil },
                        onClearCompleted: { pruneCompletedDownloadURLs() }
                    )
                }

                if !errorMessage.isEmpty {
                    errorBanner
                }

                directoryContent
            }
            .searchable(text: $searchQuery, prompt: "筛选当前目录文件")
            .navigationTitle("SFTP · \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("关闭") { teardownSession(); dismiss() }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        isImportingFiles = true
                    } label: {
                        Image(systemName: "square.and.arrow.up.on.square")
                    }
                    .disabled(client == nil)
                    .accessibilityLabel("从系统文件上传")

                    Menu {
                        Button { newFolderName = ""; showingNewFolderAlert = true } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button { showHiddenFiles.toggle() } label: {
                            Label(showHiddenFiles ? "隐藏点文件 (.*)" : "显示隐藏文件 (.*)", systemImage: "eye")
                        }
                        Button { Task { await reloadDirectory() } } label: {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .fileImporter(
                isPresented: $isImportingFiles,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result, !urls.isEmpty {
                    uploadPickedFiles(urls)
                }
            }
            .sheet(item: $inlinePreviewEntry) { entry in
                MobileSFTPInlinePreviewSheet(
                    entry: entry,
                    fetchPrefix: makePreviewFetcher(for: entry),
                    onDownloadForQuickLook: { downloadEntry(entry, forQuickLook: true) },
                    onDownloadForShare: { downloadEntry(entry, forQuickLook: false) }
                )
            }
            .quickLookPreview($quickLookURL)
            .sheet(item: $sharingFileURL) { item in
                ActivityShareSheet(items: [item.url])
            }
            .alert("新建远端文件夹", isPresented: $showingNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") { Task { await createFolderNamed(newFolderName) } }
            }
            .alert(
                "重命名",
                isPresented: Binding(get: { renamingEntry != nil }, set: { if !$0 { renamingEntry = nil } }),
                presenting: renamingEntry
            ) { target in
                TextField("新名称", text: $renameDraft)
                Button("取消", role: .cancel) { renamingEntry = nil }
                Button("保存") {
                    Task { await renameEntry(target, to: renameDraft) }
                    renamingEntry = nil
                }
            }
            .confirmationDialog(
                "确认删除远端文件？",
                isPresented: Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
                presenting: deletingEntry
            ) { target in
                Button("永久删除 \(target.name)", role: .destructive) {
                    Task { await deleteEntry(target) }
                    deletingEntry = nil
                }
                Button("取消", role: .cancel) { deletingEntry = nil }
            }
            .task {
                if transport.requiresPeerNode {
                    meshDemandToken = MobileLifecycleCoordinator.shared.acquireMeshDemand()
                }
                await connectAndOpenInitialDirectory()
            }
            .onDisappear {
                guard !hasPresentedModal else { return }
                teardownSession()
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var directoryContent: some View {
        if isLoading && entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在建立加密 SFTP 通道…")
                    .font(MobileType.footnoteMedium)
                    .foregroundStyle(MobilePalette.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredEntries.isEmpty {
            ContentUnavailableView {
                Label(searchQuery.isEmpty ? "当前目录为空" : "无匹配文件", systemImage: "folder")
            } description: {
                Text(currentPath)
            }
        } else {
            List {
                if currentPath != "/" {
                    Button {
                        Task { await navigate(to: SFTPPath.parent(of: currentPath)) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.turn.left.up")
                                .foregroundStyle(MobilePalette.accentText)
                                .frame(width: 24)
                            Text(".. (返回上级目录)")
                                .font(MobileType.subheadlineStrong)
                                .foregroundStyle(MobilePalette.text)
                        }
                    }
                }
                ForEach(filteredEntries) { entry in
                    entryRow(entry)
                }
            }
            .listStyle(.plain)
            .refreshable { await reloadDirectory() }
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                let crumbs = SFTPPath.breadcrumbs(for: currentPath)
                ForEach(Array(crumbs.enumerated()), id: \.element.path) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MobilePalette.muted)
                    }
                    Button {
                        Task { await navigate(to: crumb.path) }
                    } label: {
                        Text(crumb.title)
                            .font(idx == crumbs.count - 1 ? MobileType.monoCaptionStrong : MobileType.monoCaption)
                            .foregroundStyle(idx == crumbs.count - 1 ? MobilePalette.text : MobilePalette.accentText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }

    private var errorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(MobilePalette.coral)
            Text(errorMessage).font(MobileType.caption).foregroundStyle(MobilePalette.text).lineLimit(2)
            Spacer()
            Button("重试") { Task { await connectAndOpenInitialDirectory() } }
                .font(MobileType.captionStrong).foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(MobilePalette.coral.opacity(0.12))
    }

    private func entryRow(_ entry: SFTPDirectoryEntry) -> some View {
        Button {
            if entry.navigatesAsDirectory {
                Task { await navigate(to: entry.path) }
            } else if MobileSFTPSyntaxHighlighter.supportsInlinePreview(fileName: entry.name) {
                inlinePreviewEntry = entry
            } else {
                downloadEntry(entry, forQuickLook: true)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: iconForEntry(entry))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(entry.navigatesAsDirectory ? MobilePalette.accentText : MobilePalette.secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(entry.permissionText)
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.muted)
                        if let size = entry.size, !entry.navigatesAsDirectory {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(min(size, UInt64(Int64.max))), countStyle: .file))
                                .font(MobileType.monoMicro)
                                .foregroundStyle(MobilePalette.secondary)
                        }
                    }
                }
                Spacer()
                if entry.navigatesAsDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            if !entry.navigatesAsDirectory {
                Button { inlinePreviewEntry = entry } label: { Label("快速预览", systemImage: "doc.text.magnifyingglass") }
                Button { downloadEntry(entry, forQuickLook: true) } label: { Label("QuickLook 预览", systemImage: "eye") }
                Button { downloadEntry(entry, forQuickLook: false) } label: { Label("下载并分享 / 存入文件", systemImage: "square.and.arrow.down") }
            }
            Button {
                UIPasteboard.general.string = entry.path
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } label: { Label("复制完整路径", systemImage: "doc.on.doc") }
            Button {
                renameDraft = entry.name
                renamingEntry = entry
            } label: { Label("重命名", systemImage: "pencil") }
            Divider()
            Button(role: .destructive) { deletingEntry = entry } label: { Label("删除", systemImage: "trash") }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { deletingEntry = entry } label: { Label("删除", systemImage: "trash") }
            if !entry.navigatesAsDirectory {
                Button { downloadEntry(entry, forQuickLook: false) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .tint(MobilePalette.accentText)
            }
        }
    }

    private func iconForEntry(_ entry: SFTPDirectoryEntry) -> String {
        if entry.navigatesAsDirectory { return entry.kind == .symlink ? "folder.fill.badge.person.crop" : "folder.fill" }
        switch (entry.name as NSString).pathExtension.lowercased() {
        case "log", "txt", "md", "json", "yaml", "yml", "toml", "conf", "ini": return "doc.text"
        case "swift", "go", "py", "js", "ts", "rs", "sh", "c", "cpp": return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "webp", "gif", "svg": return "photo"
        case "gz", "tar", "zip", "xz", "zst": return "archivebox"
        default: return "doc"
        }
    }
}

struct IdentifiableSFTPFileURL: Identifiable {
    let id = UUID()
    let url: URL
}
