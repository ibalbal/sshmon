import SSHMonCore
import SwiftUI

/// Sleek `36pt` bottom instruction bar docked directly above the `26pt` status bar inside `Bot` stage.
/// Default visible, toggleable/focusable via `⌘K` and collapse chevron `⌄`.
struct WorkbenchBotInstructionBar: View {
    let bot: WorkbenchBot
    let globalDefaults: GlobalAutonomyDefaults
    let focusRevision: Int
    let onSend: (String) -> Void
    let onChangeApprovalMode: (ApprovalMode?) -> Void
    let onChangeQuotaStrategy: (QuotaExhaustedStrategy?) -> Void
    let onChangePreferredEngine: (String) -> Void
    let onCollapse: () -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var effective: EffectiveSessionPolicy {
        bot.effectivePolicy(defaults: globalDefaults)
    }

    private var placeholderText: String {
        bot.goal.isEmpty
            ? "一句话让 Bot 在目标机器干活…"
            : "追加指令或调整要求… (⌘K)"
    }

    private var approvalPillTitle: String {
        switch effective.approvalMode {
        case .balanced: return "需审批"
        case .autonomous: return "放手跑"
        case .strict: return "严格"
        }
    }

    private var approvalPillTint: Color {
        switch effective.approvalMode {
        case .balanced: return MonitorColor.secondary
        case .autonomous: return MonitorColor.mint
        case .strict: return MonitorColor.copper
        }
    }

    private var quotaPillTitle: String {
        switch effective.quotaStrategy {
        case .sameEngineResume: return "同引擎续跑"
        case .failoverChain: return "切备用引擎"
        case .manual: return "暂不续跑"
        }
    }

    private var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(bot.status == .working ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                .accessibilityHidden(true)

            TextField(
                "",
                text: $draft,
                prompt: Text(placeholderText).foregroundStyle(AirTTYPalette.Ink.tertiary)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(MonitorColor.text)
            .focused($isFocused)
            .onSubmit(submit)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("向 \(bot.name) 发送指令")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    approvalPicker
                    quotaPicker
                }
                approvalPicker
                EmptyView()
            }
            .fixedSize(horizontal: true, vertical: false)

            Button(action: submit) {
                HStack(spacing: 3) {
                    Text("发送")
                        .font(.system(size: 11, weight: .semibold))
                    Text(verbatim: "↩")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(canSubmit
                    ? (controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                    : MonitorColor.secondary.opacity(0.72))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(canSubmit ? MonitorColor.mint : AirTTYPalette.Surface.subtleFill)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .help("发送指令给当前 Bot (↩)")
            .accessibilityLabel("发送指令")

            Button(action: onCollapse) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 22, minHeight: 22))
            .help("收起指令栏（⌘K 重新唤出）")
            .accessibilityLabel("收起 Bot 指令栏")
        }
        .padding(.horizontal, 10)
        .frame(height: WorkbenchLayoutMetrics.botInstructionBarHeight)
        .background(AirTTYPalette.Surface.headerBar)
        .overlay(alignment: .top) {
            AirTTYPalette.Border.divider.frame(height: 0.75)
        }
        .onChange(of: focusRevision) { _, _ in
            isFocused = true
        }
    }

    private var approvalPicker: some View {
        Menu {
            approvalItem("跟随默认", mode: nil)
            Divider()
            approvalItem("需要审批 (推荐)", mode: .balanced)
            approvalItem("放手跑 (仅拦高危)", mode: .autonomous)
            approvalItem("严格模式", mode: .strict)
        } label: {
            compactPickerChip(
                text: approvalPillTitle,
                tint: approvalPillTint,
                isOverridden: bot.policy.approvalMode != nil
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("当前 Bot 执行权限（Tier C 高危操作始终强制确认）")
        .accessibilityLabel("当前 Bot 执行权限：\(approvalPillTitle)")
    }

    private var quotaPicker: some View {
        Menu {
            Section("额度耗尽策略") {
                quotaItem("跟随默认", strategy: nil)
                quotaItem("同引擎到点自动续跑", strategy: .sameEngineResume)
                quotaItem("自动切备用引擎", strategy: .failoverChain)
                quotaItem("暂不续跑 (手动)", strategy: .manual)
            }
            Divider()
            Section("执行引擎") {
                ForEach(WorkbenchBot.supportedEngines, id: \.self) { engine in
                    Button {
                        onChangePreferredEngine(engine)
                    } label: {
                        HStack {
                            Text(verbatim: WorkbenchBot.engineDisplayName(engine))
                            if bot.activeEngine == engine {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            compactPickerChip(
                text: quotaPillTitle,
                tint: MonitorColor.secondary,
                isOverridden: bot.policy.quotaStrategy != nil
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("当前 Bot 额度耗尽策略与执行引擎")
        .accessibilityLabel("当前 Bot 额度策略：\(quotaPillTitle)")
    }

    private func compactPickerChip(text: String, tint: Color, isOverridden: Bool) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: text)
                .font(.system(size: 10.5, weight: isOverridden ? .semibold : .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
        }
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isOverridden ? tint.opacity(0.11) : AirTTYPalette.Surface.subtleFill)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.65)
        }
    }

    private func approvalItem(_ title: String, mode: ApprovalMode?) -> some View {
        Button { onChangeApprovalMode(mode) } label: {
            HStack { Text(verbatim: title); if bot.policy.approvalMode == mode { Image(systemName: "checkmark") } }
        }
    }

    private func quotaItem(_ title: String, strategy: QuotaExhaustedStrategy?) -> some View {
        Button { onChangeQuotaStrategy(strategy) } label: {
            HStack { Text(verbatim: title); if bot.policy.quotaStrategy == strategy { Image(systemName: "checkmark") } }
        }
    }

    private func submit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draft = ""
        onSend(trimmed)
    }
}

/// Optional `36pt` inline bar in pure `终端` view (`hidden` by default; toggled via `⌘K` or pinned via `📌`).
/// Summons a new `Bot` scoped to the active terminal's node and working directory.
struct WorkbenchTerminalSummonBar: View {
    let nodeName: String
    let workingDirectory: String
    let isPinned: Bool
    let focusRevision: Int
    let onSummon: (String) -> Void
    let onTogglePin: () -> Void
    let onDismiss: () -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var controlActiveState

    private var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var contextLabel: String {
        let dir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nodeName : "\(nodeName) · \(dir)"
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .accessibilityHidden(true)

            TextField(
                "",
                text: $draft,
                prompt: Text("一句话召唤 Bot 接手当前目录… (⌘K)").foregroundStyle(AirTTYPalette.Ink.tertiary)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(MonitorColor.text)
            .focused($isFocused)
            .onSubmit(submit)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("召唤 Bot 接手当前目录")

            Text(verbatim: contextLabel)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 230, alignment: .trailing)

            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isPinned ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 24, minHeight: 24))
            .help(isPinned ? "取消固定（恢复纯终端默认隐藏）" : "在纯终端底部常驻显示召唤栏")
            .accessibilityLabel(isPinned ? "取消固定召唤栏" : "固定召唤栏")

            Button(action: submit) {
                Text("召唤 ↩")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(canSubmit
                        ? (controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                        : AirTTYPalette.Ink.tertiary)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(canSubmit ? MonitorColor.mint : AirTTYPalette.Surface.subtleFill)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
            .accessibilityLabel("召唤 Bot")

            if !isPinned {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 22, minHeight: 22))
                .help("关闭召唤栏 (⌘K)")
                .accessibilityLabel("关闭召唤栏")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: WorkbenchLayoutMetrics.botInstructionBarHeight)
        .background(AirTTYPalette.Surface.headerBar)
        .overlay(alignment: .top) {
            AirTTYPalette.Border.divider.frame(height: 0.75)
        }
        .onAppear {
            if !isPinned { isFocused = true }
        }
        .onChange(of: focusRevision) { _, _ in
            isFocused = true
        }
    }

    private func submit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draft = ""
        onSummon(trimmed)
    }
}
