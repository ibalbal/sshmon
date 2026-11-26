import AppKit
import SwiftUI
import SSHMonCore

extension SSHSFTPPane {
    // MARK: - Inline Strips (Search, New Folder, Rename, Chmod, Conflict, Delete)

    var searchStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
            TextField("过滤当前目录名称…", text: $session.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused($focusedField, equals: .search)
                .onExitCommand {
                    if session.searchQuery.isEmpty { showSearch = false }
                    else { session.searchQuery = "" }
                }
            if !session.searchQuery.isEmpty {
                Button { session.searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(MonitorColor.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(MonitorColor.line.opacity(0.3))
    }

    var newFolderStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.mint)
            TextField("新建文件夹名称", text: $newFolderName)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused($focusedField, equals: .newFolder)
                .onSubmit { submitCreateFolder() }
                .onExitCommand { creatingFolder = false }
            Button("创建") { submitCreateFolder() }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.mini)
            Button("取消") { creatingFolder = false }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(MonitorColor.line.opacity(0.35))
    }

    func renameStrip(for entry: SFTPDirectoryEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.blue)
            TextField("新名称", text: $renameDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused($focusedField, equals: .rename)
                .onSubmit { submitRename(entry) }
                .onExitCommand { renamingEntry = nil }
            Button("保存") { submitRename(entry) }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.blue)
                .controlSize(.mini)
            Button("取消") { renamingEntry = nil }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(MonitorColor.line.opacity(0.35))
    }

    func chmodStrip(for entry: SFTPDirectoryEntry) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "lock.shield")
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.mint)
            TextField("755", text: $chmodDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .frame(width: 42)
                .focused($focusedField, equals: .chmod)
                .onSubmit { submitChmod(entry) }
                .onExitCommand { chmodEntry = nil }
            ForEach(["644", "755", "600", "700"], id: \.self) { preset in
                Button(preset) {
                    chmodDraft = preset
                }
                .buttonStyle(.plain)
                .font(.system(size: 9, weight: chmodDraft == preset ? .semibold : .regular, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    (chmodDraft == preset ? MonitorColor.mint.opacity(0.22) : MonitorColor.line.opacity(0.6)),
                    in: RoundedRectangle(cornerRadius: 4)
                )
            }
            Spacer(minLength: 2)
            Button("应用") { submitChmod(entry) }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.mini)
            Button("取消") { chmodEntry = nil }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(MonitorColor.line.opacity(0.35))
    }

    func uploadConflictStrip(_ conflict: SSHSFTPSession.PendingUploadConflict) -> some View {
        let first = conflict.conflictingNames.first ?? ""
        let summary = conflict.conflictingNames.count == 1
            ? "已存在「\(first)」"
            : "已存在「\(first)」等 \(conflict.conflictingNames.count) 项"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.copper)
                Text("同名冲突：\(summary)")
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
            }
            HStack(spacing: 5) {
                Button("覆盖") {
                    session.resolveUploadConflict(.overwrite)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.copper)
                .controlSize(.mini)

                Button("保留两者") {
                    session.resolveUploadConflict(.keepBoth)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if conflict.urls.count > conflict.conflictingNames.count {
                    Button("跳过同名") {
                        session.resolveUploadConflict(.skipExisting)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Spacer(minLength: 2)
                Button("取消") {
                    session.dismissUploadConflict()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(MonitorColor.copper.opacity(0.11))
    }

    var deleteConfirmStrip: some View {
        let count = pendingDeleteEntries.count
        let label = count == 1 ? "确认删除「\(pendingDeleteEntries[0].name)」？" : "确认删除选中的 \(count) 项？"
        return HStack(spacing: 6) {
            Image(systemName: "trash.fill")
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.copper)
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 2)
            Button("删除") {
                let targets = pendingDeleteEntries
                pendingDeleteEntries = []
                Task { _ = await session.deleteEntries(targets) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.mini)
            Button("取消") { pendingDeleteEntries = [] }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color.red.opacity(0.10))
    }

    var errorBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.copper)
            Text(session.errorMessage)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.copper)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                session.errorMessage = ""
            } label: {
                Image(systemName: "xmark").font(.system(size: 8.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(MonitorColor.copper.opacity(0.10))
    }

    var externalEditsStrip: some View {
        let items = session.activeExternalEdits
        let isAnySyncing = items.contains(where: \.isSyncing)
        let totalSynced = items.reduce(0) { $0 + $1.syncedCount }
        return HStack(spacing: 6) {
            if isAnySyncing {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.mint)
            }

            if items.count == 1, let single = items.first {
                Text("外部编辑：\(cleanLabel(single.fileName)) · " + (single.syncedCount > 0 ? "已回传 \(single.syncedCount) 次" : "保存自动回传"))
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("停止") {
                    session.stopExternalEdit(single.id)
                }
                .buttonStyle(.plain)
                .font(.system(size: 9.5))
                .foregroundStyle(MonitorColor.secondary)
                .help("停止监听该本地编辑文件的保存回传")
            } else {
                Text("外部编辑监听 (\(items.count)) · 已回传 \(totalSynced) 次")
                    .font(.system(size: 9.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Menu("管理") {
                    ForEach(items) { item in
                        Button("停止「\(item.fileName)」(已回传 \(item.syncedCount) 次)") {
                            session.stopExternalEdit(item.id)
                        }
                    }
                    Divider()
                    Button("全部停止监听") {
                        session.stopAllExternalEdits()
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 9.5))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 25)
        .background(MonitorColor.mint.opacity(0.09))
    }

    // MARK: - In-Pane Quick Text Viewer / Editor

    @ViewBuilder
    var textEditorOverlay: some View {
        if let doc = session.editingDocument {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.mint)
                    Text(cleanLabel(doc.entry.name))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if doc.isModified {
                        Text("已修改")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(MonitorColor.copper)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(MonitorColor.copper.opacity(0.15), in: Capsule())
                    }
                    Spacer(minLength: 4)
                    Button {
                        Task { _ = await session.saveEditingDocument() }
                    } label: {
                        HStack(spacing: 3) {
                            if doc.isSaving {
                                ProgressView().controlSize(.mini)
                            }
                            Text("保存")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MonitorColor.mint)
                    .controlSize(.mini)
                    .disabled(!doc.isModified || doc.isSaving)
                    .keyboardShortcut("s", modifiers: [.command])

                    Button("关闭") {
                        requestCloseTextEditor()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(MonitorColor.line.opacity(0.4))
                .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }

                if confirmingDiscardEditor && doc.isModified {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(MonitorColor.copper)
                        Text("文件有未保存的修改")
                            .font(.system(size: 10, weight: .medium))
                        Spacer(minLength: 2)
                        Button("保存并关闭") {
                            Task {
                                if await session.saveEditingDocument() {
                                    confirmingDiscardEditor = false
                                    session.closeTextEditor()
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MonitorColor.mint)
                        .controlSize(.mini)

                        Button("放弃修改") {
                            confirmingDiscardEditor = false
                            session.closeTextEditor()
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.mini)

                        Button("继续编辑") {
                            confirmingDiscardEditor = false
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(MonitorColor.copper.opacity(0.12))
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
                }

                TextEditor(text: Binding(
                    get: { session.editingDocument?.draftText ?? "" },
                    set: { next in session.editingDocument?.draftText = next }
                ))
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(MonitorColor.background)
            }
            .background(MonitorColor.background)
            .transition(.opacity)
        }
    }

    // MARK: - Main Content & File List

    @ViewBuilder
    var mainContent: some View {
        switch session.status {
        case .unsupported:
            VStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.xmark")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(MonitorColor.secondary)
                Text("当前节点暂不支持 SFTP")
                    .font(.system(size: 12, weight: .medium))
                if !session.errorMessage.isEmpty {
                    Text(session.errorMessage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .connecting:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在连接 \(cleanLabel(session.server.displayName)) SFTP…")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed:
            VStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(MonitorColor.copper)
                Text("SFTP 连接未能建立")
                    .font(.system(size: 12, weight: .medium))
                if !session.errorMessage.isEmpty {
                    Text(session.errorMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.horizontal, 16)
                }
                Button("重新连接") { session.start() }
                    .buttonStyle(.bordered)
                    .tint(MonitorColor.mint)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .idle:
            VStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(MonitorColor.secondary)
                Text("浏览 " + cleanLabel(session.server.displayName) + " 文件")
                    .font(.system(size: 12, weight: .medium))
                Button(session.isPeerDirect ? "连接直连 SFTP" : "连接 SFTP") { session.start() }
                    .buttonStyle(.bordered)
                    .tint(MonitorColor.mint)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .preview, .connected:
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 2) {
                    if session.canGoUp && session.searchQuery.isEmpty {
                        parentDirectoryRow
                    }
                    ForEach(entries) { entry in
                        SFTPEntryRow(
                            entry: entry,
                            isSelected: session.selectedPaths.contains(entry.path),
                            isExternallyEdited: session.activeExternalEdits.contains(where: { $0.remotePath == entry.path }),
                            onSelect: {
                                listFocused = true
                                toggleSelection(for: entry)
                            },
                            onActivate: { activateEntry(entry) },
                            onQuickLook: { session.toggleQuickLook(for: entry) },
                            onQuickEdit: { session.openTextEditor(for: entry) },
                            onDownload: {
                                session.promptAndDownload(entries: [entry], in: NSApp.keyWindow)
                            },
                            onDropIntoFolder: { urls in
                                session.requestUploadURLs(urls, destinationDirectory: entry.path)
                            },
                            makeDragOutProvider: {
                                makeFilePromiseProvider(for: entry)
                            }
                        )
                        .contextMenu { entryContextMenu(for: entry) }
                    }
                    if entries.isEmpty && !session.isLoadingDirectory {
                        VStack(spacing: 8) {
                            Image(systemName: session.searchQuery.isEmpty ? "folder" : "magnifyingglass")
                                .font(.system(size: 20, weight: .light))
                            Text(session.searchQuery.isEmpty ? "当前文件夹为空（支持直接拖入文件上传）" : "没有匹配的文件")
                                .font(.system(size: 10.5))
                        }
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
            .contextMenu { directoryBackgroundMenu }
        }
    }

    var parentDirectoryRow: some View {
        Button {
            session.goUp()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "arrow.turn.left.up")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 16)
                Text("..")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                Text("上级目录")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary.opacity(0.75))
                Spacer()
            }
            .padding(.horizontal, 7)
            .frame(height: 25)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var dropOverlay: some View {
        ZStack {
            MonitorColor.background.opacity(0.84)
            VStack(spacing: 8) {
                Image(systemName: "arrow.up.doc.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(MonitorColor.mint)
                Text("松开鼠标上传至此目录")
                    .font(.system(size: 12, weight: .semibold))
                Text(session.currentPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 14)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MonitorColor.mint, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .padding(6)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Context Menus

    @ViewBuilder
    func entryContextMenu(for entry: SFTPDirectoryEntry) -> some View {
        if entry.navigatesAsDirectory {
            Button("打开目录") { session.navigate(to: entry.path) }
        } else {
            Button("快速预览 (空格)") {
                session.toggleQuickLook(for: entry)
            }
            if (entry.size ?? 0) <= SSHSFTPClient.maxEditableTextBytes {
                Button("快速查看 / 编辑文本…") {
                    session.openTextEditor(for: entry)
                }
            }
            if (entry.size ?? 0) <= SFTPExternalEditManager.maxExternalEditBytes {
                Divider()
                Button("用本机默认应用编辑（保存自动回传）") {
                    Task { _ = await session.openInExternalEditor(entry) }
                }
                Button("选择本机应用打开编辑…") {
                    session.promptOpenWithApplicationAndEdit(entry, in: NSApp.keyWindow)
                }
                if let watched = session.activeExternalEdits.first(where: { $0.remotePath == entry.path }) {
                    Button("停止自动回传监听" + (watched.syncedCount > 0 ? "（已回传 \(watched.syncedCount) 次）" : "")) {
                        session.stopExternalEdit(watched.id)
                    }
                }
                Divider()
            }
        }
        Button(entry.navigatesAsDirectory ? "下载文件夹…" : "下载文件…") {
            let targets = session.selectedPaths.contains(entry.path) && selectedEntries.count > 1
                ? selectedEntries
                : [entry]
            session.promptAndDownload(entries: targets, in: NSApp.keyWindow)
        }
        Divider()
        Button("重命名…") {
            renameDraft = entry.name
            renamingEntry = entry
            chmodEntry = nil
            focusedField = .rename
        }
        Button("修改权限 (chmod · \(entry.octalPermissions))…") {
            chmodDraft = entry.octalPermissions
            chmodEntry = entry
            renamingEntry = nil
            focusedField = .chmod
        }
        Button("复制远端路径") {
            copyString(entry.path)
        }
        if terminalOpen {
            Button("将路径插入终端") {
                sendPathToTerminal(entry.path)
            }
        }
        Divider()
        Button("删除…", role: .destructive) {
            let targets = session.selectedPaths.contains(entry.path) && selectedEntries.count > 1
                ? selectedEntries
                : [entry]
            pendingDeleteEntries = targets
        }
    }

    @ViewBuilder
    var directoryBackgroundMenu: some View {
        Button("上传文件或文件夹…") { session.promptUploadPicker(in: NSApp.keyWindow) }
        Button("新建文件夹…") { beginCreateFolder() }
        Button("一键跟随终端当前路径") { session.followTerminalPath() }
        Divider()
        Button("刷新当前目录") { session.refresh() }
        Button("复制当前目录路径") { copyString(session.currentPath) }
    }

    // MARK: - Transfer Queue Drawer

    var transferDrawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    transfersExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: transfersExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .bold))
                        Text("传输任务 (\(session.transfers.count))")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if session.transfers.contains(where: { !$0.isActive }) {
                    Button("清除已完成") {
                        session.clearFinishedTransfers()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 9.5))
                    .foregroundStyle(MonitorColor.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(MonitorColor.line.opacity(0.28))

            if transfersExpanded {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 4) {
                        ForEach(session.transfers.prefix(12)) { item in
                            SFTPTransferRow(
                                item: item,
                                onCancel: { session.cancelTransfer(item.id) },
                                onReveal: { url in session.revealInFinder(url) }
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: min(116, CGFloat(session.transfers.prefix(12).count) * 34 + 8))
            }
        }
    }

    // MARK: - Footer Status Bar (24 pt)

    var footerBar: some View {
        HStack(spacing: 6) {
            if session.isLoadingDirectory || session.isLoadingDocument {
                ProgressView().controlSize(.mini)
            }
            Text("\(entries.count) 项" + (session.selectedPaths.isEmpty ? "" : " · 已选 \(session.selectedPaths.count)"))
                .monospacedDigit()
            Spacer(minLength: 4)
            Text(session.statusMessage.isEmpty ? session.statusText : session.statusMessage)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.statusMessage.isEmpty ? session.statusText : session.statusMessage)
        }
        .font(.system(size: 9.5))
        .foregroundStyle(MonitorColor.secondary)
        .padding(.horizontal, 10)
        .frame(height: 24)
    }

    // MARK: - Keyboard Navigation & Helpers

    func requestCloseTextEditor() {
        if session.editingDocument?.isModified == true {
            confirmingDiscardEditor = true
        } else {
            confirmingDiscardEditor = false
            session.closeTextEditor()
        }
    }

    func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard focusedField == nil, session.editingDocument == nil else {
            if press.key == .escape, session.editingDocument != nil {
                requestCloseTextEditor()
                return .handled
            }
            return .ignored
        }
        guard canOperateFiles else { return .ignored }

        if press.modifiers == .command {
            switch press.characters.lowercased() {
            case "r":
                session.refresh()
                return .handled
            case "c":
                if !selectedEntries.isEmpty {
                    copyString(selectedEntries.map(\.path).joined(separator: "\n"))
                    return .handled
                }
            default:
                break
            }
            if press.key == .upArrow {
                session.goUp()
                return .handled
            }
            if press.key == .downArrow, let first = selectedEntries.first {
                activateEntry(first)
                return .handled
            }
            if press.key == .delete {
                if !selectedEntries.isEmpty {
                    pendingDeleteEntries = selectedEntries
                    return .handled
                }
            }
            return .ignored
        }

        if press.modifiers.isEmpty {
            switch press.key {
            case .upArrow:
                stepSelection(by: -1)
                return .handled
            case .downArrow:
                stepSelection(by: 1)
                return .handled
            case .return:
                if let first = selectedEntries.first {
                    activateEntry(first)
                    return .handled
                }
            case .space:
                guard pendingDeleteEntries.isEmpty, session.pendingUploadConflict == nil else {
                    return .ignored
                }
                if let first = selectedEntries.first, !first.navigatesAsDirectory {
                    session.toggleQuickLook(for: first)
                    return .handled
                }
            case .escape:
                if session.isQuickLookVisible {
                    session.closeQuickLook()
                    return .handled
                }
            default:
                break
            }
        }
        return .ignored
    }

    func handleSelectionChangedForQuickLook() {
        guard session.isQuickLookVisible,
              let first = selectedEntries.first,
              !first.navigatesAsDirectory else {
            return
        }
        session.updateQuickLookIfVisible(for: first)
    }

    func stepSelection(by delta: Int) {
        let list = entries
        guard !list.isEmpty else { return }
        if let current = selectedEntries.first,
           let idx = list.firstIndex(where: { $0.path == current.path }) {
            let nextIdx = min(max(0, idx + delta), list.count - 1)
            session.selectedPaths = [list[nextIdx].path]
        } else {
            session.selectedPaths = [list[delta >= 0 ? 0 : list.count - 1].path]
        }
    }

    var canOperateFiles: Bool {
        session.status == .connected || session.status == .preview
    }

    var statusDotColor: Color {
        switch session.status {
        case .connected: return MonitorColor.mint
        case .preview, .connecting: return MonitorColor.copper
        case .failed: return .red
        case .idle, .unsupported: return MonitorColor.secondary.opacity(0.6)
        }
    }

    func toggleSelection(for entry: SFTPDirectoryEntry) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            if !session.selectedPaths.insert(entry.path).inserted {
                session.selectedPaths.remove(entry.path)
            }
        } else if flags.contains(.shift),
                  let anchorPath = session.selectedPaths.first,
                  let anchorIdx = entries.firstIndex(where: { $0.path == anchorPath }),
                  let targetIdx = entries.firstIndex(where: { $0.path == entry.path }) {
            let lo = min(anchorIdx, targetIdx)
            let hi = max(anchorIdx, targetIdx)
            session.selectedPaths = Set(entries[lo...hi].map(\.path))
        } else {
            session.selectedPaths = [entry.path]
        }
    }

    func activateEntry(_ entry: SFTPDirectoryEntry) {
        if entry.navigatesAsDirectory {
            session.navigate(to: entry.path)
        } else {
            session.promptAndDownload(entries: [entry], in: NSApp.keyWindow)
        }
    }

    func beginCreateFolder() {
        newFolderName = ""
        creatingFolder = true
        renamingEntry = nil
        chmodEntry = nil
        focusedField = .newFolder
    }

    func submitCreateFolder() {
        let name = newFolderName
        Task {
            if await session.createFolder(named: name) {
                creatingFolder = false
                newFolderName = ""
            }
        }
    }

    func submitRename(_ entry: SFTPDirectoryEntry) {
        let targetName = renameDraft
        Task {
            if await session.renameEntry(entry, to: targetName) {
                renamingEntry = nil
            }
        }
    }

    func submitChmod(_ entry: SFTPDirectoryEntry) {
        let draft = chmodDraft
        Task {
            if await session.changePermissions(for: entry, octalString: draft) {
                chmodEntry = nil
            }
        }
    }

    func makeFilePromiseProvider(for entry: SFTPDirectoryEntry) -> NSItemProvider {
        let sessionRef = session
        return SFTPFilePromiseItemProvider.make(for: entry) { targetEntry, destinationURL in
            try await sessionRef.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
    }

    func copyString(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        session.statusMessage = "已复制路径"
    }
}
