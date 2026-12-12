import SwiftUI

/// Single compact `Autopilot Lite` plan card displaying parallel/serial execution waves,
/// target node tier badges (`This Mac` / `T1 SSH` / `T2 SMLD` / `T3 Mesh`), retry cap,
/// and `[1 键启动]` / `[编辑]` / `[取消]` controls.
struct AutopilotPlanCardView: View {
    @Bindable var store: AutopilotWorkbenchStore
    let plan: AutopilotPlanDraft

    private var isRunning: Bool { store.phase == .running }
    private var outerRadius: CGFloat { 16 }
    private var innerRadius: CGFloat { WorkbenchMotion.concentricRadius(outer: outerRadius, padding: 8, minimum: 6) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            SettingsPalette.divider.frame(height: 0.75)
            wavesSection
            if store.isEditingPlan {
                editOptionsRow
            }
            SettingsPalette.divider.frame(height: 0.75)
            footer
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: outerRadius))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: plan.isSimple ? "bolt.fill" : "point.3.connected.trianglepath.dotted")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
                .frame(width: 26, height: 26)
                .background(MonitorColor.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Autopilot 执行计划")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                    badge(
                        plan.isSimple
                            ? "简单任务"
                            : "\(plan.waves.count) 波次 · \(plan.subtasks.count) 子任务",
                        tint: plan.isSimple ? MonitorColor.mint : MonitorColor.blue
                    )
                    if plan.autoStartMulti && !plan.isSimple {
                        badge("免确认自动启动", tint: MonitorColor.copper)
                    }
                }
                Text(plan.goal)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                nodeTierBadge(label: plan.targetNodeLabel, tier: plan.targetNodeTier)
                HStack(spacing: 3) {
                    Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                        .font(.system(size: 10))
                    Text("自愈上限 ≤ \(plan.maxRetries) 次")
                        .monospacedDigit()
                }
                .font(.system(size: 10))
                .foregroundStyle(store.retryBudgetExhausted ? MonitorColor.coral : MonitorColor.secondary)
            }
        }
    }

    private var wavesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(plan.waves) { wave in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("Wave \(wave.waveIndex)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                        badge(
                            wave.isParallel ? "并行" : "串行",
                            tint: wave.isParallel ? MonitorColor.mint : MonitorColor.secondary
                        )
                        Spacer()
                    }
                    VStack(spacing: 4) {
                        ForEach(wave.items) { item in
                            subtaskRow(item)
                        }
                    }
                }
            }
        }
    }

    private func subtaskRow(_ item: AutopilotSubtaskItem) -> some View {
        HStack(spacing: 7) {
            Image(systemName: item.status.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(statusTint(item.status))
                .frame(width: 14)

            if store.isEditingPlan {
                TextField(
                    "子任务标题",
                    text: Binding(
                        get: { item.title },
                        set: { store.updateSubtaskTitle(id: item.id, title: $0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            } else {
                Text(item.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if !item.dependsOn.isEmpty {
                Text("依赖 \(item.dependsOn.joined(separator: ", "))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)
            }

            if item.retryCount > 0 {
                badge("重试 \(item.retryCount)/\(item.maxRetries)", tint: MonitorColor.copper)
            }

            nodeTierBadge(label: item.targetNodeLabel, tier: item.targetNodeTier)

            if store.isEditingPlan {
                Menu(item.agentKind.shortName) {
                    ForEach(RaceSlotConfig.supportedAgents, id: \.self) { agent in
                        Button(agent.displayName) {
                            store.updateSubtaskAgent(id: item.id, agent: agent)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .fixedSize()

                if plan.subtasks.count > 1 {
                    Button {
                        store.removeSubtask(id: item.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.coral)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("移除此子任务")
                    .accessibilityLabel("移除子任务 \(item.title)")
                }
            } else {
                Text(item.agentKind.shortName)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.65)
        }
    }

    private var editOptionsRow: some View {
        HStack(spacing: 14) {
            Stepper(
                value: Binding(
                    get: { store.maxRetries },
                    set: { store.updateMaxRetries($0) }
                ),
                in: AutopilotPlanDraft.retryRange
            ) {
                Text("自愈重试上限：\(store.maxRetries) 次")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.text)
            }
            .controlSize(.small)

            Toggle(
                "多模块免点计划卡直跑",
                isOn: Binding(
                    get: { store.autoStartMulti },
                    set: { store.updateAutoStartMulti($0) }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .foregroundStyle(MonitorColor.secondary)

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let digest = plan.approvedDigest, !digest.isEmpty {
                Label("SHA \(digest.prefix(8))", systemImage: "checkmark.shield")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(MonitorColor.mint)
            } else {
                Text("上游摘要 + diff 指针 + 测试输出自动交接下游")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("取消") {
                Task { await store.cancelRun() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(store.isEditingPlan ? "完成编辑" : "编辑") {
                store.isEditingPlan.toggle()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isRunning)

            Button {
                Task { _ = await store.approveAndStart() }
            } label: {
                Label(isRunning ? "运行中…" : "1 键启动", systemImage: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SettingsPalette.onAccent)
            }
            .buttonStyle(.borderedProminent)
            .tint(MonitorColor.mint)
            .controlSize(.small)
            .disabled(isRunning)
        }
    }

    private func nodeTierBadge(label: String, tier: WorkbenchNodeTier?) -> some View {
        let tint: Color = tier.map(WorkbenchTierPalette.tint(for:)) ?? MonitorColor.mint
        let text = tier.map { $0 == .local ? "This Mac" : "\(label) · \($0.badgeLabel)" } ?? label
        return HStack(spacing: 3) {
            Image(systemName: tier?.symbolName ?? "wand.and.stars")
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.13), in: Capsule())
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func statusTint(_ status: AutopilotSubtaskStatus) -> Color {
        switch status {
        case .pending, .cancelled: return MonitorColor.secondary
        case .running: return MonitorColor.blue
        case .retrying, .waitingApproval: return MonitorColor.copper
        case .passed: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        }
    }
}

extension WorkbenchTierPalette {
    static func tint(for tier: WorkbenchNodeTier) -> Color {
        switch tier {
        case .local: return SettingsPalette.tierLocalIndigo
        case .tier1SSH: return MonitorColor.secondary
        case .tier2SMLD: return SettingsPalette.tier2Teal
        case .tier3Mesh: return MonitorColor.mint
        }
    }
}
