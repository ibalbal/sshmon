import SSHMonCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Read-only in-memory inline preview sheet for remote text, code, Markdown, JSON, YAML, and log files.
/// Fetches at most 256 KiB directly into memory (zero temp file leak), refuses binary bytes,
/// and computes syntax highlighting & optional JSON pretty-printing lazily off `@MainActor`.
struct MobileSFTPInlinePreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let entry: SFTPDirectoryEntry
    let fetchPrefix: @Sendable () async throws -> (data: Data, totalSize: UInt64?, truncated: Bool)
    let onDownloadForQuickLook: () -> Void
    let onDownloadForShare: () -> Void

    private enum LoadState {
        case loading
        case text(raw: String, isTruncated: Bool, byteCount: Int, totalBytes: UInt64?)
        case binary(byteCount: Int, totalBytes: UInt64?)
        case failed(String)
    }
    private enum CopyFeedback { case redacted, raw }

    @State private var loadState: LoadState = .loading
    @State private var highlightedDoc: MobileSFTPSyntaxHighlighter.HighlightedDocument?
    @State private var cachedPrettyJSON: String?
    @State private var jsonPrettySupported: Bool = false
    @State private var highlightTask: Task<Void, Never>?
    @State private var showLineNumbers: Bool = true
    @State private var prettyPrintJSON: Bool = false
    @State private var showSearchBar: Bool = false
    @State private var filterMatchingOnly: Bool = false
    @State private var searchQuery: String = ""
    @State private var copyFeedback: CopyFeedback?
    @State private var copySuccessHaptic: Int = 0

    private var language: MobileSFTPSyntaxHighlighter.Language { MobileSFTPSyntaxHighlighter.detect(fileName: entry.name) }

    private var activeText: String? {
        guard case .text(let raw, _, _, _) = loadState else { return nil }
        return (prettyPrintJSON && cachedPrettyJSON != nil) ? cachedPrettyJSON : raw
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) { contentBody }
                .background(MobilePalette.terminalBackground)
                .navigationTitle(entry.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("关闭", role: .cancel) { dismiss() } }
                    ToolbarItemGroup(placement: .topBarTrailing) { trailingToolbar }
                }
                .task { await loadPreview() }
                .onChange(of: prettyPrintJSON) { _, _ in scheduleHighlight() }
                .onChange(of: colorScheme) { _, _ in scheduleHighlight() }
                .onDisappear { highlightTask?.cancel(); highlightTask = nil }
        }
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: copySuccessHaptic)
        .sensoryFeedback(.selection, trigger: filterMatchingOnly)
    }

    @ViewBuilder
    private var trailingToolbar: some View {
        if activeText != nil {
            if jsonPrettySupported {
                Button { prettyPrintJSON.toggle() } label: {
                    Image(systemName: prettyPrintJSON ? "curlybraces.square.fill" : "curlybraces.square")
                }
                .accessibilityLabel(prettyPrintJSON ? "切换原始 JSON" : "格式化 JSON")
            }
            Button { showLineNumbers.toggle() } label: {
                Image(systemName: showLineNumbers ? "list.number" : "text.alignleft")
            }
            .accessibilityLabel(showLineNumbers ? "隐藏行号" : "显示行号")

            Button {
                MobileMotion.withMotionAwareAnimation(.easeInOut(duration: 0.16), reduceMotion: reduceMotion) {
                    showSearchBar.toggle()
                    if !showSearchBar { searchQuery = ""; filterMatchingOnly = false }
                }
            } label: { Image(systemName: showSearchBar ? "magnifyingglass.circle.fill" : "magnifyingglass") }
            .accessibilityLabel("搜索文件内容")

            Menu {
                Button { copyText(redacted: true) } label: { Label("脱敏复制（推荐）", systemImage: "checkmark.shield") }
                Button { copyText(redacted: false) } label: { Label("复制原文", systemImage: "doc.on.doc") }
                Divider()
                Button { dismiss(); onDownloadForQuickLook() } label: { Label("QuickLook 预览", systemImage: "eye") }
                Button { dismiss(); onDownloadForShare() } label: { Label("下载并分享 / 存入文件", systemImage: "square.and.arrow.down") }
            } label: {
                switch copyFeedback {
                case .redacted: Text("已脱敏复制").font(MobileType.micro).foregroundStyle(MobilePalette.pulse)
                case .raw: Text("已复制").font(MobileType.micro).foregroundStyle(MobilePalette.pulse)
                case nil: Image(systemName: "doc.on.doc")
                }
            }
            .accessibilityLabel("复制或导出预览内容")
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch loadState {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("正在读取文件预览…").font(MobileType.footnoteMedium).foregroundStyle(MobilePalette.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            ContentUnavailableView {
                Label("无法预览文件", systemImage: "exclamationmark.triangle")
            } description: { Text(message) } actions: {
                Button("重试") { Task { await loadPreview() } }
                Button("下载并分享 / 存入文件") { dismiss(); onDownloadForShare() }
            }

        case .binary(let byteCount, let totalBytes):
            ContentUnavailableView {
                Label("检测到二进制文件", systemImage: "doc.badge.gearshape")
            } description: {
                Text("为避免乱码，已阻止以纯文本预览（\(formatBytes(totalBytes ?? UInt64(byteCount)))）。可改用 QuickLook 或下载导出。")
            } actions: {
                Button("QuickLook 预览") { dismiss(); onDownloadForQuickLook() }.buttonStyle(.borderedProminent)
                Button("下载并分享 / 存入文件") { dismiss(); onDownloadForShare() }
            }

        case .text(_, let isTruncated, let byteCount, let totalBytes):
            let doc = highlightedDoc ?? MobileSFTPSyntaxHighlighter.HighlightedDocument(rawLines: [], lines: [], skippedLongLineCount: 0)
            let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let matched = needle.isEmpty ? Array(doc.lines.indices)
                : doc.rawLines.indices.filter { doc.rawLines[$0].localizedCaseInsensitiveContains(needle) }
            let visible = (filterMatchingOnly && !needle.isEmpty) ? matched : Array(doc.lines.indices)

            metadataStrip(lines: doc.lines.count, bytes: totalBytes ?? UInt64(byteCount), skipped: doc.skippedLongLineCount)
            if isTruncated { truncationBanner(byteCount: byteCount, totalBytes: totalBytes) }
            if showSearchBar { searchBar(matchCount: needle.isEmpty ? nil : matched.count) }
            codeScrollView(doc: doc, indices: visible, query: needle)
        }
    }

    private func metadataStrip(lines: Int, bytes: UInt64, skipped: Int) -> some View {
        HStack(spacing: 8) {
            Text(language.badgeTitle).font(MobileType.monoMicro).foregroundStyle(MobilePalette.accentText)
                .padding(.horizontal, 6).padding(.vertical, 2).background(MobilePalette.accentSoft, in: Capsule())
            Text("只读").font(MobileType.micro).foregroundStyle(MobilePalette.secondary)
            Text("\(lines) 行 · \(formatBytes(bytes))").font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 4)
            if skipped > 0 {
                Text("已跳过 \(skipped) 超长行着色").font(MobileType.micro).monospacedDigit().foregroundStyle(MobilePalette.amber).lineLimit(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(MobilePalette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.line).frame(height: 0.5) }
    }

    private func truncationBanner(byteCount: Int, totalBytes: UInt64?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(MobilePalette.amber)
            let shown = formatBytes(UInt64(byteCount))
            if let totalBytes {
                Text("文件过大，仅显示前 \(shown) / \(formatBytes(totalBytes))").font(MobileType.caption).monospacedDigit().foregroundStyle(MobilePalette.text).lineLimit(1)
            } else {
                Text("已截断，仅显示前 \(shown)").font(MobileType.caption).monospacedDigit().foregroundStyle(MobilePalette.text).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("完整下载") { dismiss(); onDownloadForShare() }.font(MobileType.captionStrong).foregroundStyle(MobilePalette.accentText)
        }
        .padding(.horizontal, 12).padding(.vertical, 7).background(MobilePalette.attentionFill)
    }

    private func searchBar(matchCount: Int?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(MobilePalette.secondary)
            TextField("搜索文本…", text: $searchQuery)
                .font(MobileType.footnoteMedium).textInputAutocapitalization(.never).autocorrectionDisabled()
            if let matchCount {
                Text("\(matchCount) 行命中").font(MobileType.monoMicro).monospacedDigit().foregroundStyle(MobilePalette.secondary)
            }
            Toggle(isOn: $filterMatchingOnly) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 16))
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .toggleStyle(.button)
            .buttonStyle(.plain)
            .foregroundStyle(filterMatchingOnly ? MobilePalette.accentText : MobilePalette.secondary)
            .accessibilityLabel("仅显示匹配行")
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(MobilePalette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.line).frame(height: 0.5) }
    }

    private func codeScrollView(doc: MobileSFTPSyntaxHighlighter.HighlightedDocument, indices: [Int], query: String) -> some View {
        let gutterWidth = CGFloat(max(3, String(doc.lines.count).count)) * 7.8 + 10
        return ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(indices, id: \.self) { idx in
                    HStack(alignment: .top, spacing: 8) {
                        if showLineNumbers {
                            Text("\(idx + 1)").font(MobileType.monoCaption).foregroundStyle(MobilePalette.muted)
                                .frame(width: gutterWidth, alignment: .trailing).monospacedDigit()
                        }
                        let line = query.isEmpty ? doc.lines[idx] : MobileSFTPSyntaxHighlighter.applySearchHighlight(
                            to: doc.lines[idx], rawLine: doc.rawLines[idx], query: query, isDark: colorScheme == .dark
                        )
                        Text(line.characters.isEmpty ? AttributedString(" ") : line)
                            .font(MobileType.monoCaption).fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                    }.padding(.horizontal, 10)
                }
            }.padding(.vertical, 10)
        }
    }

    private func loadPreview() async {
        highlightTask?.cancel()
        loadState = .loading; highlightedDoc = nil; cachedPrettyJSON = nil
        jsonPrettySupported = false; prettyPrintJSON = false
        do {
            let fetched = try await fetchPrefix()
            guard !Task.isCancelled else { return }
            let lang = language; let dark = colorScheme == .dark
            let result = await Task.detached(priority: .userInitiated) { () -> (MobileSFTPSyntaxHighlighter.DecodedPreview, MobileSFTPSyntaxHighlighter.HighlightedDocument?, Bool) in
                let decoded = MobileSFTPSyntaxHighlighter.decodePreview(
                    fetched.data, totalSize: fetched.totalSize, truncated: fetched.truncated
                )
                guard case .text(let content, let isTruncated, _, _) = decoded else { return (decoded, nil, false) }
                let budgetOK = (lang == .json && !isTruncated)
                    && MobileSFTPSyntaxHighlighter.isWithinJSONPrettyPrintBudget(Data(content.utf8))
                return (decoded, MobileSFTPSyntaxHighlighter.highlight(content, language: lang, isDark: dark), budgetOK)
            }.value
            guard !Task.isCancelled else { return }
            switch result.0 {
            case .binary(let count, let total): loadState = .binary(byteCount: count, totalBytes: total)
            case .text(let content, let isTruncated, let count, let total):
                jsonPrettySupported = result.2; highlightedDoc = result.1
                loadState = .text(raw: content, isTruncated: isTruncated, byteCount: count, totalBytes: total)
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { loadState = .failed(error.localizedDescription) }
        }
    }

    private func scheduleHighlight() {
        guard case .text(let raw, _, _, _) = loadState else { highlightedDoc = nil; return }
        let wantPretty = prettyPrintJSON; let existingPretty = cachedPrettyJSON
        let lang = language; let dark = colorScheme == .dark
        highlightTask?.cancel()
        highlightTask = Task {
            let computed = await Task.detached(priority: .userInitiated) { () -> (String?, Bool, MobileSFTPSyntaxHighlighter.HighlightedDocument) in
                if wantPretty {
                    if let formatted = existingPretty ?? MobileSFTPSyntaxHighlighter.prettyPrintJSON(raw) {
                        return (formatted, true, MobileSFTPSyntaxHighlighter.highlight(formatted, language: lang, isDark: dark))
                    }
                    return (nil, false, MobileSFTPSyntaxHighlighter.highlight(raw, language: lang, isDark: dark))
                }
                return (existingPretty, true, MobileSFTPSyntaxHighlighter.highlight(raw, language: lang, isDark: dark))
            }.value
            guard !Task.isCancelled else { return }
            cachedPrettyJSON = computed.0
            if wantPretty && !computed.1 { jsonPrettySupported = false; prettyPrintJSON = false }
            highlightedDoc = computed.2
        }
    }

    private func copyText(redacted: Bool) {
        guard let text = activeText else { return }
        let payload = redacted ? MobileSFTPSyntaxHighlighter.redactSecrets(in: text) : text
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: payload]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)]
        )
        copySuccessHaptic += 1
        copyFeedback = redacted ? .redacted : .raw
        AccessibilityNotification.Announcement(
            redacted ? String(localized: "已脱敏复制") : String(localized: "已复制")
        ).post()
        Task { try? await Task.sleep(for: .seconds(1.5)); copyFeedback = nil }
    }

    private func formatBytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .file)
    }
}
