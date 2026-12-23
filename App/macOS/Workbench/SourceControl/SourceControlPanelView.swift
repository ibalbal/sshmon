import SwiftUI
import SSHMonCore
import SSHMonSSHMac

/// Compact Git panel: staged / unstaged / untracked sections with 1-click stage / unstage,
/// commit editor, explicitly confirmed `[推送…]`, and `[创建 PR…]` sheet.
struct SourceControlPanelView: View {
    @Bindable var store: SourceControlPanelState
    var emptyHint: String = "当前节点没有可用的本地 Git 仓库。"

    private var pushAlertBinding: Binding<Bool> {
        Binding(get: { store.pushConfirmationPending }, set: { if !$0 { store.cancelPush() } })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsPalette.divider.frame(height: 0.75)
            if let error = store.lastError, !error.isEmpty {
                messageBanner(error, tint: MonitorColor.coral, icon: "exclamationmark.triangle.fill")
            } else if let notice = store.statusNotice, !notice.isEmpty {
                messageBanner(notice, tint: MonitorColor.mint, icon: "checkmark.circle.fill")
            }
            if store.repoPath == nil {
                placeholder
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let status = store.status {
                            if status.isClean {
                                Text(verbatim: "工作区干净，没有待提交的改动。")
                                    .font(.system(size: 11))
                                    .foregroundStyle(MonitorColor.secondary)
                                    .padding(.vertical, 6)
                            }
                            section(title: "已暂存", items: status.staged, staged: true, bulkTitle: "全部取消暂存") {
                                Task { @MainActor in await store.unstageAll() }
                            }
                            section(title: "更改", items: status.unstaged, staged: false, bulkTitle: "全部暂存") {
                                Task { @MainActor in await store.stageAll() }
                            }
                            section(title: "未跟踪", items: status.untracked, staged: false, bulkTitle: nil, bulk: nil)
                        } else if store.isRefreshing {
                            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                        }
                        commitBox
                        actionRow
                    }
                    .padding(10)
                }
            }
        }
        .task(id: store.repoPath) { await store.refreshStatus() }
        .alert(Text(verbatim: "确认推送到远端？"), isPresented: pushAlertBinding) {
            Button(role: .cancel) { store.cancelPush() } label: { Text(verbatim: "取消") }
            Button { Task { @MainActor in await store.confirmPush() } } label: { Text(verbatim: "推送") }
        } message: {
            Text(verbatim: pushMessage)
        }
        .sheet(isPresented: $store.prSheetPresented) {
            SourceControlPRSheet(store: store)
        }
    }

    private var pushMessage: String {
        guard let status = store.status else { return "将执行 git push origin。" }
        let target = status.upstream ?? "origin/\(status.branch)（将设置 upstream）"
        return "分支 \(status.branch) → \(target)，领先 \(status.ahead) 个提交。此操作会修改远端仓库。"
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(MonitorColor.blue)
            Text(verbatim: store.status?.branch ?? "—")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
            if let status = store.status, status.ahead > 0 || status.behind > 0 {
                Text(verbatim: "↑\(status.ahead) ↓\(status.behind)")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
            }
            if store.status?.hasConflicts == true {
                Text(verbatim: "冲突").font(.system(size: 10, weight: .bold)).foregroundStyle(MonitorColor.coral)
            }
            Spacer()
            Button { Task { @MainActor in await store.refreshStatus() } } label: {
                if store.isRefreshing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.repoPath == nil || store.isRefreshing)
            .help(Text(verbatim: "刷新 git status"))
            .accessibilityLabel(Text(verbatim: "刷新 Git 状态"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.toolbar)
    }

    @ViewBuilder
    private func section(
        title: String,
        items: [GitFileChange],
        staged: Bool,
        bulkTitle: String?,
        bulk: (() -> Void)?
    ) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(verbatim: "\(title) (\(items.count))")
                        .font(.system(size: 10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.secondary)
                    Spacer()
                    if let bulkTitle, let bulk {
                        Button(action: bulk) { Text(verbatim: bulkTitle).font(.system(size: 10.5)) }
                            .buttonStyle(WorkbenchLinkButtonStyle(tint: MonitorColor.blue))
                            .disabled(store.isMutatingIndex)
                    }
                }
                ForEach(items) { change in
                    fileRow(change, staged: staged)
                }
            }
        }
    }

    private func fileRow(_ change: GitFileChange, staged: Bool) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: change.isConflicted ? "!" : change.status.shortCode)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(change.isConflicted ? MonitorColor.coral : (staged ? MonitorColor.mint : MonitorColor.copper))
                .frame(width: 12)
            Text(verbatim: change.path)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 4)
            Button {
                Task { @MainActor in
                    if staged { await store.unstage(change) } else { await store.stage(change) }
                }
            } label: {
                Image(systemName: staged ? "minus.circle" : "plus.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(staged ? MonitorColor.coral : MonitorColor.mint)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .disabled(store.isMutatingIndex)
            .help(Text(verbatim: staged ? "取消暂存" : "暂存"))
            .accessibilityLabel(Text(verbatim: staged ? "取消暂存 \(change.path)" : "暂存 \(change.path)"))
        }
        .padding(.vertical, 2)
    }

    private var commitBox: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: "提交说明").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                Spacer()
                Text(verbatim: "⌘↩ 提交").font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $store.commitMessage)
                    .font(.system(size: 11.5))
                    .frame(minHeight: 54, maxHeight: 120)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                if store.commitMessage.isEmpty {
                    Text(verbatim: "输入简明的 commit message…")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
            }
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
            }
            Button {
                Task { @MainActor in await store.commit() }
            } label: {
                HStack(spacing: 4) {
                    if store.isCommitting { ProgressView().controlSize(.mini) }
                    Text(verbatim: "提交 (\(store.status?.staged.count ?? 0))")
                        .monospacedDigit()
                }
                .foregroundStyle(SettingsPalette.onAccent)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!store.canCommit)
        }
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button { store.requestPush() } label: {
                HStack(spacing: 4) {
                    if store.isPushing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.up.circle") }
                    Text(verbatim: "推送…")
                }
            }
            .disabled(store.isPushing || store.status == nil)
            Button { store.presentPRSheet() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.pull")
                    Text(verbatim: "创建 PR…")
                }
            }
            .disabled(store.isCreatingPR || store.status == nil)
            Spacer()
        }
        .controlSize(.small)
    }

    private func messageBanner(_ text: String, tint: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: icon).font(.system(size: 10))
            Text(verbatim: text).font(.system(size: 11)).lineLimit(3).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.08))
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 24, weight: .light)).foregroundStyle(MonitorColor.secondary)
            Text(verbatim: "Git / PR").font(.system(size: 13, weight: .semibold)).foregroundStyle(MonitorColor.text)
            Text(verbatim: emptyHint).font(.system(size: 11.5)).foregroundStyle(MonitorColor.secondary).multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
