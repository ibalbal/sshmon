import SwiftUI
import SSHMonCore

/// Read-only AIOps bots & triggers surface (`Cron` / `GitHub Webhook` / `Sentry Webhook` / `Alert`).
/// Enforces dual gate: `NodeSelfPolicy.AllowReadOnlyTriageAgent` + `AIOpsReadOnlyCommandValidator`.
/// Displays flat `SOUL.md` / `MEMORY.md` viewer/editor and structured `AIOpsDiagnosticCardView` feed.
struct AIOpsBotsView: View {
    @Bindable var store: OrchestrationWorkbenchStore
    var focusTriggersOnly = false

    @State private var targetNodeID = "staging-arm-03"
    @State private var showPersonaEditor = false

    private var isCommandValid: Bool {
        if case .success = store.manualCommandValidation { return true }
        return false
    }

    private var validationFeedback: String {
        switch store.manualCommandValidation {
        case let .success(argv):
            return "只读白名单通过：\(argv.joined(separator: " "))"
        case let .failure(error):
            return WorkbenchDAGStatusPalette.describeValidationError(error)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    policyLockBanner
                    botsListSection
                    if !focusTriggersOnly {
                        manualTriageCard
                        personaMemorySection
                    }
                }
                .padding(14)
            }
            .frame(minWidth: 370, maxWidth: focusTriggersOnly ? .infinity : 440)

            if !focusTriggersOnly {
                SettingsPalette.divider.frame(width: 0.75)
                diagnosticFeedColumn
            }
        }
        .alert(
            Text(verbatim: "Ed25519 审批后粘贴修复命令"),
            isPresented: Binding(
                get: { store.pendingFixApproval != nil },
                set: { if !$0 { store.pendingFixApproval = nil } }
            ),
            presenting: store.pendingFixApproval
        ) { draft in
            Button(role: .cancel) { store.pendingFixApproval = nil } label: { Text(verbatim: "取消") }
            Button {
                Task { _ = await store.confirmAndPastePendingFix(draft) }
            } label: { Text(verbatim: "签名并粘贴到终端") }
        } message: { draft in
            Text(verbatim: "将对以下已净化命令执行 Ed25519 签名确认，并以安全方式粘贴到终端（不会自动按下回车执行）：\n\n$ \(draft.sanitizedCommand)\n\n节点：@\(draft.nodeId)")
        }
        .onAppear {
            if let firstNode = store.rankedScores.first?.nodeId, !firstNode.isEmpty {
                targetNodeID = firstNode
            }
        }
    }

    private var policyLockBanner: some View {
        let allowed = store.allowReadOnlyTriageAgent
        let tint = allowed ? MonitorColor.mint : MonitorColor.copper
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: allowed ? "checkmark.shield.fill" : "lock.shield.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: allowed
                     ? "已授权只读巡检 (AllowReadOnlyTriageAgent = true)"
                     : "权限锁已关闭 (403 Fail-Closed)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(verbatim: allowed
                     ? "目标节点仅允许白名单只读命令，单次上限 8 轮 / 90s；任何修复命令均需 Ed25519 审批。"
                     : "目标节点需签名开启 NodeSelfPolicy.AllowReadOnlyTriageAgent 后方可派发只读 Agent 排查，否则守护进程固定返回 403。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
            }
            Spacer(minLength: 4)
            if store.isDemo {
                Toggle("", isOn: $store.allowReadOnlyTriageAgent)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .help(Text(verbatim: "演示模式切换只读巡检策略开关"))
            } else if let openSettings = store.onOpenMeshPolicySettings {
                Button("策略设置…", action: openSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(tint.opacity(0.38), lineWidth: 0.85)
        }
    }

    private var botsListSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: "触发器与 Bot 配置（自动触发默认关闭）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Spacer()
                Text(verbatim: "\(store.bots.count) 个")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }

            if store.bots.isEmpty {
                Text(verbatim: store.isMASBuild ? "MAS 沙盒版暂不托管守护进程 Bot。" : "尚未配置只读 AIOps Bot。")
                    .font(.system(size: 11))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .modifier(WorkbenchSolidCard(cornerRadius: 10))
            } else {
                ForEach(store.bots) { bot in
                    botRow(bot)
                }
            }
        }
    }

    private func botRow(_ bot: AIOpsBotConfig) -> some View {
        let selected = store.selectedBotID == bot.id
        let cooldownMin = max(1, bot.triageCooldownSec / 60)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: WorkbenchDAGStatusPalette.triggerKindSymbol(bot.triggerKind))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(bot.autoTriggerEnabled ? MonitorColor.blue : MonitorColor.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: bot.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    Text(verbatim: bot.cronExpression.map { "\(WorkbenchDAGStatusPalette.triggerKindLabel(bot.triggerKind)) · \($0)" }
                         ?? WorkbenchDAGStatusPalette.triggerKindLabel(bot.triggerKind))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }

                Spacer()

                Toggle(
                    isOn: Binding(
                        get: { bot.autoTriggerEnabled },
                        set: { next in Task { await store.toggleBotAutoTrigger(botID: bot.id, enabled: next) } }
                    )
                ) {
                    Text(verbatim: bot.autoTriggerEnabled ? "自动触发" : "手动")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(bot.autoTriggerEnabled ? MonitorColor.blue : MonitorColor.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(store.isMASBuild)
            }

            HStack(spacing: 6) {
                metaPill("\(cooldownMin)m 冷却", tint: MonitorColor.secondary)
                metaPill("日预算 \(bot.dailyBudget)", tint: MonitorColor.blue)
                metaPill("≤\(bot.maxToolRounds)轮 / \(bot.maxDurationSec)s", tint: MonitorColor.mint)
                metaPill(bot.outboundChannel.rawValue, tint: MonitorColor.secondary)
            }
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(
            cornerRadius: 11,
            borderColor: selected ? MonitorColor.blue.opacity(0.55) : SettingsPalette.cardBorder
        ))
        .contentShape(Rectangle())
        .onTapGesture { store.selectedBotID = bot.id }
    }

    private var manualTriageCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "手动派发只读 Agent 排查")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            HStack(spacing: 8) {
                TextField("目标节点 (如 staging-arm-03)", text: $targetNodeID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 150)

                TextField("只读命令 (如 df -h / ps aux / journalctl -n 50 --no-pager)", text: $store.manualCommandDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
            }

            HStack(spacing: 5) {
                Image(systemName: isCommandValid ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.system(size: 10.5))
                Text(verbatim: validationFeedback)
                    .font(.system(size: 10.5))
                    .lineLimit(2)
            }
            .foregroundStyle(isCommandValid ? MonitorColor.mint : MonitorColor.coral)

            HStack {
                Text(verbatim: "禁止 ps ef、链式符 && / | / ; 及任何写入命令")
                    .font(.system(size: 10))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                Spacer()
                Button {
                    let bot = store.bots.first { $0.id == store.selectedBotID }
                    Task {
                        _ = await store.triggerManualTriage(bot: bot, nodeId: targetNodeID)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if store.isRunningTriage { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "stethoscope") }
                        Text(verbatim: "派只读 Agent 排查")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.small)
                .disabled(!store.allowReadOnlyTriageAgent || !isCommandValid || store.isRunningTriage || store.isMASBuild)
            }
        }
        .padding(11)
        .modifier(WorkbenchSolidCard(cornerRadius: 12))
    }

    private var personaMemorySection: some View {
        DisclosureGroup(isExpanded: $showPersonaEditor) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "平面文件上限 64 KiB，仅保存脱敏基线与排查守则，请勿写入密钥或 Token。")
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.copper)
                HStack {
                    Text(verbatim: "SOUL.md").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                    Spacer()
                    Text(verbatim: "\(store.soulMarkdown.utf8.count) / 65536 B").font(.system(size: 10, design: .monospaced)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
                }
                TextEditor(text: $store.soulMarkdown)
                    .font(.system(size: 11, design: .monospaced)).frame(height: 76).scrollContentBackground(.hidden).padding(6)
                    .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75) }
                HStack {
                    Text(verbatim: "MEMORY.md（只读脱敏摘要）").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                    Spacer()
                    Text(verbatim: "\(store.memoryMarkdown.utf8.count) / 65536 B").font(.system(size: 10, design: .monospaced)).monospacedDigit().foregroundStyle(SettingsPalette.tertiaryText)
                }
                ScrollView(.vertical) {
                    Text(verbatim: store.memoryMarkdown).font(.system(size: 11, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(height: 76).padding(6)
                .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
            }
            .padding(.top, 6)
        } label: {
            Label("SOUL.md / MEMORY.md 平面记忆（脱敏）", systemImage: "doc.plaintext")
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(MonitorColor.text)
        }
        .padding(10).modifier(WorkbenchSolidCard(cornerRadius: 11))
    }

    private var diagnosticFeedColumn: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: "结构化诊断卡 (\(store.diagnosticCards.count))")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(MonitorColor.text)
                    Spacer()
                }
                if store.diagnosticCards.isEmpty {
                    Text(verbatim: "尚无只读巡检报告。开启节点 AllowReadOnlyTriageAgent 后可在左侧手动派发排查。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                        .modifier(WorkbenchSolidCard(cornerRadius: 12))
                } else {
                    ForEach(store.diagnosticCards) { card in
                        AIOpsDiagnosticCardView(card: card) { fix in
                            store.requestFixCommandApproval(card: card, suggestion: fix)
                        }
                    }
                }
            }
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsPalette.canvas)
    }

    private func metaPill(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium, design: .monospaced)).monospacedDigit()
            .foregroundStyle(tint).padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
    }
}
