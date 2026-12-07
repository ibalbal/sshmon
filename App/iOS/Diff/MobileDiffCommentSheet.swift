import SSHMonCore
import SwiftUI

/// Compact inline thread preview rendered directly below the anchored diff line.
struct MobileDiffInlineThreadCard: View {
    let comment: DiffReviewComment
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 8) {
                MobileDiffCommentStatusBadge(status: comment.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: comment.body)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if !comment.replies.isEmpty {
                        Text("\(comment.replies.count) 条回复")
                            .font(MobileType.caption)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MobilePalette.muted)
            }
            .padding(10)
            .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(MobilePalette.amber.opacity(comment.status == .open ? 0.45 : 0), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(.leading, 40)
        .padding(.trailing, 10)
        .padding(.vertical, 4)
    }
}

struct MobileDiffCommentStatusBadge: View {
    let status: DiffCommentStatus

    private var meta: (LocalizedStringKey, Color) {
        switch status {
        case .open: return ("待发送", MobilePalette.amber)
        case .sentToAgent: return ("已发给 Agent", MobilePalette.cyan)
        case .resolved: return ("已解决", MobilePalette.pulse)
        }
    }

    var body: some View {
        Text(meta.0)
            .font(MobileType.monoMicro)
            .foregroundStyle(meta.1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(meta.1.opacity(0.12), in: Capsule())
    }
}

/// Add / reply / resolve / delete sheet for a single line-anchored review comment (iPhone & iPad).
struct MobileDiffCommentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: MobileDiffReviewStore
    let target: MobileDiffCommentTarget

    @State private var draft: String = ""
    @State private var pendingDeleteID: String?
    @State private var submitHaptic = 0
    @State private var deleteHaptic = 0
    @FocusState private var isEditorFocused: Bool

    private var existing: DiffReviewComment? {
        target.existingCommentID.flatMap { store.comment(id: $0) }
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    anchorCard
                    if let existing { thread(existing) }
                    editor
                    if let error = store.persistenceError {
                        Text(verbatim: error).font(MobileType.caption).foregroundStyle(MobilePalette.coral)
                    }
                }
                .padding(14)
            }
            .background(MobilePalette.background)
            .navigationTitle(existing == nil ? Text("添加行批注") : Text("批注讨论"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { submit(resolve: false) } label: {
                        existing == nil ? Text("添加") : Text("回复")
                    }
                    .disabled(trimmedDraft.isEmpty)
                }
            }
            .disabled(!store.canEditComments)
            .onAppear { isEditorFocused = existing == nil }
            .confirmationDialog(
                "确认删除此批注？",
                isPresented: Binding(get: { pendingDeleteID != nil }, set: { if !$0 { pendingDeleteID = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除批注", role: .destructive) {
                    if let id = pendingDeleteID {
                        store.delete(id: id)
                        deleteHaptic += 1
                        pendingDeleteID = nil
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteID = nil }
            }
        }
        .presentationDragIndicator(.visible)
        .sensoryFeedback(.success, trigger: submitHaptic)
        .sensoryFeedback(.warning, trigger: deleteHaptic)
    }

    private var anchorCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: target.anchorLabel)
                .font(MobileType.monoCaptionStrong)
                .foregroundStyle(MobilePalette.accentText)
                .lineLimit(1)
                .truncationMode(.middle)
            if !target.anchorText.isEmpty {
                Text(verbatim: target.anchorText)
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(3)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func thread(_ comment: DiffReviewComment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                MobileDiffCommentStatusBadge(status: comment.status)
                Spacer()
                if comment.status == .resolved {
                    Button("重新打开") { store.reopen(id: comment.id); submitHaptic += 1 }
                        .font(MobileType.captionStrong)
                        .frame(minHeight: MobileMetrics.minTapSize)
                } else {
                    Button("标记已解决") { store.resolve(id: comment.id); submitHaptic += 1 }
                        .font(MobileType.captionStrong)
                        .frame(minHeight: MobileMetrics.minTapSize)
                }
                Button(role: .destructive) {
                    pendingDeleteID = comment.id
                } label: {
                    Image(systemName: "trash")
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("删除批注"))
            }
            Text(verbatim: comment.body)
                .font(MobileType.footnote)
                .foregroundStyle(MobilePalette.text)
                .textSelection(.enabled)
            ForEach(comment.replies) { reply in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: reply.author)
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.muted)
                    Text(verbatim: reply.body)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.text)
                }
                .padding(.leading, 12)
            }
        }
        .padding(12)
        .serverCard()
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(
                text: $draft,
                prompt: existing == nil ? Text("写下需要 Agent 修改的地方…") : Text("回复…"),
                axis: .vertical
            ) {
                Text("批注内容")
            }
                .lineLimit(3...8)
                .font(MobileType.footnote)
                .focused($isEditorFocused)
                .padding(10)
                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if existing != nil {
                Button("回复并标记已解决") { submit(resolve: true) }
                    .font(MobileType.captionStrong)
                    .disabled(trimmedDraft.isEmpty)
            }
        }
    }

    private func submit(resolve: Bool) {
        let body = trimmedDraft
        guard !body.isEmpty else { return }
        if let existing {
            if store.reply(to: existing.id, body: body, resolve: resolve) {
                submitHaptic += 1
                draft = ""
            }
        } else if store.addComment(
            filePath: target.filePath,
            side: target.side,
            line: target.line,
            anchorText: target.anchorText,
            body: body
        ) != nil {
            submitHaptic += 1
            dismiss()
        }
    }
}
