import SwiftUI
import SSHMonCore

/// Top window chrome bar for `WorkbenchRootView` (zero AI-vs-Terminal mode toggle).
/// Displays the active node/session title (HIG `toolbars.md › Titles`), optional N4 topbar
/// Orchestration Popover launcher, and tactile pointer hover/focus states on every control.
struct WorkbenchTopBar: View {
    var activeTitle: String = "This Mac"
    let pendingCount: Int
    var hasTierCApproval: Bool = false
    @Binding var sidebarVisible: Bool
    @Binding var companionVisible: Bool
    var autopilotVisible: Bool = false
    var orchestrationStore: OrchestrationWorkbenchStore? = nil
    let onOpenInbox: () -> Void
    let onOpenCommandPalette: () -> Void
    let onOpenQuickLauncher: () -> Void
    var onToggleAutopilot: (() -> Void)? = nil
    var onOpenWorktrees: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let pendingTint = hasTierCApproval ? MonitorColor.coral : MonitorColor.copper
        HStack(spacing: 8) {
            Spacer().frame(width: 64)

            Button {
                withAnimation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion)) {
                    sidebarVisible.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12.5))
                    .foregroundStyle(sidebarVisible ? MonitorColor.text : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("显示 / 隐藏侧边栏 (⌘\\)")
            .accessibilityLabel("切换侧边栏")

            Text(verbatim: activeTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .truncationMode(.middle)

            if pendingCount > 0 {
                Button(action: onOpenInbox) {
                    HStack(spacing: 4) {
                        Circle().fill(pendingTint).frame(width: 6, height: 6)
                        Text("\(pendingCount) 待处理")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(pendingTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(pendingTint.opacity(0.14), in: Capsule())
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 24))
            }

            Spacer(minLength: 8)

            Button(action: onOpenCommandPalette) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10.5))
                    Text("命令面板 / 跳转会话…").font(.system(size: 11)).lineLimit(1)
                    Text("⌘O")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(SettingsPalette.fieldBorder, lineWidth: 0.75)
                }
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 26))

            Spacer(minLength: 8)

            if let onToggleAutopilot {
                chromePillButton(
                    title: "Autopilot",
                    symbol: "sparkles",
                    active: autopilotVisible,
                    help: "显示 / 隐藏 Autopilot 目标栏 (⇧⌘A)",
                    action: onToggleAutopilot
                )
            }

            if let onOpenWorktrees {
                chromePillButton(
                    title: "Worktrees",
                    symbol: "arrow.triangle.branch",
                    active: false,
                    help: "管理 Git Worktrees 与仓库信任配置 (⌥⌘W)",
                    action: onOpenWorktrees
                )
            }

            if let orchStore = orchestrationStore, orchStore.entryPlacement == .topbarPopover {
                topbarOrchestrationButton(orchStore)
            }

            Button(action: onOpenQuickLauncher) {
                Label("新建", systemImage: "plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(SettingsPalette.elevatedControl, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.75)
                    }
            }
            .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 26))
            .keyboardShortcut("t", modifiers: .command)
            .help("新建终端会话 (⌘T)")

            Button {
                withAnimation(WorkbenchMotion.animation(.smooth, reduceMotion: reduceMotion)) {
                    companionVisible.toggle()
                }
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12.5))
                    .foregroundStyle(companionVisible ? MonitorColor.mint : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("显示 / 隐藏右侧伴侣抽屉 (⌥⌘])")
            .accessibilityLabel("切换右侧伴侣抽屉")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background { topBarBackground }
    }

    @ViewBuilder
    private var topBarBackground: some View {
        if reduceTransparency {
            SettingsPalette.headerBar
        } else if #available(macOS 26.0, *) {
            ZStack {
                SettingsPalette.headerBar.opacity(0.65)
                Rectangle().fill(.ultraThinMaterial)
            }
        } else {
            SettingsPalette.headerBar
        }
    }

    private func topbarOrchestrationButton(_ store: OrchestrationWorkbenchStore) -> some View {
        let count = store.sidebarBadgeCount
        let hasGate = !store.pendingGates.isEmpty
        let tint: Color = hasGate ? MonitorColor.copper : (count > 0 ? MonitorColor.blue : MonitorColor.secondary)
        return Button {
            store.topbarPopoverPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 10.5, weight: .semibold))
                Text(verbatim: "编排")
                    .font(.system(size: 11, weight: .medium))
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 4.5)
                        .background(tint.opacity(0.18), in: Capsule())
                }
            }
            .foregroundStyle(store.topbarPopoverPresented ? MonitorColor.mint : tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                store.topbarPopoverPresented ? MonitorColor.mint.opacity(0.14) : SettingsPalette.elevatedControl,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(store.topbarPopoverPresented ? MonitorColor.mint.opacity(0.45) : SettingsPalette.cardBorder, lineWidth: 0.75)
            }
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 26))
        .help(Text(verbatim: "编排与触发弹出面板 (N4)"))
        .popover(
            isPresented: Binding(
                get: { store.topbarPopoverPresented },
                set: { store.topbarPopoverPresented = $0 }
            ),
            arrowEdge: .bottom
        ) {
            OrchestrationTopbarPopoverView(store: store)
        }
    }

    private func chromePillButton(
        title: String,
        symbol: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(active ? MonitorColor.mint : MonitorColor.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                active ? MonitorColor.mint.opacity(0.14) : SettingsPalette.elevatedControl,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(active ? MonitorColor.mint.opacity(0.45) : SettingsPalette.cardBorder, lineWidth: 0.75)
            }
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 26))
        .help(Text(verbatim: help))
    }
}

/// Unified starter / local-node MainStage view offering adaptive quick presets on `This Mac` or any host.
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
        let tierTint = WorkbenchTierPalette.tint(for: node.tier)
        VStack(spacing: 16) {
            Image(systemName: node.tier.symbolName)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(tierTint)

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
                .modifier(WorkbenchSolidCard(cornerRadius: 12))
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 124), spacing: 8)], spacing: 8) {
                ForEach(Self.quickPresets) { preset in
                    Button { onLaunchPreset(preset) } label: {
                        Label(preset.title, systemImage: preset.symbolName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .modifier(WorkbenchSolidCard(cornerRadius: 8))
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 8, minHeight: 28))
                }
            }
            .frame(maxWidth: 520)

            Button(action: onOpenQuickLauncher) {
                Text("打开统一启动面板 (⌘T)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SettingsPalette.onAccent)
            }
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

/// Compact collapsible Autopilot strip docked above the terminal stage.
/// Uses `WorkbenchGlassGroup` (`GlassEffectContainer` on macOS 26+) so `AutopilotGoalBarView`
/// floats as Liquid Glass while child Plan & Acceptance cards render as solid content-layer surfaces.
struct WorkbenchAutopilotOverlayStrip: View {
    @Bindable var store: AutopilotWorkbenchStore
    let nodes: [WorkbenchNodeItem]

    var body: some View {
        WorkbenchGlassGroup(spacing: 8) {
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(SettingsPalette.toolbar)
        .overlay(alignment: .bottom) {
            SettingsPalette.divider.frame(height: 0.75)
        }
    }
}
