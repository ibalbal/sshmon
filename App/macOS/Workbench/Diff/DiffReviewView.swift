import SwiftUI
import SSHMonCore

/// Native virtualized Diff review surface (zero WebView): file-tree sidebar + `LazyVStack`
/// over pre-flattened row IDs, unified / split toggle, staged toggle, inline comments,
/// collapsed large-file banners, binary cards, and batch `发送 N 条批注给 Agent`.
struct DiffReviewView: View {
    @Bindable var store: DiffReviewPanelState
    var emptyHint: String = "当前节点没有可审查的 Git 仓库。"

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modeThumbNamespace
    @State private var fileTreeVisible = true
    @State private var scrollTarget: String?

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            SettingsPalette.divider.frame(height: 0.75)
            if let error = store.lastError, !error.isEmpty {
                banner(error, icon: "exclamationmark.triangle.fill", tint: MonitorColor.coral)
            } else if let notice = store.statusNotice, !notice.isEmpty {
                banner(notice, icon: "checkmark.circle.fill", tint: MonitorColor.mint)
            }
            content
        }
    }

    // MARK: - Toolbar

    private var stagedBinding: Binding<Bool> {
        Binding(
            get: { store.scope == .staged },
            set: { staged in Task { @MainActor in await store.setScope(staged ? .staged : .workingTree) } }
        )
    }

    private var toolbar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        fileTreeVisible.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.squares.left")
                        .foregroundStyle(fileTreeVisible ? MonitorColor.text : MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(Text(verbatim: "显示 / 隐藏文件树"))
                .accessibilityLabel(Text(verbatim: "切换文件树"))

                renderModeToggle

                Picker(selection: stagedBinding) {
                    Text(verbatim: "工作区").tag(false)
                    Text(verbatim: "已暂存").tag(true)
                } label: { EmptyView() }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 118)
                .disabled(store.scope.baseRef != nil)

                Spacer(minLength: 4)

                Button { Task { @MainActor in await store.reload() } } label: {
                    if store.isLoading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .disabled(store.isLoading || store.repoPath == nil)
                .help(Text(verbatim: "刷新 Diff"))
                .accessibilityLabel(Text(verbatim: "刷新 Diff"))
            }
            HStack(spacing: 6) {
                TextField(text: $store.baseRefDraft) { Text(verbatim: "基准 ref（可选，如 main）") }
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(maxWidth: 150)
                    .onSubmit { Task { @MainActor in await store.applyBaseRefDraft() } }
                Text(verbatim: "\(store.document.files.count) 文件 · +\(store.document.totalAdditions) −\(store.document.totalDeletions)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                sendButton
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(SettingsPalette.toolbar)
    }

    private var renderModeToggle: some View {
        HStack(spacing: 2) {
            ForEach([(DiffRenderMode.unified, "统一"), (DiffRenderMode.sideBySide, "分栏")], id: \.0) { mode, label in
                let active = store.renderMode == mode
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        store.renderMode = mode
                    }
                } label: {
                    Text(verbatim: label)
                        .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(SettingsPalette.segmentThumb)
                                    .matchedGeometryEffect(id: "diffModeThumb", in: modeThumbNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
    }

    var canSendOpenNotes: Bool {
        store.pendingSendCount > 0 && !store.isSendingNotes && store.hasTerminalDeliveryWiring
    }

    func sendOpenNotesFromButton() {
        guard canSendOpenNotes else { return }
        guard let boundTarget = store.captureActiveWriteTarget?() else {
            store.lastError = "没有可投递的终端。"
            return
        }
        Task { @MainActor in await store.sendOpenNotesToAgent(boundTarget: boundTarget) }
    }

    private var sendButton: some View {
        Button(action: sendOpenNotesFromButton) {
            HStack(spacing: 4) {
                if store.isSendingNotes { ProgressView().controlSize(.mini) } else { Image(systemName: "paperplane.fill") }
                Text(verbatim: "发送 \(store.pendingSendCount) 条批注给 Agent").monospacedDigit()
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(SettingsPalette.onBlue)
        }
        .buttonStyle(.borderedProminent)
        .tint(MonitorColor.blue)
        .controlSize(.small)
        .disabled(!canSendOpenNotes)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if store.repoPath == nil {
            placeholder(icon: "doc.text.magnifyingglass", title: "原生 Diff 审查", subtitle: emptyHint)
        } else if !store.hasLoaded {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: "正在加载 Diff…").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.isCleanTree {
            placeholder(icon: "checkmark.seal", title: "工作区干净", subtitle: store.scope == .staged ? "暂存区没有待提交的改动。" : "没有未提交的改动。")
        } else {
            HStack(spacing: 0) {
                if fileTreeVisible {
                    fileTree.frame(width: 156)
                        .transition(WorkbenchMotion.slideTransition(edge: .leading, reduceMotion: reduceMotion))
                    SettingsPalette.divider.frame(width: 0.75)
                }
                diffList
            }
        }
    }

    private var fileTree: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(store.document.files) { file in
                    Button { scrollTarget = store.fileHeaderRowIDs[file.path] } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: file.status.shortCode)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(statusTint(file.status))
                                .frame(width: 12)
                            Text(verbatim: (file.path as NSString).lastPathComponent)
                                .font(.system(size: 11))
                                .foregroundStyle(MonitorColor.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 2)
                            if !store.comments(forFile: file.path).isEmpty {
                                Image(systemName: "text.bubble").font(.system(size: 10)).foregroundStyle(MonitorColor.blue)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 24))
                    .help(Text(verbatim: file.path))
                }
            }
            .padding(.vertical, 4)
        }
        .background(SettingsPalette.inspector)
    }

    private var diffList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(store.rows) { row in
                        rowView(row)
                    }
                    if store.isTruncated {
                        Text(verbatim: "Diff 输出已截断（超出大小上限），请缩小范围或展开单个文件。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.copper)
                            .padding(10)
                    }
                }
            }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                withAnimation(WorkbenchMotion.optionalAnimation(.snappy, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(target, anchor: .top)
                }
                scrollTarget = nil
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: DiffReviewRow) -> some View {
        switch row.kind {
        case .fileHeader(let file, let isFolded):
            fileHeader(file, isFolded: isFolded)
        case .collapsedBanner(let file):
            collapsedBanner(file)
        case .binaryCard:
            cardRow(icon: "doc.zipper", text: "二进制文件，不显示文本差异。")
        case .hunkHeader(let hunk):
            DiffHunkHeaderRowView(text: hunk.header)
        case .unifiedLine(let line, let language):
            DiffUnifiedLineRowView(rowID: row.id, filePath: row.filePath, line: line, language: language, isDark: isDark) { store.beginComment(at: $0) }
        case .splitLine(let split, let language):
            DiffSplitLineRowView(rowID: row.id, filePath: row.filePath, row: split, language: language, isDark: isDark) { store.beginComment(at: $0) }
        case .comment(let comment):
            DiffInlineCommentCard(
                comment: comment,
                isSelected: store.selectedCommentIDs.contains(comment.id),
                onToggleSelect: { store.toggleSelection(comment.id) },
                onReply: { body, resolve in await store.reply(to: comment.id, body: body, resolve: resolve) },
                onSetStatus: { status in Task { @MainActor in await store.setStatus(status, for: comment.id) } },
                onDelete: { Task { @MainActor in await store.deleteComment(id: comment.id) } }
            )
        case .composer(let anchor):
            DiffInlineCommentComposer(
                anchor: anchor,
                onSubmit: { body in await store.submitComment(body: body) },
                onCancel: { store.cancelComposer() }
            )
        }
    }

    private func fileHeader(_ file: DiffFileDocument, isFolded: Bool) -> some View {
        Button { store.toggleFold(path: file.path) } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                    .rotationEffect(.degrees(isFolded ? 0 : 90))
                Text(verbatim: file.status.shortCode)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusTint(file.status))
                Text(verbatim: file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 4)
                Text(verbatim: "+\(file.additions)").monospacedDigit().foregroundStyle(MonitorColor.mint)
                Text(verbatim: "−\(file.deletions)").monospacedDigit().foregroundStyle(MonitorColor.coral)
            }
            .font(.system(size: 10.5, design: .monospaced))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(SettingsPalette.toolbar)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { SettingsPalette.divider.frame(height: 0.75) }
    }

    private func collapsedBanner(_ file: DiffFileDocument) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.compress.vertical").foregroundStyle(MonitorColor.copper)
            Text(verbatim: "大文件已折叠（\(file.totalChangedLines) 行改动 · \(ByteCountFormatter.string(fromByteCount: Int64(file.rawByteCount), countStyle: .file))）")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(MonitorColor.secondary)
            Spacer()
            Button { Task { @MainActor in await store.expandFile(path: file.path) } } label: {
                if store.expandingPaths.contains(file.path) { ProgressView().controlSize(.mini) } else { Text(verbatim: "展开全文") }
            }
            .controlSize(.small)
            .disabled(store.expandingPaths.contains(file.path))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(MonitorColor.copper.opacity(0.07))
    }

    private func cardRow(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: text).font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
            Spacer()
        }
        .padding(10)
    }

    private func banner(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 10))
            Text(verbatim: text).font(.system(size: 11)).lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.08))
    }

    private func placeholder(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 24, weight: .light)).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: title).font(.system(size: 13, weight: .semibold)).foregroundStyle(MonitorColor.text)
            Text(verbatim: subtitle).font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusTint(_ status: DiffFileStatus) -> Color {
        switch status {
        case .added, .untracked: return MonitorColor.mint
        case .deleted: return MonitorColor.coral
        case .renamed, .copied: return MonitorColor.blue
        case .modified, .typeChanged: return MonitorColor.copper
        }
    }
}
