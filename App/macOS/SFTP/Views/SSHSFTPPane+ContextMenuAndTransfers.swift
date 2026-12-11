import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPPane {
    // MARK: - External Edit Banner, Context Menus, Transfer Drawer & Footer

    var externalEditsStrip: some View {
        let items = session.activeExternalEdits
        let isAnySyncing = items.contains(where: \.isSyncing)
        let totalSynced = items.reduce(0) { $0 + $1.syncedCount }
        let failedItems = items.filter { $0.lastError != nil }
        let tint = failedItems.isEmpty ? MonitorColor.mint : MonitorColor.copper
        return HStack(spacing: 6) {
            if isAnySyncing {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: failedItems.isEmpty ? "arrow.triangle.2.circlepath.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(tint)
                    .accessibilityLabel(failedItems.isEmpty ? "外部编辑自动回传正常" : "外部编辑自动回传失败")
            }

            if items.count == 1, let single = items.first {
                Text(externalEditSummary(for: single))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(single.lastError == nil ? MonitorColor.text : MonitorColor.copper)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(single.lastError.map { "回传失败：\($0)" } ?? "保存后自动回传至 \(single.remotePath)")

                Button("停止") {
                    session.stopExternalEdit(single.id)
                }
                .buttonStyle(.plain)
                .font(.system(size: 9.5))
                .foregroundStyle(MonitorColor.secondary)
                .help("停止监听该本地编辑文件的保存回传")
            } else {
                Text(
                    "外部编辑监听 (\(items.count)) · 已回传 \(totalSynced) 次"
                        + (failedItems.isEmpty ? "" : " · \(failedItems.count) 个回传失败")
                )
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(failedItems.isEmpty ? MonitorColor.text : MonitorColor.copper)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(failedItems.compactMap { item in item.lastError.map { "\(item.fileName)：\($0)" } }.joined(separator: "\n"))

                Menu("管理") {
                    ForEach(items) { item in
                        Button {
                            session.stopExternalEdit(item.id)
                        } label: {
                            if let error = item.lastError {
                                Label("停止「\(item.fileName)」· 回传失败：\(error)", systemImage: "exclamationmark.triangle.fill")
                            } else {
                                Text("停止「\(item.fileName)」(已回传 \(item.syncedCount) 次)")
                            }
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
        .background(tint.opacity(0.09))
    }

    func externalEditSummary(for item: ExternalEditItem) -> String {
        let name = cleanLabel(item.fileName)
        if let error = item.lastError {
            return "外部编辑：\(name) · 回传失败：\(error)"
        }
        return "外部编辑：\(name) · " + (item.syncedCount > 0 ? "已回传 \(item.syncedCount) 次" : "保存自动回传")
    }

    @ViewBuilder
    func entryContextMenu(for entry: SFTPDirectoryEntry) -> some View {
        if entry.navigatesAsDirectory {
            Button("打开目录") { session.navigate(to: entry.path) }
        } else {
            Button("快速预览 (空格)") {
                session.toggleQuickLook(for: entry)
            }
            if (entry.size ?? 0) <= SFTPStreamClient.maxEditableTextBytes {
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
            ui.renameDraft = entry.name
            ui.renamingEntry = entry
            ui.chmodEntry = nil
            activeFocusedField = .rename
        }
        Button("修改权限 (chmod · \(entry.octalPermissions))…") {
            ui.chmodDraft = entry.octalPermissions
            ui.chmodEntry = entry
            ui.renamingEntry = nil
            activeFocusedField = .chmod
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
            ui.pendingDeleteEntries = targets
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

    var transferDrawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    ui.transfersExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: ui.transfersExpanded ? "chevron.down" : "chevron.right")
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

            if ui.transfersExpanded {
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

    var footerBar: some View {
        HStack(spacing: 6) {
            if session.isLoadingDirectory || session.isLoadingDocument || session.isPreparingQuickLookPreview {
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
}
