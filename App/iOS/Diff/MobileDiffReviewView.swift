import SSHMonCore
import SwiftUI

/// Native virtualized diff viewer (`ScrollView` + `LazyVStack`) with file filter pills, unified /
/// side-by-side layouts, large-file collapse, binary cards, tap-to-comment gutters, inline threads,
/// and a batch `发送 N 条批注给 Agent` action wired to the store's terminal delivery callback.
struct MobileDiffReviewView: View {
    @Bindable var store: MobileDiffReviewStore
    var showsSendButton: Bool = true
    var autoSelectsRenderMode: Bool = true
    var onSendOpenNotes: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var filePillNS
    @State private var renderer = MobileDiffSyntaxRenderer()
    @State private var composerTarget: MobileDiffCommentTarget?
    @State private var userSelectedMode = false
    @State private var isApplyingAutoMode = false
    @State private var sendSuccessHaptic = 0
    @State private var sendErrorHaptic = 0

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                toolbarRow
                if !store.document.isEmpty { filePills }
                Divider().overlay(MobilePalette.line)
                if store.document.isEmpty {
                    ContentUnavailableView(
                        "暂无可审查 Diff",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("Agent 产生代码变更后，统一 Diff 将在此原生渲染。")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    diffScroll
                }
            }
            .onAppear { autoSelectMode(width: proxy.size.width) }
            .onChange(of: horizontalSizeClass) { _, _ in autoSelectMode(width: proxy.size.width) }
            .onChange(of: proxy.size.width) { _, newWidth in autoSelectMode(width: newWidth) }
        }
        .background(MobilePalette.background)
        .safeAreaInset(edge: .bottom) { sendBar }
        .sheet(item: $composerTarget) { target in
            MobileDiffCommentSheet(store: store, target: target)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: colorScheme) { _, _ in renderer.removeAll() }
        .onChange(of: store.renderMode) { _, _ in
            if !isApplyingAutoMode { userSelectedMode = true }
        }
        .onChange(of: store.lastDeliveryOutcome) { _, outcome in
            switch outcome {
            case .sent: sendSuccessHaptic += 1
            case .failed, .noTerminal, .targetChanged: sendErrorHaptic += 1
            case .idle, .noOpenNotes: break
            }
        }
        .sensoryFeedback(.selection, trigger: store.selectedFileID)
        .sensoryFeedback(.selection, trigger: store.renderMode)
        .sensoryFeedback(.success, trigger: sendSuccessHaptic)
        .sensoryFeedback(.error, trigger: sendErrorHaptic)
    }

    // MARK: - Header

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            Picker("布局", selection: $store.renderMode) {
                Text("统一").tag(DiffRenderMode.unified)
                Text("并排").tag(DiffRenderMode.sideBySide)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 160)
            Spacer(minLength: 4)
            Text(verbatim: "+\(store.document.totalAdditions)")
                .foregroundStyle(MobilePalette.pulse)
            Text(verbatim: "-\(store.document.totalDeletions)")
                .foregroundStyle(MobilePalette.coral)
            if store.openCount > 0 {
                Label {
                    Text(verbatim: "\(store.openCount)")
                } icon: {
                    Image(systemName: "text.bubble")
                }
                .foregroundStyle(MobilePalette.amber)
            }
        }
        .font(MobileType.monoCaptionStrong)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var filePills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                pill(title: String(localized: "全部文件"), stat: nil, isSelected: store.selectedFileID == nil) {
                    MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                        store.selectedFileID = nil
                    }
                }
                ForEach(store.document.files) { file in
                    pill(
                        title: (file.path as NSString).lastPathComponent,
                        stat: (file.additions, file.deletions),
                        isSelected: store.selectedFileID == file.id
                    ) {
                        MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                            store.selectedFileID = store.selectedFileID == file.id ? nil : file.id
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
        }
    }

    private func pill(title: String, stat: (Int, Int)?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(verbatim: title).lineLimit(1)
                if let stat {
                    Text(verbatim: "+\(stat.0)")
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? MobilePalette.ctaForeground.opacity(0.95) : MobilePalette.pulse)
                    Text(verbatim: "-\(stat.1)")
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? MobilePalette.ctaForeground.opacity(0.95) : MobilePalette.coral)
                }
            }
            .font(MobileType.monoMicro)
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
            .background {
                if isSelected {
                    Capsule().fill(MobilePalette.ctaFill)
                        .matchedGeometryEffect(id: reduceMotion ? "static:\(title)" : "diffFilePillThumb", in: filePillNS)
                } else {
                    Capsule().fill(MobilePalette.elevated)
                }
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Virtualized Body

    private var diffScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(store.visibleFiles) { file in
                    Section {
                        fileBody(file)
                    } header: {
                        fileHeader(file)
                    }
                }
            }
            .padding(.bottom, 12)
        }
    }

    private func fileHeader(_ file: DiffFileDocument) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: file.status.shortCode)
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.accentText)
                .frame(width: 16)
            Text(verbatim: file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(verbatim: "+\(file.additions)").foregroundStyle(MobilePalette.pulse).font(MobileType.monoMicro).monospacedDigit()
            Text(verbatim: "-\(file.deletions)").foregroundStyle(MobilePalette.coral).font(MobileType.monoMicro).monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background { if reduceTransparency { MobilePalette.surface } else { Rectangle().fill(.ultraThinMaterial) } }
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.line).frame(height: 0.5) }
    }

    @ViewBuilder
    private func fileBody(_ file: DiffFileDocument) -> some View {
        if file.isBinary {
            noticeCard(icon: "doc.zipper", title: "二进制文件", detail: "二进制变更不支持逐行预览与批注。")
        } else if store.isCollapsed(file) {
            VStack(alignment: .leading, spacing: 8) {
                noticeCard(icon: "rectangle.compress.vertical", title: "大文件已折叠", detail: "\(file.totalChangedLines) 行变更 · \(ByteCountFormatter.string(fromByteCount: Int64(file.rawByteCount), countStyle: .file))")
                Button { Task { await store.toggleExpanded(file.id) } } label: {
                    Label("展开全部变更", systemImage: "chevron.down")
                        .font(MobileType.footnoteStrong)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        } else if store.renderMode == .sideBySide {
            ForEach(store.sideBySideRows(for: file)) { row in
                MobileDiffSplitLineRow(
                    row: row,
                    filePath: file.path,
                    renderer: { renderer.render($0.text, language: file.language, isDark: colorScheme == .dark) },
                    commentCount: { line, side in
                        MobileDiffLineStyle.lineNumber(for: line, side: side)
                            .map { store.commentCount(path: file.path, side: side, line: $0) } ?? 0
                    },
                    onComment: { composerTarget = $0 }
                )
                inlineThreads(file: file, line: row.left, side: .old)
                inlineThreads(file: file, line: row.right, side: .new)
            }
        } else {
            ForEach(file.hunks) { hunk in
                MobileDiffHunkHeaderRow(text: hunk.header)
                ForEach(hunk.lines) { line in
                    MobileDiffUnifiedLineRow(
                        line: line,
                        filePath: file.path,
                        rendered: renderer.render(line.text, language: file.language, isDark: colorScheme == .dark),
                        commentCount: commentCount(file: file, line: line),
                        onComment: { composerTarget = $0 }
                    )
                    if line.kind == .context {
                        inlineThreads(file: file, line: line, side: .old)
                    }
                    inlineThreads(file: file, line: line, side: MobileDiffLineStyle.commentSide(for: line))
                }
            }
        }
    }

    private func commentCount(file: DiffFileDocument, line: DiffLine) -> Int {
        let side = MobileDiffLineStyle.commentSide(for: line)
        guard let number = MobileDiffLineStyle.lineNumber(for: line, side: side) else { return 0 }
        return store.commentCount(path: file.path, side: side, line: number)
    }

    @ViewBuilder
    private func inlineThreads(file: DiffFileDocument, line: DiffLine?, side: DiffCommentSide) -> some View {
        if let line, let number = MobileDiffLineStyle.lineNumber(for: line, side: side) {
            ForEach(store.comments(path: file.path, side: side, line: number)) { comment in
                MobileDiffInlineThreadCard(comment: comment) {
                    composerTarget = MobileDiffCommentTarget(
                        filePath: comment.filePath,
                        side: comment.side,
                        line: comment.startLine,
                        anchorText: comment.anchorText,
                        existingCommentID: comment.id
                    )
                }
            }
        }
    }

    private func noticeCard(icon: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(MobilePalette.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(MobileType.footnoteStrong).foregroundStyle(MobilePalette.text)
                Text(detail).font(MobileType.caption).foregroundStyle(MobilePalette.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Batch Send

    private var sendBar: some View {
        VStack(spacing: 0) {
            if store.persistenceError != nil {
                deliveryBanner(String(localized: "批注保存失败，请重试或减少批注内容"), tint: MobilePalette.coral)
            }
            switch store.lastDeliveryOutcome {
            case .targetChanged:
                deliveryBanner(String(localized: "会话已变化，未执行"), tint: MobilePalette.coral)
            case .failed, .noTerminal:
                deliveryBanner(String(localized: "终端未连接，批注保留为待发送"), tint: MobilePalette.coral)
            case .sent(let count):
                deliveryBanner(String(localized: "已发送 \(count) 条批注到当前终端"), tint: MobilePalette.pulse)
            case .idle, .noOpenNotes:
                EmptyView()
            }
            if showsSendButton, store.openCount > 0 {
                sendButton
            }
        }
    }

    private var sendButton: some View {
        Button {
            if let onSendOpenNotes {
                onSendOpenNotes()
            } else {
                Task { await store.sendOpenNotesToAgent() }
            }
        } label: {
            Label("发送 \(store.openCount) 条批注给 Agent", systemImage: "paperplane.fill")
                .font(MobileType.footnoteBold)
                .monospacedDigit()
                .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(MobilePalette.ctaForeground)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled((onSendOpenNotes == nil && store.deliverToAgent == nil) || store.isDelivering || !store.canEditComments)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private func deliveryBanner(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(MobileType.captionStrong)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(tint.opacity(0.1))
            .onTapGesture { store.clearDeliveryOutcome() }
    }

    private func autoSelectMode(width: CGFloat) {
        guard autoSelectsRenderMode, !userSelectedMode, width > 0 else { return }
        let preferred = MobileDiffReviewStore.preferredRenderMode(
            isRegularWidth: horizontalSizeClass == .regular,
            availableWidth: width
        )
        guard store.renderMode != preferred else { return }
        isApplyingAutoMode = true
        store.renderMode = preferred
        isApplyingAutoMode = false
    }
}
