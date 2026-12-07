import SwiftUI
import SSHMonCore

/// Status pill for line-level review comments (`待发送` / `已发给 Agent` / `已解决`).
struct DiffCommentStatusPill: View {
    let status: DiffCommentStatus

    private var label: String {
        switch status {
        case .open: return "待发送"
        case .sentToAgent: return "已发给 Agent"
        case .resolved: return "已解决"
        }
    }

    private var tint: Color {
        switch status {
        case .open: return MonitorColor.copper
        case .sentToAgent: return MonitorColor.blue
        case .resolved: return MonitorColor.mint
        }
    }

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

/// Inline annotation card anchored under a diff line: replies, resolve / reopen, delete,
/// and batch-send selection. `⌘↩` submits a reply, `Esc` cancels.
struct DiffInlineCommentCard: View {
    let comment: DiffReviewComment
    let isSelected: Bool
    let onToggleSelect: () -> Void
    let onReply: (_ body: String, _ resolve: Bool) async -> Bool
    let onSetStatus: (DiffCommentStatus) -> Void
    let onDelete: () -> Void

    @State private var replyDraft = ""
    @State private var isReplying = false
    @State private var isSubmitting = false
    @State private var confirmDelete = false
    @FocusState private var replyFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Text(verbatim: comment.body)
                .font(.system(size: 11.5))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(comment.replies) { reply in
                HStack(alignment: .top, spacing: 5) {
                    Text(verbatim: reply.author)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.secondary)
                    Text(verbatim: reply.body)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 10)
            }
            if isReplying { replyEditor } else { actionRow }
        }
        .padding(6)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected && comment.status == .open ? MonitorColor.blue.opacity(0.6) : SettingsPalette.cardBorder, lineWidth: 0.75)
        }
        .padding(.leading, DiffRowStyle.gutterWidth + 12)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .confirmationDialog(Text(verbatim: "删除这条批注？"), isPresented: $confirmDelete) {
            Button(role: .destructive, action: onDelete) { Text(verbatim: "删除") }
            Button(role: .cancel, action: {}) { Text(verbatim: "取消") }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if comment.status == .open {
                Button(action: onToggleSelect) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 12))
                        .foregroundStyle(isSelected ? MonitorColor.blue : MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(Text(verbatim: "选择 / 取消选择以批量发送给 Agent"))
                .accessibilityLabel(Text(verbatim: isSelected ? "取消选择此批注" : "选择此批注"))
            }
            Text(verbatim: comment.lineAnchorLabel + (comment.side == .old ? " (old)" : ""))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            DiffCommentStatusPill(status: comment.status)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            linkButton("回复") {
                isReplying = true
                replyFocused = true
            }
            if comment.status == .resolved {
                linkButton("重新打开") { onSetStatus(.open) }
            } else {
                linkButton("标记已解决") { onSetStatus(.resolved) }
            }
            Spacer()
            linkButton("删除", tint: MonitorColor.coral) { confirmDelete = true }
        }
    }

    private var replyEditor: some View {
        VStack(alignment: .trailing, spacing: 5) {
            TextEditor(text: $replyDraft)
                .font(.system(size: 11.5))
                .frame(minHeight: 42, maxHeight: 110)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
                .focused($replyFocused)
                .onExitCommand { cancelReply() }
            HStack(spacing: 8) {
                Button { cancelReply() } label: { Text(verbatim: "取消") }
                    .keyboardShortcut(.cancelAction)
                Button { submitReply(resolve: true) } label: { Text(verbatim: "回复并解决") }
                    .disabled(trimmedReply.isEmpty || isSubmitting)
                Button { submitReply(resolve: false) } label: {
                    Text(verbatim: "回复 ⌘↩").foregroundStyle(SettingsPalette.onBlue)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.blue)
                .disabled(trimmedReply.isEmpty || isSubmitting)
            }
            .controlSize(.small)
        }
    }

    private var trimmedReply: String { replyDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func cancelReply() {
        replyDraft = ""
        isReplying = false
    }

    private func submitReply(resolve: Bool) {
        let body = trimmedReply
        guard !body.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        Task { @MainActor in
            let ok = await onReply(body, resolve)
            isSubmitting = false
            if ok { cancelReply() }
        }
    }

    private func linkButton(_ title: String, tint: Color = MonitorColor.blue, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(.system(size: 10.5, weight: .medium))
        }
        .buttonStyle(WorkbenchLinkButtonStyle(tint: tint))
    }
}

/// Composer card for a brand-new inline comment anchored to `anchor`.
struct DiffInlineCommentComposer: View {
    let anchor: DiffCommentAnchor
    let onSubmit: (String) async -> Bool
    let onCancel: () -> Void

    @State private var draft = ""
    @State private var isSubmitting = false
    @FocusState private var focused: Bool

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "\(anchor.filePath):\(anchor.line)\(anchor.side == .old ? " (old)" : "")")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            TextEditor(text: $draft)
                .font(.system(size: 11.5))
                .frame(minHeight: 48, maxHeight: 140)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
                .focused($focused)
                .onExitCommand(perform: onCancel)
            HStack(spacing: 8) {
                Text(verbatim: "⌘↩ 保存 · Esc 取消")
                    .font(.system(size: 10))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                Spacer()
                Button(action: onCancel) { Text(verbatim: "取消") }
                    .keyboardShortcut(.cancelAction)
                Button { submit() } label: {
                    Text(verbatim: "添加批注").foregroundStyle(SettingsPalette.onBlue)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.blue)
                .disabled(trimmed.isEmpty || isSubmitting)
            }
            .controlSize(.small)
        }
        .padding(6)
        .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MonitorColor.blue.opacity(0.55), lineWidth: 1)
        }
        .padding(.leading, DiffRowStyle.gutterWidth + 12)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .onAppear { focused = true }
    }

    private func submit() {
        let body = trimmed
        guard !body.isEmpty, !isSubmitting else { return }
        isSubmitting = true
        Task { @MainActor in
            let ok = await onSubmit(body)
            isSubmitting = false
            if ok { draft = "" }
        }
    }
}
