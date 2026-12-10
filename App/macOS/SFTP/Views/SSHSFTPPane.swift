import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

struct SSHSFTPPane: View {
    @Bindable var session: SSHSFTPSession
    var hostState: HostState
    var visibleColumns: [WorkspaceColumn]
    var terminalOpen: Bool
    var showsTrafficLightInset: Bool = false
    var embeddedInInspector: Bool = false
    var openTerminal: () -> Void
    var sendPathToTerminal: (String) -> Void
    let collapse: () -> Void

    @State private var interaction = SFTPPaneInteractionState()
    @FocusState private var focusedField: InlineField?
    @FocusState private var listFocused: Bool

    var ui: SFTPPaneInteractionState { interaction }
    var activeFocusedFieldBinding: FocusState<InlineField?>.Binding { $focusedField }
    var activeFocusedField: InlineField? {
        get { focusedField }
        nonmutating set { focusedField = newValue }
    }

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
        terminalOpen: Bool = false,
        showsTrafficLightInset: Bool = false,
        embeddedInInspector: Bool = false,
        openTerminal: @escaping () -> Void = {},
        sendPathToTerminal: @escaping (String) -> Void = { _ in },
        collapse: @escaping () -> Void
    ) {
        self.session = session
        self.hostState = hostState
        self.visibleColumns = visibleColumns
        self.terminalOpen = terminalOpen
        self.showsTrafficLightInset = showsTrafficLightInset
        self.embeddedInInspector = embeddedInInspector
        self.openTerminal = openTerminal
        self.sendPathToTerminal = sendPathToTerminal
        self.collapse = collapse
    }

    var entries: [SFTPDirectoryEntry] { session.filteredEntries }
    var selectedEntries: [SFTPDirectoryEntry] {
        entries.filter { session.selectedPaths.contains($0.path) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if embeddedInInspector {
                embeddedActionStrip
                    .overlay(alignment: .bottom) { AirTTYPalette.Border.divider.frame(height: 0.75) }
            } else {
                toolbar
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            navigationBar
                .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }

            if ui.showSearch {
                searchStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if ui.creatingFolder {
                newFolderStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let target = ui.renamingEntry {
                renameStrip(for: target)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let target = ui.chmodEntry {
                chmodStrip(for: target)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if let conflict = session.pendingUploadConflict {
                uploadConflictStrip(conflict)
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if !ui.pendingDeleteEntries.isEmpty {
                deleteConfirmStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if !session.activeExternalEdits.isEmpty {
                externalEditsStrip
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            if !session.errorMessage.isEmpty && session.status != .failed && session.status != .unsupported {
                errorBanner
                    .overlay(alignment: .bottom) { MonitorColor.line.frame(height: 0.5) }
            }

            SFTPDropSurface(
                isTargeted: Bindable(ui).isDropTargeted,
                quickLookController: session.quickLookController,
                onDropURLs: { urls in
                    session.requestUploadURLs(urls, destinationDirectory: session.currentPath)
                }
            ) {
                ZStack {
                    mainContent
                    if session.editingDocument != nil {
                        textEditorOverlay
                    }
                    if ui.isDropTargeted && session.editingDocument == nil {
                        dropOverlay
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !session.transfers.isEmpty {
                transferDrawer
                    .overlay(alignment: .top) { MonitorColor.line.frame(height: 0.5) }
            }

            if !embeddedInInspector {
                footerBar
                    .overlay(alignment: .top) { MonitorColor.line.frame(height: 0.5) }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(MonitorColor.text)
        .background(embeddedInInspector ? AirTTYPalette.Surface.inspector : MonitorColor.background)
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(phases: .down) { press in
            handleKeyPress(press)
        }
        .onAppear {
            session.activate()
        }
        .onChange(of: session.selectedPaths) { _, _ in
            handleSelectionChangedForQuickLook()
        }
        .onChange(of: session.id) { _, _ in
            ui.resetTransientPrompts()
            session.activate()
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
                if session.canReconnect {
                    Button("重新连接") { session.start() }
                        .buttonStyle(.bordered)
                        .tint(MonitorColor.mint)
                        .controlSize(.small)
                }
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
                        let externalEdit = session.activeExternalEdits.first(where: { $0.remotePath == entry.path })
                        SFTPEntryRow(
                            entry: entry,
                            isSelected: session.selectedPaths.contains(entry.path),
                            isExternallyEdited: externalEdit != nil,
                            externalEditError: externalEdit?.lastError,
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
}
