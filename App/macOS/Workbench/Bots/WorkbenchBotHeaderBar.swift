import SSHMonCore
import SwiftUI

/// One child CLI terminal tab entry displayed inside a Bot's `32pt` header bar.
struct WorkbenchBotMachineTab: Identifiable, Equatable {
    let id: TerminalTabID
    let nodeID: UUID
    let label: String
    let engineBadge: String?
    let isRunning: Bool
    let isCompleted: Bool
    let isFailed: Bool
    let isPaused: Bool
    let isSelected: Bool
}

/// Request payload emitted by the `[ + 开子 CLI ]` header popover.
struct OpenChildCLITerminalDraft: Equatable, Sendable {
    let nodeID: UUID
    let engine: String? // nil = pure Shell
    let workingDirectory: String
    let initialPrompt: String?
    let resumePrimaryRef: Bool
}

/// Compact `32pt` hybrid Bot header bar:
/// `[ 💬 对话 ] | [ >_ 主·This Mac · claude ▶ ] [ >_ prod-api · codex ✓ ] [ + 开子 CLI ] ... [ ◫ 分屏 ] [步骤图] [验收] [⋯]`
/// plus optional calm 1-line amber `pausedQuota` auto-resume banner.
struct WorkbenchBotHeaderBar: View {
    let bot: WorkbenchBot
    let stageMode: WorkbenchBotStageMode
    let unreadConversationCount: Int
    let isSplitVisible: Bool
    let canSplit: Bool
    let machineTabs: [WorkbenchBotMachineTab]
    let availableNodes: [WorkbenchNodeItem]
    let detectedCLIsForNode: (UUID) -> [DetectedAgentCLI]
    let onProbeNode: (UUID) -> Void
    let onSelectConversation: () -> Void
    let onSelectSession: (TerminalTabID) -> Void
    let onOpenChildCLI: (OpenChildCLITerminalDraft) -> Void
    let onToggleSplit: () -> Void
    let onOpenStepsGraph: () -> Void
    let onOpenDiff: () -> Void
    let onRequestEditDirectory: () -> Void
    let onRequestRename: () -> Void
    let onArchiveBot: () -> Void
    let onRetryNow: () -> Void
    let onSwitchEngine: (String) -> Void
    let onCancelResume: () -> Void

    @State private var childCLIPopoverPresented = false
    @State private var acceptancePopoverPresented = false

    private var showsStepsGraphButton: Bool { bot.steps.count >= 2 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                conversationModePill

                AirTTYPalette.Border.divider
                    .frame(width: 1, height: 14)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(machineTabs) { tab in
                            childTerminalPill(tab)
                        }
                        openChildCLIButton
                    }
                    .padding(.vertical, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                trailingActions
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: WorkbenchLayoutMetrics.botHeaderHeight)
            .background(AirTTYPalette.Surface.toolbar)
            .overlay(alignment: .bottom) {
                AirTTYPalette.Border.divider.frame(height: 0.75)
            }

            if bot.status == .pausedQuota {
                pausedQuotaBanner
            }
        }
    }

    private var conversationModePill: some View {
        let active = stageMode.isConversation
        let bgFill: Color = active ? MonitorColor.mint.opacity(0.15) : AirTTYPalette.Surface.subtleFill.opacity(0.65)
        let borderTint: Color = active ? MonitorColor.mint.opacity(0.55) : AirTTYPalette.Border.card.opacity(0.6)
        let strokeW: CGFloat = active ? 0.9 : 0.65
        let badgeText = unreadConversationCount > 9 ? "9+" : "\(unreadConversationCount)"

        return Button(action: onSelectConversation) {
            HStack(spacing: 4) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(active ? MonitorColor.mint : MonitorColor.secondary)
                Text("对话")
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                if !active && unreadConversationCount > 0 {
                    Text(verbatim: badgeText)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(AirTTYPalette.Ink.onAccent)
                        .padding(.horizontal, 4.5)
                        .frame(minWidth: 16, minHeight: 15)
                        .background(MonitorColor.mint, in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(bgFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(borderTint, lineWidth: strokeW)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("查看 Bot 统一主对话（汇总所有子 CLI 结果）")
        .accessibilityLabel("主对话")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func childTerminalPill(_ tab: WorkbenchBotMachineTab) -> some View {
        let active = tab.isSelected && !stageMode.isConversation
        let splitLinked = tab.isSelected && stageMode.isConversation && isSplitVisible && canSplit
        let displayText = tab.engineBadge.map { "\(tab.label) · \($0)" } ?? tab.label
        let bgFill: Color = active
            ? AirTTYPalette.Surface.segmentThumb
            : (splitLinked ? MonitorColor.mint.opacity(0.09) : AirTTYPalette.Surface.subtleFill.opacity(0.65))
        let borderTint: Color = active
            ? AirTTYPalette.Border.field
            : (splitLinked ? MonitorColor.mint.opacity(0.38) : AirTTYPalette.Border.card.opacity(0.55))

        return Button { onSelectSession(tab.id) } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(active || splitLinked ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                Text(verbatim: displayText)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)
                if tab.isRunning {
                    Image(systemName: "play.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(MonitorColor.mint)
                } else if tab.isFailed {
                    Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold)).foregroundStyle(MonitorColor.coral)
                } else if tab.isPaused {
                    Image(systemName: "pause.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(MonitorColor.copper)
                } else if tab.isCompleted {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(MonitorColor.mint)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(bgFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(borderTint, lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("切换到 \(displayText) 实时交互终端")
        .accessibilityLabel("切换到子终端 \(displayText)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var openChildCLIButton: some View {
        Button {
            childCLIPopoverPresented.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                Text("开子 CLI")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(MonitorColor.secondary)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(AirTTYPalette.Surface.subtleFill.opacity(0.5), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(AirTTYPalette.Border.card.opacity(0.5), lineWidth: 0.6)
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $childCLIPopoverPresented, arrowEdge: .bottom) {
            WorkbenchBotOpenChildCLIPopover(
                bot: bot,
                nodes: availableNodes,
                detectedCLIsForNode: detectedCLIsForNode,
                onProbeNode: onProbeNode,
                onCancel: { childCLIPopoverPresented = false },
                onLaunch: { draft in
                    childCLIPopoverPresented = false
                    onOpenChildCLI(draft)
                }
            )
        }
        .help("在主节点或任意机器开启交互式子 CLI / Shell 终端")
        .accessibilityLabel("开启子 CLI 终端")
    }

    private var trailingActions: some View {
        HStack(spacing: 4) {
            if canSplit {
                Button(action: onToggleSplit) {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 10, weight: .semibold))
                        Text("分屏")
                            .font(.system(size: 10.5, weight: isSplitVisible ? .semibold : .medium))
                    }
                    .foregroundStyle(isSplitVisible ? MonitorColor.mint : MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSplitVisible ? MonitorColor.mint.opacity(0.14) : Color.clear)
                    )
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 22))
                .help(isSplitVisible ? "关闭右侧子终端分屏" : "左侧对话 + 右侧实时子 CLI 终端分屏")
                .accessibilityLabel(isSplitVisible ? "关闭分屏" : "打开分屏")
            }

            if showsStepsGraphButton {
                Button(action: onOpenStepsGraph) {
                    HStack(spacing: 3) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 10, weight: .medium))
                        Text("步骤图")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 5)
                    .frame(height: 22)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 22))
                .help("查看多步骤执行图 (⌥⌘G)")
            }

            if let completion = bot.lastCompletion {
                Button { acceptancePopoverPresented.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: completion.testsPassed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(completion.testsPassed ? MonitorColor.mint : MonitorColor.copper)
                        Text("验收")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.text)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(
                        (completion.testsPassed ? MonitorColor.mint : MonitorColor.copper).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .popover(isPresented: $acceptancePopoverPresented, arrowEdge: .bottom) {
                    WorkbenchBotAcceptancePopover(
                        bot: bot, summary: completion,
                        onOpenDiff: { acceptancePopoverPresented = false; onOpenDiff() },
                        onArchive: { acceptancePopoverPresented = false; onArchiveBot() }
                    )
                }
                .help("查看最近一次任务完成验收单")
            }

            Menu {
                Button(action: onRequestEditDirectory) {
                    Label("切换主节点目录…", systemImage: "folder")
                }
                Button(action: onRequestRename) {
                    Label("重命名 Bot…", systemImage: "pencil")
                }
                Divider()
                Button(action: onArchiveBot) {
                    Label("归档 Bot", systemImage: "archivebox")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多 Bot 操作")
            .accessibilityLabel("更多 Bot 操作")
        }
    }

    private var pausedQuotaBanner: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let clock = bot.formattedResumeClock()
            let countdown = bot.formattedResumeCountdown(now: context.date)
            let isManual = bot.resumeTask?.status == .pausedManual
            let scheduleText: String = {
                if isManual { return "额度已用完 · 已暂停等待手动处理" }
                switch (clock, countdown) {
                case let (c?, cd?): return "额度已用完 · 将于 \(c) (\(cd)) 自动续跑"
                case let (c?, nil): return "额度已用完 · 将于 \(c) 自动续跑"
                case let (nil, cd?): return "额度已用完 · 将于 \(cd) 后自动续跑"
                default: return "额度已用完 · 等待重置后自动续跑"
                }
            }()

            HStack(spacing: 8) {
                Image(systemName: "hourglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.copper)
                Text(verbatim: scheduleText)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("立即重试", action: onRetryNow)
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Menu {
                    ForEach(GlobalAutonomyDefaults.concreteEngines, id: \.self) { engine in
                        Button("切换到 \(WorkbenchBot.engineDisplayName(engine))") { onSwitchEngine(engine) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("换引擎继续").font(.system(size: 11, weight: .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(MonitorColor.copper)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(MonitorColor.copper.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                Button("取消", action: onCancelResume)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .buttonStyle(.plain)
                    .frame(minWidth: 28, minHeight: 22)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(MonitorColor.copper.opacity(0.10))
            .overlay(alignment: .leading) { MonitorColor.copper.frame(width: 3) }
            .overlay(alignment: .bottom) { MonitorColor.copper.opacity(0.28).frame(height: 0.75) }
        }
    }
}
