import SwiftUI
import SSHMonCore

/// `[创建 PR…]` sheet: title / base / body / draft, graceful missing or unauthenticated `gh`
/// hints, and an explicit confirmation step before `gh pr create` ever runs.
struct SourceControlPRSheet: View {
    @Bindable var store: SourceControlPanelState

    private var confirmBinding: Binding<Bool> {
        Binding(get: { store.prConfirmationPending }, set: { if !$0 { store.cancelCreatePR() } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull").foregroundStyle(MonitorColor.blue)
                Text(verbatim: "创建 Pull Request").font(.system(size: 14, weight: .semibold))
                Spacer()
                if let branch = store.status?.branch {
                    Text(verbatim: branch)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }

            if let hint = store.ghAvailability.hint, store.ghAvailability != .noPullRequest {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill").foregroundStyle(MonitorColor.copper)
                    Text(verbatim: hint).font(.system(size: 11)).foregroundStyle(MonitorColor.text)
                }
                .padding(8)
                .background(MonitorColor.copper.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            field(label: "标题") {
                TextField(text: $store.prDraft.title) { Text(verbatim: "简要描述本次改动") }
                    .textFieldStyle(.roundedBorder)
            }
            field(label: "目标分支（可选）") {
                TextField(text: $store.prDraft.base) { Text(verbatim: "默认使用仓库默认分支，如 main") }
                    .textFieldStyle(.roundedBorder)
            }
            field(label: "描述") {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $store.prDraft.body)
                        .font(.system(size: 12))
                        .frame(minHeight: 110, maxHeight: 220)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                    if store.prDraft.body.isEmpty {
                        Text(verbatim: "补充改动背景、验证方式与注意事项…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                }
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
            }
            Toggle(isOn: $store.prDraft.isDraft) { Text(verbatim: "创建为草稿 PR（--draft）") }
                .toggleStyle(.checkbox)

            if let error = store.lastError, !error.isEmpty {
                Text(verbatim: error).font(.system(size: 11)).foregroundStyle(MonitorColor.coral).lineLimit(3)
            }

            HStack {
                Text(verbatim: "⌘↩ 提交创建")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                Spacer()
                Button { store.prSheetPresented = false } label: { Text(verbatim: "取消") }
                    .keyboardShortcut(.cancelAction)
                Button { store.requestCreatePR() } label: {
                    HStack(spacing: 4) {
                        if store.isCreatingPR { ProgressView().controlSize(.mini) }
                        Text(verbatim: "创建 PR…")
                    }
                    .foregroundStyle(SettingsPalette.onBlue)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.blue)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(store.prDraft.trimmedTitle.isEmpty || store.isCreatingPR)
            }
        }
        .padding(18)
        .frame(width: 440)
        .confirmationDialog(Text(verbatim: "确认在 GitHub 上创建该 PR？"), isPresented: confirmBinding) {
            Button { Task { @MainActor in await store.confirmCreatePR() } } label: { Text(verbatim: "创建") }
            Button(role: .cancel) { store.cancelCreatePR() } label: { Text(verbatim: "取消") }
        } message: {
            Text(verbatim: "将执行 gh pr create（标题：\(store.prDraft.trimmedTitle)）。此操作会在远端仓库创建 Pull Request。")
        }
    }

    private func field<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            content()
        }
    }
}
