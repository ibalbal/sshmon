import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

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
                .focused(activeFocusedFieldBinding, equals: .search)
                .onExitCommand {
                    if session.searchQuery.isEmpty { ui.showSearch = false }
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
            TextField("新建文件夹名称", text: Bindable(ui).newFolderName)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused(activeFocusedFieldBinding, equals: .newFolder)
                .onSubmit { submitCreateFolder() }
                .onExitCommand { ui.creatingFolder = false }
            Button("创建") { submitCreateFolder() }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.mini)
            Button("取消") { ui.creatingFolder = false }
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
            TextField("新名称", text: Bindable(ui).renameDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused(activeFocusedFieldBinding, equals: .rename)
                .onSubmit { submitRename(entry) }
                .onExitCommand { ui.renamingEntry = nil }
            Button("保存") { submitRename(entry) }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.blue)
                .controlSize(.mini)
            Button("取消") { ui.renamingEntry = nil }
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
            TextField("755", text: Bindable(ui).chmodDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .frame(width: 42)
                .focused(activeFocusedFieldBinding, equals: .chmod)
                .onSubmit { submitChmod(entry) }
                .onExitCommand { ui.chmodEntry = nil }
            ForEach(["644", "755", "600", "700"], id: \.self) { preset in
                Button(preset) {
                    ui.chmodDraft = preset
                }
                .buttonStyle(.plain)
                .font(.system(size: 9, weight: ui.chmodDraft == preset ? .semibold : .regular, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    (ui.chmodDraft == preset ? MonitorColor.mint.opacity(0.22) : MonitorColor.line.opacity(0.6)),
                    in: RoundedRectangle(cornerRadius: 4)
                )
            }
            Spacer(minLength: 2)
            Button("应用") { submitChmod(entry) }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.mini)
            Button("取消") { ui.chmodEntry = nil }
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
        let count = ui.pendingDeleteEntries.count
        let label = count == 1 ? "确认删除「\(ui.pendingDeleteEntries[0].name)」？" : "确认删除选中的 \(count) 项？"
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
                let targets = ui.pendingDeleteEntries
                ui.pendingDeleteEntries = []
                Task { _ = await session.deleteEntries(targets) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.mini)
            Button("取消") { ui.pendingDeleteEntries = [] }
                .buttonStyle(.plain)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color.red.opacity(0.10))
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

                if ui.confirmingDiscardEditor && doc.isModified {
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
                                    ui.confirmingDiscardEditor = false
                                    session.closeTextEditor()
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MonitorColor.mint)
                        .controlSize(.mini)

                        Button("放弃修改") {
                            ui.confirmingDiscardEditor = false
                            session.closeTextEditor()
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.mini)

                        Button("继续编辑") {
                            ui.confirmingDiscardEditor = false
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

    func requestCloseTextEditor() {
        if session.editingDocument?.isModified == true {
            ui.confirmingDiscardEditor = true
        } else {
            ui.confirmingDiscardEditor = false
            session.closeTextEditor()
        }
    }
}
