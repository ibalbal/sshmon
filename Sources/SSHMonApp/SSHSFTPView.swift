import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

/// Shared quick layout menu placed in the header of Monitor, Terminal, and SFTP
/// whenever 2 or more workspace columns are open.
struct WorkspaceColumnLayoutMenu: View {
    let column: WorkspaceColumn
    let currentOrder: [WorkspaceColumn]
    let visibleColumns: [WorkspaceColumn]
    var tint: Color = MonitorColor.secondary
    let onMove: (Int) -> Void
    let onSelectPlacement: (WorkspaceColumnPlacement) -> Void
    let onSelectPreset: ([WorkspaceColumn]) -> Void

    private var normalizedOrder: [WorkspaceColumn] {
        WorkspaceColumn.normalizedOrder(currentOrder)
    }
    private var visibleIndex: Int? {
        visibleColumns.firstIndex(of: column)
    }
    private var fullIndex: Int {
        normalizedOrder.firstIndex(of: column) ?? 0
    }

    var body: some View {
        Menu {
            Section("当前面板：\(column.title)") {
                Button {
                    onMove(-1)
                } label: {
                    Label("向左移动一栏", systemImage: "arrow.left")
                }
                .disabled((visibleIndex ?? 0) <= 0)

                Button {
                    onMove(1)
                } label: {
                    Label("向右移动一栏", systemImage: "arrow.right")
                }
                .disabled((visibleIndex ?? (visibleColumns.count - 1)) >= visibleColumns.count - 1)

                Divider()

                Button("移至最左侧") {
                    onSelectPlacement(.leading)
                }
                .disabled(fullIndex == 0)

                Button("移至中间") {
                    onSelectPlacement(.center)
                }
                .disabled(fullIndex == 1)

                Button("移至最右侧") {
                    onSelectPlacement(.trailing)
                }
                .disabled(fullIndex == normalizedOrder.count - 1)
            }

            Divider()

            Section("三栏预设排列顺序") {
                ForEach(Array(WorkspaceColumn.presets.enumerated()), id: \.offset) { _, preset in
                    let isDefault = preset == WorkspaceColumn.defaultOrder
                    let title = WorkspaceColumn.presetTitle(preset) + (isDefault ? "（默认）" : "")
                    Button {
                        onSelectPreset(preset)
                    } label: {
                        HStack {
                            Text(title)
                            if normalizedOrder == preset {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: visibleColumns.count >= 3 ? "rectangle.split.3x1" : "rectangle.split.2x1")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 20, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("调整工作台左右布局顺序（当前：\(WorkspaceColumn.presetTitle(normalizedOrder))）")
        .accessibilityLabel("调整 \(column.title) 左右显示布局")
    }
}

struct SSHSFTPPane: View {
    @ObservedObject var session: SSHSFTPSession
    @ObservedObject var hostState: HostState
    var visibleColumns: [WorkspaceColumn] = [.monitor, .sftp]
    var columnOrder: [WorkspaceColumn] = WorkspaceColumn.defaultOrder
    var terminalOpen: Bool = false
    var openTerminal: () -> Void = {}
    var sendPathToTerminal: (String) -> Void = { _ in }
    var moveColumn: (Int) -> Void = { _ in }
    var setColumnPlacement: (WorkspaceColumnPlacement) -> Void = { _ in }
    var setColumnPreset: ([WorkspaceColumn]) -> Void = { _ in }
    let collapse: () -> Void

    @State private var editingPath = false
    @State private var pathDraft = ""
    @State private var showSearch = false
    @State private var creatingFolder = false
    @State private var newFolderName = ""
    @State private var renamingEntry: SFTPDirectoryEntry?
    @State private var renameDraft = ""
    @State private var chmodEntry: SFTPDirectoryEntry?
    @State private var chmodDraft = ""
    @State private var pendingDeleteEntries: [SFTPDirectoryEntry] = []
    @State private var confirmingDiscardEditor = false
    @State private var isDropTargeted = false
    @State private var transfersExpanded = true
    @FocusState private var focusedField: InlineField?
    @FocusState private var listFocused: Bool

    private enum InlineField: Hashable {
        case path
        case search
        case newFolder
        case rename
        case chmod
    }

    private var entries: [SFTPDirectoryEntry] { session.filteredEntries }
    private var selectedEntries: [SFTPDirectoryEntry] {
        entries.filter { session.selectedPaths.contains($0.path) }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }

            navigationBar
                .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }

            if showSearch {
                searchStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if creatingFolder {
                newFolderStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let target = renamingEntry {
                renameStrip(for: target)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let target = chmodEntry {
                chmodStrip(for: target)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let conflict = session.pendingUploadConflict {
                uploadConflictStrip(conflict)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if !pendingDeleteEntries.isEmpty {
                deleteConfirmStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if !session.errorMessage.isEmpty && session.status != .failed && session.status != .unsupported {
                errorBanner
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            SFTPDropSurface(
                isTargeted: $isDropTargeted,
                onDropURLs: { urls in
                    session.requestUploadURLs(urls, destinationDirectory: session.currentPath)
                }
            ) {
                ZStack {
                    mainContent
                    if session.editingDocument != nil {
                        textEditorOverlay
                    }
                    if isDropTargeted && session.editingDocument == nil {
                        dropOverlay
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !session.transfers.isEmpty {
                transferDrawer
                    .overlay(alignment: .top) { MonitorColor.line.frame(height: 0.5) }
            }

            footerBar
                .overlay(alignment: .top) { MonitorColor.line.frame(height: 0.5) }
        }
        .font(.system(size: 11))
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background)
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(phases: .down) { press in
            handleKeyPress(press)
        }
        .onAppear {
            session.activate()
        }
        .onChange(of: session.id) { _, _ in
            editingPath = false
            creatingFolder = false
            renamingEntry = nil
            chmodEntry = nil
            pendingDeleteEntries = []
            session.activate()
        }
    }

    // MARK: - Top Toolbar (34 pt)

    private var toolbar: some View {
        HStack(spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)
                Text("SFTP")
                    .font(.system(size: 11.5, weight: .semibold))
                if !visibleColumns.contains(.monitor) {
                    Text("· \(cleanLabel(session.server.displayName))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                Button {
                    session.toggleAutoFollowTerminal()
                } label: {
                    Image(systemName: session.autoFollowTerminal ? "location.fill.viewfinder" : "location.viewfinder")
                        .font(.system(size: 11, weight: session.autoFollowTerminal ? .semibold : .medium))
                        .foregroundStyle(session.autoFollowTerminal ? MonitorColor.mint : MonitorColor.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            session.autoFollowTerminal ? MonitorColor.mint.opacity(0.16) : .clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                        )
                        .overlay {
                            if session.autoFollowTerminal {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(MonitorColor.mint.opacity(0.45), lineWidth: 0.75)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(session.autoFollowTerminal ? "已开启跟随终端目录：SSH 终端进入或切换目录时自动同步（点击关闭）" : "开启跟随终端目录：开启后 SSH 终端进入目录自动同步")
                .accessibilityLabel(session.autoFollowTerminal ? "关闭跟随终端目录" : "开启跟随终端目录")

                Button {
                    session.promptUploadPicker(in: NSApp.keyWindow)
                } label: {
                    Image(systemName: "arrow.up.to.line")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(!canOperateFiles)
                .help("上传本地文件或文件夹（也支持从访达直接拖入）")
                .accessibilityLabel("上传文件或文件夹")

                Button {
                    session.promptAndDownload(entries: selectedEntries, in: NSApp.keyWindow)
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(selectedEntries.isEmpty ? MonitorColor.secondary.opacity(0.45) : MonitorColor.mint)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(selectedEntries.isEmpty || !canOperateFiles)
                .help(selectedEntries.isEmpty ? "请先选择要下载的文件或文件夹（也支持直接拖出到桌面下载）" : "下载所选的 \(selectedEntries.count) 项（默认保存至「下载」文件夹，可修改路径）")
                .accessibilityLabel("下载所选文件")

                Button {
                    beginCreateFolder()
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(!canOperateFiles)
                .help("在当前目录新建文件夹")
                .accessibilityLabel("新建文件夹")

                Button {
                    session.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("刷新当前目录（⌘R）")
                .accessibilityLabel("刷新目录")

                moreOptionsMenu

                if visibleColumns.count >= 2 {
                    WorkspaceColumnLayoutMenu(
                        column: .sftp,
                        currentOrder: columnOrder,
                        visibleColumns: visibleColumns,
                        onMove: moveColumn,
                        onSelectPlacement: setColumnPlacement,
                        onSelectPreset: setColumnPreset
                    )
                }

                Button(action: collapse) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("关闭 SFTP 面板（保留其他已开面板）")
                .accessibilityLabel("关闭 SFTP 面板")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private var moreOptionsMenu: some View {
        Menu {
            Toggle(
                "实时跟随终端目录",
                isOn: Binding(
                    get: { session.autoFollowTerminal },
                    set: { session.setAutoFollowTerminal($0) }
                )
            )
            Button("立即同步一次终端当前路径") {
                session.followTerminalPath()
            }
            if !terminalOpen {
                Button("打开 SSH 终端") { openTerminal() }
            }
            Divider()
            Toggle("显示隐藏文件 (.开头)", isOn: $session.showHiddenFiles)
            Menu("排序方式") {
                ForEach(SSHSFTPSession.SortField.allCases, id: \.self) { item in
                    Button {
                        if session.sortField == item {
                            session.sortAscending.toggle()
                        } else {
                            session.sortField = item
                            session.sortAscending = (item == .name)
                        }
                    } label: {
                        HStack {
                            Text(item.rawValue)
                            if session.sortField == item {
                                Image(systemName: session.sortAscending ? "chevron.up" : "chevron.down")
                            }
                        }
                    }
                }
            }
            Divider()
            Button("复制当前目录路径") {
                copyString(session.currentPath)
            }
            if !session.isDemo {
                Divider()
                if session.status == .connected || session.status == .connecting {
                    Button("断开 SFTP 连接") { session.stop() }
                } else {
                    Button("重新连接 SFTP") { session.start() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
                .frame(width: 18, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多 SFTP 选项")
        .accessibilityLabel("更多 SFTP 选项")
    }

    // MARK: - Path Navigation Bar

    private var navigationBar: some View {
        HStack(spacing: 4) {
            Button {
                session.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(!session.canGoBack)
            .help("返回上一个浏览目录")
            .accessibilityLabel("后退")

            Button {
                session.goUp()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(!session.canGoUp)
            .help("返回上级目录（⌘↑）")
            .accessibilityLabel("上级目录")

            if editingPath {
                HStack(spacing: 4) {
                    TextField("输入远端绝对路径，回车跳转", text: $pathDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5, design: .monospaced))
                        .focused($focusedField, equals: .path)
                        .onSubmit {
                            let target = pathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            editingPath = false
                            if !target.isEmpty {
                                session.navigate(to: target)
                            }
                        }
                        .onExitCommand {
                            editingPath = false
                        }
                    Button {
                        editingPath = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(MonitorColor.line.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        let crumbs = SFTPPath.breadcrumbs(for: session.currentPath)
                        HStack(spacing: 2) {
                            ForEach(Array(crumbs.enumerated()), id: \.element.path) { index, crumb in
                                if index > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 7.5, weight: .semibold))
                                        .foregroundStyle(MonitorColor.secondary.opacity(0.6))
                                }
                                Button {
                                    session.navigate(to: crumb.path)
                                } label: {
                                    Text(crumb.title)
                                        .font(.system(size: 10.5, weight: index == crumbs.count - 1 ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(index == crumbs.count - 1 ? MonitorColor.text : MonitorColor.secondary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(
                                            index == crumbs.count - 1 ? MonitorColor.line.opacity(0.65) : .clear,
                                            in: RoundedRectangle(cornerRadius: 4)
                                        )
                                }
                                .buttonStyle(.plain)
                                .id(crumb.path)
                            }
                        }
                    }
                    .onChange(of: session.currentPath) { _, nextPath in
                        proxy.scrollTo(SFTPPath.normalize(nextPath), anchor: .trailing)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help("当前路径：\(session.currentPath)（点击右侧编辑图标可手动输入路径）")

                Button {
                    pathDraft = session.currentPath
                    editingPath = true
                    focusedField = .path
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 9.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 18, height: 20)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("手动输入路径跳转")
                .accessibilityLabel("手动输入远端路径")
            }

            Button {
                showSearch.toggle()
                if showSearch {
                    focusedField = .search
                } else {
                    session.searchQuery = ""
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(showSearch || !session.searchQuery.isEmpty ? MonitorColor.mint : MonitorColor.secondary)
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("过滤当前目录文件")
            .accessibilityLabel("搜索过滤当前目录")
        }
        .padding(.horizontal, 8)
        .frame(height: 29)
    }

    // MARK: - Inline Strips (Search, New Folder, Rename, Chmod, Conflict, Delete)

    private var searchStrip: some View {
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

    private var newFolderStrip: some View {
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

    private func renameStrip(for entry: SFTPDirectoryEntry) -> some View {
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

    private func chmodStrip(for entry: SFTPDirectoryEntry) -> some View {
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

    private func uploadConflictStrip(_ conflict: SSHSFTPSession.PendingUploadConflict) -> some View {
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

    private var deleteConfirmStrip: some View {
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

    private var errorBanner: some View {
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

    // MARK: - In-Pane Quick Text Viewer / Editor

    @ViewBuilder
    private var textEditorOverlay: some View {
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
    private var mainContent: some View {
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
                            onSelect: {
                                listFocused = true
                                toggleSelection(for: entry)
                            },
                            onActivate: { activateEntry(entry) },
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

    private var parentDirectoryRow: some View {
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

    private var dropOverlay: some View {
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
    private func entryContextMenu(for entry: SFTPDirectoryEntry) -> some View {
        if entry.navigatesAsDirectory {
            Button("打开目录") { session.navigate(to: entry.path) }
        } else if (entry.size ?? 0) <= SSHSFTPClient.maxEditableTextBytes {
            Button("快速查看 / 编辑文本…") {
                session.openTextEditor(for: entry)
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
    private var directoryBackgroundMenu: some View {
        Button("上传文件或文件夹…") { session.promptUploadPicker(in: NSApp.keyWindow) }
        Button("新建文件夹…") { beginCreateFolder() }
        Button("一键跟随终端当前路径") { session.followTerminalPath() }
        Divider()
        Button("刷新当前目录") { session.refresh() }
        Button("复制当前目录路径") { copyString(session.currentPath) }
    }

    // MARK: - Transfer Queue Drawer

    private var transferDrawer: some View {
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

    private var footerBar: some View {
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

    private func requestCloseTextEditor() {
        if session.editingDocument?.isModified == true {
            confirmingDiscardEditor = true
        } else {
            confirmingDiscardEditor = false
            session.closeTextEditor()
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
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
                if let first = selectedEntries.first, !first.navigatesAsDirectory {
                    session.openTextEditor(for: first)
                    return .handled
                }
            default:
                break
            }
        }
        return .ignored
    }

    private func stepSelection(by delta: Int) {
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

    private var canOperateFiles: Bool {
        session.status == .connected || session.status == .preview
    }

    private var statusDotColor: Color {
        switch session.status {
        case .connected: return MonitorColor.mint
        case .preview, .connecting: return MonitorColor.copper
        case .failed: return .red
        case .idle, .unsupported: return MonitorColor.secondary.opacity(0.6)
        }
    }

    private func toggleSelection(for entry: SFTPDirectoryEntry) {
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

    private func activateEntry(_ entry: SFTPDirectoryEntry) {
        if entry.navigatesAsDirectory {
            session.navigate(to: entry.path)
        } else {
            session.promptAndDownload(entries: [entry], in: NSApp.keyWindow)
        }
    }

    private func beginCreateFolder() {
        newFolderName = ""
        creatingFolder = true
        renamingEntry = nil
        chmodEntry = nil
        focusedField = .newFolder
    }

    private func submitCreateFolder() {
        let name = newFolderName
        Task {
            if await session.createFolder(named: name) {
                creatingFolder = false
                newFolderName = ""
            }
        }
    }

    private func submitRename(_ entry: SFTPDirectoryEntry) {
        let targetName = renameDraft
        Task {
            if await session.renameEntry(entry, to: targetName) {
                renamingEntry = nil
            }
        }
    }

    private func submitChmod(_ entry: SFTPDirectoryEntry) {
        let draft = chmodDraft
        Task {
            if await session.changePermissions(for: entry, octalString: draft) {
                chmodEntry = nil
            }
        }
    }

    private func makeFilePromiseProvider(for entry: SFTPDirectoryEntry) -> NSItemProvider {
        let sessionRef = session
        return SFTPFilePromiseItemProvider.make(for: entry) { targetEntry, destinationURL in
            try await sessionRef.downloadEntryForFilePromise(targetEntry, toExactLocalURL: destinationURL)
        }
    }

    private func copyString(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        session.statusMessage = "已复制路径"
    }
}

private struct SFTPEntryRow: View {
    let entry: SFTPDirectoryEntry
    let isSelected: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void
    let onQuickEdit: () -> Void
    let onDownload: () -> Void
    let onDropIntoFolder: ([URL]) -> Void
    let makeDragOutProvider: () -> NSItemProvider

    @State private var hovered = false
    @State private var folderDropTargeted = false

    private var canQuickEdit: Bool {
        !entry.navigatesAsDirectory && (entry.size ?? 0) <= SSHSFTPClient.maxEditableTextBytes
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: iconSymbol)
                .font(.system(size: 11.5))
                .foregroundStyle(iconTint)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(cleanLabel(entry.name))
                    .font(.system(size: 11, weight: entry.navigatesAsDirectory ? .medium : .regular))
                    .foregroundStyle(entry.isHidden ? MonitorColor.secondary : MonitorColor.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 5) {
                    Text(entry.navigatesAsDirectory ? (entry.kind == .symlink ? "链接目录" : "文件夹") : MetricFormat.bytes(entry.size))
                        .monospacedDigit()
                    Text("·")
                    Text(entry.octalPermissions)
                        .monospacedDigit()
                    if let modified = entry.modifiedAt {
                        Text("·")
                        Text(Self.shortDateFormatter.string(from: modified))
                            .monospacedDigit()
                    }
                }
                .font(.system(size: 8.5))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if hovered || isSelected {
                HStack(spacing: 2) {
                    if canQuickEdit {
                        Button(action: onQuickEdit) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(MonitorColor.secondary)
                                .frame(width: 18, height: 20)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help("快速查看 / 编辑文本（空格键）")
                    }

                    Button(action: onDownload) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.mint)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help(entry.navigatesAsDirectory ? "下载此文件夹…" : "下载此文件…（也可直接拖出到桌面下载）")

                    if entry.navigatesAsDirectory {
                        Button(action: onActivate) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MonitorColor.secondary)
                                .frame(width: 16, height: 20)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help("打开此目录")
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(folderDropTargeted
                      ? MonitorColor.mint.opacity(0.22)
                      : (isSelected ? MonitorColor.mint.opacity(0.14) : (hovered ? MonitorColor.line.opacity(0.65) : .clear)))
        )
        .overlay {
            if folderDropTargeted || isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(MonitorColor.mint.opacity(folderDropTargeted ? 0.85 : 0.35), lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                onActivate()
            } else {
                onSelect()
            }
        }
        .onHover { hovered = $0 }
        .onDrag {
            makeDragOutProvider()
        }
        .onDrop(of: [UTType.fileURL], isTargeted: Binding(
            get: { entry.navigatesAsDirectory && folderDropTargeted },
            set: { folderDropTargeted = entry.navigatesAsDirectory && $0 }
        )) { providers in
            guard entry.navigatesAsDirectory else { return false }
            extractDroppedFileURLs(from: providers, completion: onDropIntoFolder)
            return true
        }
        .help("\(entry.path) · \(entry.permissionText)\(entry.navigatesAsDirectory ? "（双击打开，右键更多操作）" : "（双击下载，空格快编，支持拖出到桌面）")")
    }

    private var iconSymbol: String {
        if entry.kind == .symlink {
            return entry.targetIsDirectory ? "folder.fill.badge.person.crop" : "link"
        }
        if entry.navigatesAsDirectory {
            return "folder.fill"
        }
        let lower = entry.name.lowercased()
        if lower.hasSuffix(".gz") || lower.hasSuffix(".tar") || lower.hasSuffix(".zip") || lower.hasSuffix(".xz") {
            return "archivebox"
        }
        if lower.hasSuffix(".sh") || lower.hasSuffix(".py") || lower.hasSuffix(".go") || lower.hasSuffix(".js") || lower.hasSuffix(".ts") {
            return "chevron.left.forwardslash.chevron.right"
        }
        if lower.hasSuffix(".yml") || lower.hasSuffix(".yaml") || lower.hasSuffix(".json") || lower.hasSuffix(".conf") || lower.hasSuffix(".env") {
            return "gearshape.2"
        }
        if lower.hasSuffix(".log") || lower.hasSuffix(".txt") || lower.hasSuffix(".md") {
            return "doc.text"
        }
        return "doc"
    }

    private var iconTint: Color {
        if entry.navigatesAsDirectory {
            return MonitorColor.blue
        }
        if entry.kind == .symlink {
            return MonitorColor.mint
        }
        return MonitorColor.secondary
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

private struct SFTPTransferRow: View {
    let item: SSHSFTPSession.TransferItem
    let onCancel: () -> Void
    let onReveal: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(item.direction == .upload ? MonitorColor.mint : MonitorColor.blue)

                Text(cleanLabel(item.name))
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                statusAccessory
            }

            if item.isRunning {
                GeometryReader { proxy in
                    Capsule().fill(MonitorColor.line)
                        .overlay(alignment: .leading) {
                            let fraction = item.progressFraction ?? 0.35
                            Capsule().fill(item.direction == .upload ? MonitorColor.mint : MonitorColor.blue)
                                .frame(width: proxy.size.width * fraction)
                        }
                }
                .frame(height: 3)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var statusAccessory: some View {
        switch item.state {
        case .queued:
            HStack(spacing: 4) {
                Text("排队中")
                    .font(.system(size: 8.5))
                    .foregroundStyle(MonitorColor.secondary)
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .help("取消排队")
            }

        case .running:
            HStack(spacing: 4) {
                let speedText = item.speedBytesPerSecond > 0 ? MetricFormat.rate(item.speedBytesPerSecond) : ""
                let pctText = item.progressFraction.map { String(format: "%.0f%%", $0 * 100) } ?? MetricFormat.bytes(item.transferredBytes)
                Text(speedText.isEmpty ? pctText : "\(pctText) · \(speedText)")
                    .font(.system(size: 8.5))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .help("取消传输")
            }

        case .completed(let localURL):
            HStack(spacing: 4) {
                Text("完成")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                if item.direction == .download, let localURL {
                    Button {
                        onReveal(localURL)
                    } label: {
                        Image(systemName: "magnifyingglass.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.blue)
                    }
                    .buttonStyle(.plain)
                    .help("在访达（Finder）中显示文件")
                }
            }

        case .failed(let reason):
            Text("失败")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.red)
                .help(reason)

        case .cancelled:
            Text("已取消")
                .font(.system(size: 8.5))
                .foregroundStyle(MonitorColor.secondary)
        }
    }
}

// MARK: - Finder Drag-Out File Promise Support

enum SFTPFilePromiseItemProvider {
    private final class CompletionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((URL?, Bool, (any Error)?) -> Void)?

        init(_ handler: @escaping (URL?, Bool, (any Error)?) -> Void) {
            self.handler = handler
        }

        func finish(_ url: URL?, _ inPlace: Bool, _ error: (any Error)?) {
            let callback = lock.withLock { () -> ((URL?, Bool, (any Error)?) -> Void)? in
                defer { handler = nil }
                return handler
            }
            callback?(url, inPlace, error)
        }
    }

    static func stagePromisedFile(
        for entry: SFTPDirectoryEntry,
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) async throws -> (stagingDir: URL, stagedURL: URL) {
        let stagingDir = baseDirectory
            .appendingPathComponent("sshmon-dragout-\(UUID().uuidString)", isDirectory: true)
        let stagedURL = stagingDir.appendingPathComponent(entry.name)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        do {
            try await performDownload(entry, stagedURL)
            return (stagingDir, stagedURL)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    static func make(
        for entry: SFTPDirectoryEntry,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let contentType: UTType
        if entry.navigatesAsDirectory {
            contentType = .folder
        } else {
            let ext = (entry.name as NSString).pathExtension
            let candidateType = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            contentType = (candidateType?.isDynamic == false ? candidateType : nil) ?? .data
        }
        provider.registerFileRepresentation(
            forTypeIdentifier: contentType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let box = CompletionBox(completion)
            let progress = Progress(totalUnitCount: max(1, Int64(entry.size ?? 1)))
            let task = Task {
                do {
                    let (stagingDir, stagedURL) = try await stagePromisedFile(
                        for: entry,
                        performDownload: performDownload
                    )
                    progress.completedUnitCount = progress.totalUnitCount
                    box.finish(stagedURL, false, nil)
                    try? await Task.sleep(for: .seconds(2))
                    try? FileManager.default.removeItem(at: stagingDir)
                } catch {
                    box.finish(nil, false, error)
                }
            }
            progress.cancellationHandler = {
                task.cancel()
            }
            return progress
        }
        // Also expose the remote path string so dragging an entry directly into the adjacent SSH Terminal inserts its path
        provider.registerObject(entry.path as NSString, visibility: .ownProcess)
        return provider
    }
}

private func extractDroppedFileURLs(from providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var urls: [URL] = []
        func append(_ url: URL) {
            lock.lock(); urls.append(url); lock.unlock()
        }
    }
    let box = Box()
    let group = DispatchGroup()
    for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            if let url, url.isFileURL {
                box.append(url)
            }
            group.leave()
        }
    }
    group.notify(queue: .main) {
        if !box.urls.isEmpty {
            completion(box.urls)
        }
    }
}

// MARK: - Native AppKit Drag-Excluding & File-Drop Container

private struct SFTPDropSurface<Content: View>: NSViewRepresentable {
    @Binding var isTargeted: Bool
    let onDropURLs: ([URL]) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> SFTPInteractiveHostView<Content> {
        let view = SFTPInteractiveHostView(rootView: content())
        view.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        view.onDropFileURLs = onDropURLs
        return view
    }

    func updateNSView(_ nsView: SFTPInteractiveHostView<Content>, context: Context) {
        nsView.hosting.rootView = content()
        nsView.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        nsView.onDropFileURLs = onDropURLs
    }
}

private final class SFTPInteractiveHostView<Content: View>: NSView, FloatingDragExcluding {
    let hosting: NSHostingView<Content>
    var onTargetChanged: ((Bool) -> Void)?
    var onDropFileURLs: (([URL]) -> Void)?

    init(rootView: Content) {
        self.hosting = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private func isInternalDrag(_ sender: any NSDraggingInfo) -> Bool {
        if let sourceView = sender.draggingSource as? NSView, sourceView.isDescendant(of: self) {
            return true
        }
        return false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else { return [] }
        onTargetChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else {
            onTargetChanged?(false)
            return []
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onTargetChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTargetChanged?(false)
        guard !isInternalDrag(sender) else { return false }
        let urls = (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        onDropFileURLs?(urls)
        return true
    }

    private func hasFileURLs(in sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }
}
