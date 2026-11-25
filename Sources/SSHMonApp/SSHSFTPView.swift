import AppKit
import SwiftUI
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
    var hostState: HostState
    var visibleColumns: [WorkspaceColumn]
    var columnOrder: [WorkspaceColumn]
    var terminalOpen: Bool
    var showsTrafficLightInset: Bool = false
    var openTerminal: () -> Void
    var sendPathToTerminal: (String) -> Void
    var moveColumn: (Int) -> Void
    var setColumnPlacement: (WorkspaceColumnPlacement) -> Void
    var setColumnPreset: ([WorkspaceColumn]) -> Void
    let collapse: () -> Void

    @State var editingPath = false
    @State var pathDraft = ""
    @State var showSearch = false
    @State var creatingFolder = false
    @State var newFolderName = ""
    @State var renamingEntry: SFTPDirectoryEntry?
    @State var renameDraft = ""
    @State var chmodEntry: SFTPDirectoryEntry?
    @State var chmodDraft = ""
    @State var pendingDeleteEntries: [SFTPDirectoryEntry] = []
    @State var confirmingDiscardEditor = false
    @State var isDropTargeted = false
    @State var transfersExpanded = true
    @FocusState var focusedField: InlineField?
    @FocusState var listFocused: Bool

    enum InlineField: Hashable {
        case path
        case search
        case newFolder
        case rename
        case chmod
    }

    init(
        session: SSHSFTPSession,
        hostState: HostState,
        visibleColumns: [WorkspaceColumn] = [.monitor, .sftp],
        columnOrder: [WorkspaceColumn] = WorkspaceColumn.defaultOrder,
        terminalOpen: Bool = false,
        showsTrafficLightInset: Bool = false,
        openTerminal: @escaping () -> Void = {},
        sendPathToTerminal: @escaping (String) -> Void = { _ in },
        moveColumn: @escaping (Int) -> Void = { _ in },
        setColumnPlacement: @escaping (WorkspaceColumnPlacement) -> Void = { _ in },
        setColumnPreset: @escaping ([WorkspaceColumn]) -> Void = { _ in },
        collapse: @escaping () -> Void
    ) {
        self.session = session
        self.hostState = hostState
        self.visibleColumns = visibleColumns
        self.columnOrder = columnOrder
        self.terminalOpen = terminalOpen
        self.showsTrafficLightInset = showsTrafficLightInset
        self.openTerminal = openTerminal
        self.sendPathToTerminal = sendPathToTerminal
        self.moveColumn = moveColumn
        self.setColumnPlacement = setColumnPlacement
        self.setColumnPreset = setColumnPreset
        self.collapse = collapse
    }

    var entries: [SFTPDirectoryEntry] { session.filteredEntries }
    var selectedEntries: [SFTPDirectoryEntry] {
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
            if showsTrafficLightInset {
                Color.clear.frame(width: 66, height: 1)
            }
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
}
