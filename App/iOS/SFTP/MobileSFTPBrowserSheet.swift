import QuickLook
import SSHMonCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS SFTP File Browser & Transfer Sheet:
/// - Connects over `SMMobile_OpenSFTPFD` (`MobileSFTPFDClient`) across Direct, Jump, and Mesh routes
/// - Breadcrumb navigation, search, hidden files toggle, mkdir, rename, delete
/// - QuickLook preview (`QLPreviewController`), iOS Files upload (`fileImporter`), and download/share
struct MobileSFTPBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let transport: MobileChannelTransport
    let sshConfig: MobileBridgeSSHConfig
    let peerNodeID: String?
    var initialPath: String?

    @State var client: MobileSFTPFDClient?
    @State var currentPath: String = "/"
    @State var entries: [SFTPDirectoryEntry] = []
    @State var isLoading: Bool = true
    @State var errorMessage: String = ""
    @State private var searchQuery: String = ""
    @State private var showHiddenFiles: Bool = false

    // Transfer progress state
    @State var activeTransferLabel: String?
    @State var transferFraction: Double = 0
    @State var transferTask: Task<Void, Never>?

    // QuickLook & Share & File Importer
    @State var quickLookURL: URL?
    @State var sharingFileURL: IdentifiableSFTPFileURL?
    @State private var isImportingFiles: Bool = false

    // Dialogs
    @State private var showingNewFolderAlert: Bool = false
    @State private var newFolderName: String = ""
    @State private var renamingEntry: SFTPDirectoryEntry?
    @State private var renameDraft: String = ""
    @State private var deletingEntry: SFTPDirectoryEntry?

    @State private var meshDemandToken: UUID?

    private var filteredEntries: [SFTPDirectoryEntry] {
        entries.filter { entry in
            if !showHiddenFiles && entry.isHidden { return false }
            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return entry.name.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                breadcrumbBar

                if let transferLabel = activeTransferLabel {
                    transferBanner(label: transferLabel)
                }

                if !errorMessage.isEmpty {
                    errorBanner
                }

                Group {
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
                        .refreshable {
                            await reloadDirectory()
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "筛选当前目录文件")
            .navigationTitle("SFTP · \(title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        isImportingFiles = true
                    } label: {
                        Image(systemName: "square.and.arrow.up.on.square")
                    }
                    .disabled(client == nil || activeTransferLabel != nil)
                    .accessibilityLabel("从系统文件上传")

                    Menu {
                        Button {
                            newFolderName = ""
                            showingNewFolderAlert = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button {
                            showHiddenFiles.toggle()
                        } label: {
                            Label(showHiddenFiles ? "隐藏点文件 (.*)" : "显示隐藏文件 (.*)", systemImage: "eye")
                        }
                        Button {
                            Task { await reloadDirectory() }
                        } label: {
                            Label("刷新目录", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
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
            .quickLookPreview($quickLookURL)
            .sheet(item: $sharingFileURL) { item in
                ActivityShareSheet(items: [item.url])
            }
            .alert("新建远端文件夹", isPresented: $showingNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    Task { await createFolderNamed(newFolderName) }
                }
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
                transferTask?.cancel()
                let activeClient = client
                client = nil
                if let activeClient {
                    Task { await activeClient.close() }
                }
                if let token = meshDemandToken {
                    MobileLifecycleCoordinator.shared.releaseMeshDemand(token)
                    meshDemandToken = nil
                }
            }
        }
    }

    // MARK: - Subviews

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

    private func transferBanner(label: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                ProgressView()
                    .scaleEffect(0.78)
                Text(label)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(1)
                Spacer()
                Text("\(Int((transferFraction * 100).rounded()))%")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
                Button("取消") {
                    transferTask?.cancel()
                }
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.coral)
            }
            ProgressView(value: transferFraction)
                .tint(MobilePalette.pulse)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(MobilePalette.surface)
    }

    private var errorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(MobilePalette.coral)
            Text(errorMessage)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(2)
            Spacer()
            Button("重试") {
                Task { await connectAndOpenInitialDirectory() }
            }
            .font(MobileType.captionStrong)
            .foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(MobilePalette.coral.opacity(0.12))
    }

    private func entryRow(_ entry: SFTPDirectoryEntry) -> some View {
        Button {
            if entry.navigatesAsDirectory {
                Task { await navigate(to: entry.path) }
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
                            Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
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
                Button {
                    downloadEntry(entry, forQuickLook: true)
                } label: {
                    Label("QuickLook 预览", systemImage: "eye")
                }
                Button {
                    downloadEntry(entry, forQuickLook: false)
                } label: {
                    Label("下载并分享 / 存入文件", systemImage: "square.and.arrow.down")
                }
            }
            Button {
                UIPasteboard.general.string = entry.path
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } label: {
                Label("复制完整路径", systemImage: "doc.on.doc")
            }
            Button {
                renameDraft = entry.name
                renamingEntry = entry
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                deletingEntry = entry
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deletingEntry = entry
            } label: {
                Label("删除", systemImage: "trash")
            }
            if !entry.navigatesAsDirectory {
                Button {
                    downloadEntry(entry, forQuickLook: false)
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .tint(MobilePalette.accentText)
            }
        }
    }

    private func iconForEntry(_ entry: SFTPDirectoryEntry) -> String {
        if entry.navigatesAsDirectory { return entry.kind == .symlink ? "folder.fill.badge.person.crop" : "folder.fill" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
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
