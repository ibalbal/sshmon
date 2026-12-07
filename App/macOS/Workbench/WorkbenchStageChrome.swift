import SwiftUI
import SSHMonShared

/// Top window chrome bar for `WorkbenchRootView` (zero AI-vs-Terminal mode toggle).
struct WorkbenchTopBar: View {
    let pendingCount: Int
    @Binding var sidebarVisible: Bool
    @Binding var companionVisible: Bool
    var autopilotVisible: Bool = false
    let onOpenInbox: () -> Void
    let onOpenCommandPalette: () -> Void
    let onOpenQuickLauncher: () -> Void
    var onToggleAutopilot: (() -> Void)? = nil
    var onOpenWorktrees: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Spacer().frame(width: 64)

            Button { sidebarVisible.toggle() } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12.5))
                    .foregroundStyle(sidebarVisible ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("显示 / 隐藏侧边栏")

            Text(BrandConstants.displayName)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)

            if pendingCount > 0 {
                Button(action: onOpenInbox) {
                    HStack(spacing: 4) {
                        Circle().fill(MonitorColor.coral).frame(width: 6, height: 6)
                        Text("\(pendingCount) 待处理")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(MonitorColor.coral)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(MonitorColor.coral.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Button(action: onOpenCommandPalette) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10.5))
                    Text("命令面板 / 跳转会话…").font(.system(size: 11))
                    Text("⌘O")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            if let onToggleAutopilot {
                Button(action: onToggleAutopilot) {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(verbatim: "Autopilot")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(autopilotVisible ? MonitorColor.mint : MonitorColor.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        autopilotVisible ? MonitorColor.mint.opacity(0.14) : SettingsPalette.elevatedControl,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(autopilotVisible ? MonitorColor.mint.opacity(0.45) : SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: "显示 / 隐藏 Autopilot 目标栏"))
            }

            if let onOpenWorktrees {
                Button(action: onOpenWorktrees) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(verbatim: "Worktrees")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(SettingsPalette.elevatedControl, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: "管理 Git Worktrees 与仓库信任配置"))
            }

            Button(action: onOpenQuickLauncher) {
                Label("新建", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(SettingsPalette.elevatedControl, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
            }
            .buttonStyle(.plain)
            .keyboardShortcut("t", modifiers: .command)
            .help("新建终端会话 (⌘T)")

            Button { companionVisible.toggle() } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12.5))
                    .foregroundStyle(companionVisible ? MonitorColor.mint : MonitorColor.secondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("显示 / 隐藏右侧伴侣抽屉")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(SettingsPalette.headerBar)
    }
}

/// Unified starter / local-node MainStage view offering quick presets on `This Mac` or any host.
struct WorkbenchNodeStagePlaceholder: View {
    let node: WorkbenchNodeItem
    let localSession: WorkbenchSessionItem?
    let launchNotice: String?
    let onLaunchPreset: (WorkbenchCommandPreset) -> Void
    let onOpenQuickLauncher: () -> Void

    private static let quickPresets: [WorkbenchCommandPreset] = [
        .loginShell, .claudeCode, .codexCLI, .geminiCLI, .antigravity, .openCode
    ]

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: node.tier.symbolName)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(node.isLocal ? MonitorColor.mint : MonitorColor.secondary)

            VStack(spacing: 4) {
                Text(node.name)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                Text(node.tier.detailLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(MonitorColor.secondary)
            }

            if let localSession {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(MonitorColor.mint).frame(width: 7, height: 7)
                        Text(localSession.title)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        Spacer()
                        Text(localSession.directory)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    Text(localSession.statusText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .padding(12)
                .frame(maxWidth: 460)
                .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
                }
            }

            HStack(spacing: 8) {
                ForEach(Self.quickPresets) { preset in
                    Button { onLaunchPreset(preset) } label: {
                        Label(preset.title, systemImage: preset.symbolName)
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(SettingsPalette.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }

            Button("打开统一启动面板 (⌘T)", action: onOpenQuickLauncher)
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.regular)

            if let launchNotice, !launchNotice.isEmpty {
                Text(launchNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
            }
        }
        .padding(24)
    }
}

/// Compact collapsible Autopilot strip docked above the terminal stage:
/// `AutopilotGoalBarView`, optional `AutopilotPlanCardView`, and `AutopilotAcceptanceCardView`.
struct WorkbenchAutopilotOverlayStrip: View {
    @Bindable var store: AutopilotWorkbenchStore
    let nodes: [WorkbenchNodeItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AutopilotGoalBarView(store: store, nodes: nodes)
            if let plan = store.planDraft, store.acceptanceReport == nil {
                AutopilotPlanCardView(store: store, plan: plan)
            }
            if let report = store.acceptanceReport {
                AutopilotAcceptanceCardView(
                    report: report,
                    isMergingOrOpeningPR: store.isMergingOrOpeningPR,
                    onOpenDiff: { store.openDiff() },
                    onDrillTerminal: { store.drillTerminal() },
                    onMergeOrPR: { Task { @MainActor in await store.mergeOrCreatePR() } },
                    onDismiss: { store.acceptanceReport = nil }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .bottom) {
            SettingsPalette.divider.frame(height: 0.75)
        }
    }
}
