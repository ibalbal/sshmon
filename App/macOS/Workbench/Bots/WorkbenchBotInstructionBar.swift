import AppKit
import SSHMonCore
import SwiftUI

/// Multi-line auto-sizing bottom composer (`1...5` lines, `↩` sends, `⇧↩` newline, IME-safe)
/// for the Bot main `对话` view, featuring a live `[停止]` button during `BotCLIRunner` turns and
/// compact pickers for all 6 engine entries (`auto` + 5 CLIs w/ installed status), approval, and quota policy.
struct WorkbenchBotInstructionBar: View {
    let bot: WorkbenchBot
    let primaryNodeName: String
    let detectedCLIs: [DetectedAgentCLI]
    let globalDefaults: GlobalAutonomyDefaults
    let isRunningTurn: Bool
    let focusRevision: Int
    let onSend: (String) -> Void
    let onStop: () -> Void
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
        bot.messages.isEmpty
            ? "向 \(bot.name) 发消息（将在 \(primaryNodeName) 以 CLI 对话执行）…  ↩ 发送 / ⇧↩ 换行"
            : "继续对话或追加子任务…  (⌘K)"
    }

    private var engineShortLabel: String {
        bot.activeEngine == "agy" ? "Antigravity" : WorkbenchBot.engineDisplayName(bot.activeEngine)
    }

    private var isSelectedEngineInstalled: Bool {
        if bot.activeEngine == "auto" {
            return detectedCLIs.contains(where: \.isInstalled)
        }
        return detectedCLIs.first(where: { $0.engine == bot.activeEngine })?.isInstalled ?? false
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
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    "",
                    text: $draft,
                    prompt: Text(placeholderText).foregroundStyle(AirTTYPalette.Ink.tertiary),
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...5)
                .foregroundStyle(MonitorColor.text)
                .focused($isFocused)
                .onKeyPress(keys: [.return]) { press in
                    if let client = NSApp.keyWindow?.firstResponder as? NSTextInputClient,
                       client.hasMarkedText() {
                        return .ignored
                    }
                    if press.modifiers.contains(.shift) {
                        draft.append("\n")
                        return .handled
                    }
                    if canSubmit {
                        submit()
                    }
                    return .handled
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(isFocused ? MonitorColor.mint.opacity(0.55) : SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
                .accessibilityLabel("向 \(bot.name) 发送对话消息")

                if isRunningTurn {
                    Button(action: onStop) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("停止")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(MonitorColor.coral)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(MonitorColor.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(MonitorColor.coral.opacity(0.45), lineWidth: 0.75)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("停止当前正在流式执行的 CLI 轮次")
                    .accessibilityLabel("停止执行")
                }

                Button(action: submit) {
                    HStack(spacing: 3) {
                        Text("发送")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(verbatim: "↩")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(canSubmit
                        ? (controlActiveState == .key ? AirTTYPalette.Ink.onAccent : MonitorColor.text)
                        : MonitorColor.secondary.opacity(0.72))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(canSubmit ? MonitorColor.mint : AirTTYPalette.Surface.subtleFill)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .help("发送消息给 \(bot.name) (↩ 发送，⇧↩ 换行)")
                .accessibilityLabel("发送消息")
            }

            HStack(spacing: 5) {
                enginePicker
                approvalPicker
                quotaPicker
                Spacer(minLength: 4)
                Text(verbatim: "⇧↩ 换行")
                    .font(.system(size: 10))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                Button(action: onCollapse) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 4, minWidth: 22, minHeight: 20))
                .help("收起输入框（⌘K 重新唤出）")
                .accessibilityLabel("收起输入框")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AirTTYPalette.Surface.headerBar)
        .overlay(alignment: .top) {
            AirTTYPalette.Border.divider.frame(height: 0.75)
        }
        .onChange(of: focusRevision) { _, _ in
            isFocused = true
        }
    }

    private var enginePicker: some View {
        Menu {
            ForEach(WorkbenchBot.supportedEngines, id: \.self) { engine in
                let info = detectedCLIs.first(where: { $0.engine == engine })
                let label: String = {
                    let base = engine == "agy" ? "Antigravity (agy)" : WorkbenchBot.engineDisplayName(engine)
                    if engine == "auto" { return "自动（优先已安装）" }
                    if let info, info.isInstalled {
                        return info.version.map { "● \(base)  \($0)" } ?? "● \(base)"
                    }
                    return detectedCLIs.isEmpty ? base : "○ \(base)（未检测到）"
                }()
                Button { onChangePreferredEngine(engine) } label: {
                    HStack {
                        Text(verbatim: label)
                        if bot.activeEngine == engine { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(isSelectedEngineInstalled ? MonitorColor.mint : AirTTYPalette.Ink.tertiary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(verbatim: engineShortLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(AirTTYPalette.Surface.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.65)
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("选择主节点 \(primaryNodeName) 上使用的 AI 引擎（绿点表示已安装）")
        .accessibilityLabel("执行引擎：\(engineShortLabel)")
    }

    private var approvalPicker: some View {
        Menu {
            approvalItem("跟随默认", mode: nil)
            Divider()
            approvalItem("需要审批 (推荐)", mode: .balanced)
            approvalItem("放手跑 (仅拦高危)", mode: .autonomous)
            approvalItem("严格模式", mode: .strict)
        } label: {
            compactPickerChip(text: approvalPillTitle, tint: approvalPillTint, isOverridden: bot.policy.approvalMode != nil)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("当前 Bot 执行权限（Tier C 高危操作始终强制确认）")
    }

    private var quotaPicker: some View {
        Menu {
            quotaItem("跟随默认", strategy: nil)
            Divider()
            quotaItem("同引擎到点自动续跑", strategy: .sameEngineResume)
            quotaItem("自动切备用引擎", strategy: .failoverChain)
            quotaItem("暂不续跑 (手动)", strategy: .manual)
        } label: {
            compactPickerChip(text: quotaPillTitle, tint: MonitorColor.secondary, isOverridden: bot.policy.quotaStrategy != nil)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("当前 Bot 额度耗尽策略")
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
        .frame(height: 22)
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
