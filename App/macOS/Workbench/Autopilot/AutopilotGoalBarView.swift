import SwiftUI

/// Sleek one-sentence `Autopilot Lite` goal input bar aligned with the macOS Workbench topbar
/// and `⌘T` launcher aesthetic (`--on <node|auto>`, simple auto-run indicator, `[规划]/[运行]/[竞赛 2-4]`).
struct AutopilotGoalBarView: View {
    @Bindable var store: AutopilotWorkbenchStore
    let nodes: [WorkbenchNodeItem]

    @FocusState private var isFieldFocused: Bool

    private var showSimpleAutoRunHint: Bool {
        !store.trimmedGoal.isEmpty && store.looksSimpleGoal && store.autoStartSimple && store.mode != .race
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                inputArea
                nodePickerPill
                modePill
                submitButton
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .modifier(WorkbenchGlassSurface(cornerRadius: 11, tint: isFieldFocused ? MonitorColor.mint.opacity(0.18) : nil))

            if store.mode == .race {
                racePresetStrip
            }

            if let error = store.lastError, !error.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                    Text(error)
                        .font(.system(size: 11))
                }
                .foregroundStyle(MonitorColor.coral)
                .padding(.horizontal, 6)
            } else if let notice = store.statusNotice, !notice.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10))
                    Text(notice)
                        .font(.system(size: 11))
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 6)
            }
        }
    }

    private var inputArea: some View {
        HStack(spacing: 7) {
            Image(systemName: store.mode == .race ? "flag.2.crossed.fill" : "sparkles")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(store.mode == .race ? MonitorColor.blue : MonitorColor.mint)

            TextField(
                store.mode == .race
                    ? "输入同题竞赛 Prompt（扇出至 \(store.raceSlots.count) 个窗格）…"
                    : "一句话目标：自动规划、建 Worktree、交接摘要并验收…",
                text: $store.goalDraft
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(MonitorColor.text)
            .focused($isFieldFocused)
            .onSubmit { triggerSubmit() }

            if showSimpleAutoRunHint {
                HStack(spacing: 3) {
                    Circle().fill(MonitorColor.mint).frame(width: 5, height: 5)
                    Text("简单直跑")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(MonitorColor.mint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(MonitorColor.mint.opacity(0.13), in: Capsule())
                .help("单点任务将在提交后跳过计划卡直接启动")
            }

            if !store.goalDraft.isEmpty {
                Button {
                    store.goalDraft = ""
                    store.lastError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空目标")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isFieldFocused ? MonitorColor.mint.opacity(0.55) : SettingsPalette.fieldBorder,
                    lineWidth: 0.75
                )
        }
    }

    private var nodePickerPill: some View {
        Menu {
            Button {
                store.targetSelection = .auto
            } label: {
                Label("自动选点 (auto)", systemImage: "wand.and.stars")
            }
            if !nodes.isEmpty {
                Divider()
                ForEach(nodes) { node in
                    Button {
                        store.targetSelection = .node(id: node.id, name: node.name, tier: node.tier)
                    } label: {
                        Label("\(node.name) · \(node.tier.badgeLabel)", systemImage: node.tier.symbolName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: store.targetSelection.symbolName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(store.targetSelection == .auto ? MonitorColor.mint : MonitorColor.secondary)
                Text(store.targetSelection.pillLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5))
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .background(SettingsPalette.elevatedControl, in: Capsule())
            .overlay {
                Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("选择目标执行节点（--on <node|auto>）")
    }

    private var modePill: some View {
        HStack(spacing: 2) {
            ForEach(AutopilotLaunchMode.allCases) { candidate in
                let active = store.mode == candidate
                Button {
                    store.mode = candidate
                    store.lastError = nil
                } label: {
                    Text(candidate.title)
                        .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            active ? SettingsPalette.segmentThumb : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(SettingsPalette.subtleFill, in: Capsule())
        .overlay {
            Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private var submitButton: some View {
        Button(action: triggerSubmit) {
            if store.phase == .planning {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 48, height: 18)
            } else {
                Label(submitTitle, systemImage: store.mode.symbolName)
                    .font(.system(size: 11, weight: .semibold))
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(store.mode == .race ? MonitorColor.blue : MonitorColor.mint)
        .controlSize(.small)
        .disabled(!store.canSubmit)
    }

    private var submitTitle: String {
        switch store.mode {
        case .plan: return showSimpleAutoRunHint ? "直跑" : "规划"
        case .run: return "运行"
        case .race: return "开赛"
        }
    }

    private var racePresetStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("竞赛窗格")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.secondary)
                ForEach(RaceFanoutConfig.minSlots...RaceFanoutConfig.maxSlots, id: \.self) { count in
                    let active = store.raceSlots.count == count
                    Button("\(count) 路") {
                        store.setRaceSlotCount(count, nodes: nodes)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? MonitorColor.blue : MonitorColor.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(active ? MonitorColor.blue.opacity(0.14) : SettingsPalette.subtleFill, in: Capsule())
                }
                Spacer()
                Toggle("⌥⌘I 同步广播输入", isOn: $store.raceBroadcastEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
            }

            HStack(spacing: 6) {
                ForEach(Array(store.raceSlots.enumerated()), id: \.element.id) { idx, slot in
                    HStack(spacing: 4) {
                        Text("#\(idx + 1)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                        Menu(slot.nodeLabel) {
                            ForEach(nodes) { node in
                                Button("\(node.name) · \(node.tier.badgeLabel)") {
                                    store.updateRaceSlot(id: slot.id, node: node)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .font(.system(size: 10.5, weight: .medium))

                        Text("·").foregroundStyle(SettingsPalette.tertiaryText)

                        Menu(slot.agentKind.shortName) {
                            ForEach(RaceSlotConfig.supportedAgents, id: \.self) { agent in
                                Button(agent.displayName) {
                                    store.updateRaceSlot(id: slot.id, agentKind: agent)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .font(.system(size: 10.5, weight: .semibold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(SettingsPalette.card.opacity(0.85), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
        }
    }

    private func triggerSubmit() {
        guard store.canSubmit else { return }
        Task { await store.submitGoal(nodes: nodes) }
    }
}

/// Shared macOS 15+ / 26 Liquid Glass container chrome aligned with existing Workbench surfaces.
struct WorkbenchGlassSurface: ViewModifier {
    let cornerRadius: CGFloat
    var tint: Color?

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular, in: shape)
                .overlay { shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.65) }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(SettingsPalette.card)
                        shape.fill(.ultraThinMaterial.opacity(0.45))
                        if let tint { shape.fill(tint.opacity(0.35)) }
                    }
                }
                .overlay { shape.strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75) }
        }
    }
}
