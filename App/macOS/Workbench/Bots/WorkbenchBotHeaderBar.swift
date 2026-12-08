import SSHMonCore
import SwiftUI

/// One machine tab entry shown inside a Bot's `32pt` multi-machine header bar.
struct WorkbenchBotMachineTab: Identifiable, Equatable {
    let id: UUID // sessionID
    let nodeID: UUID
    let nodeName: String
    let isRunning: Bool
    let isCompleted: Bool
    let isFailed: Bool
    let isSelected: Bool
}

/// Compact `32pt` Bot Header Bar + optional calm 1-line amber `pausedQuota` auto-resume banner.
struct WorkbenchBotHeaderBar: View {
    let bot: WorkbenchBot
    let machineTabs: [WorkbenchBotMachineTab]
    let availableNodes: [WorkbenchNodeItem]
    let onSelectSession: (UUID) -> Void
    let onAttachNode: (UUID) -> Void
    let onOpenStepsGraph: () -> Void
    let onOpenDiff: () -> Void
    let onArchiveBot: () -> Void
    let onRetryNow: () -> Void
    let onSwitchEngine: (String) -> Void
    let onCancelResume: () -> Void

    @State private var acceptancePopoverPresented = false

    private var showsStepsGraphButton: Bool {
        bot.steps.count >= 2
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !machineTabs.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            goalLabel
                                .fixedSize(horizontal: true, vertical: false)
                            AirTTYPalette.Border.divider
                                .frame(width: 1, height: 13)
                            machineTabsRow
                        }
                        HStack(spacing: 8) {
                            goalLabel
                                .frame(maxWidth: 160, alignment: .leading)
                            AirTTYPalette.Border.divider
                                .frame(width: 1, height: 13)
                            machineTabsRow
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            machineTabsRow
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    goalLabel
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                trailingActions
                    .fixedSize()
            }
            .padding(.horizontal, 12)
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

    private var goalLabel: some View {
        Text(verbatim: bot.goal.isEmpty ? bot.name : bot.goal)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(MonitorColor.text)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var machineTabsRow: some View {
        HStack(spacing: 4) {
            ForEach(machineTabs) { tab in
                machineTabPill(tab)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func machineTabPill(_ tab: WorkbenchBotMachineTab) -> some View {
        Button {
            onSelectSession(tab.id)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: tab.nodeName)
                    .font(.system(size: 10.5, weight: tab.isSelected ? .semibold : .medium))
                    .foregroundStyle(tab.isSelected ? MonitorColor.text : MonitorColor.secondary)
                    .lineLimit(1)

                if tab.isRunning {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MonitorColor.mint)
                } else if tab.isFailed {
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MonitorColor.coral)
                } else if tab.isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MonitorColor.mint)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tab.isSelected ? AirTTYPalette.Surface.segmentThumb : AirTTYPalette.Surface.subtleFill.opacity(0.7))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        tab.isSelected ? AirTTYPalette.Border.field : AirTTYPalette.Border.card.opacity(0.6),
                        lineWidth: 0.75
                    )
            }
        }
        .buttonStyle(.plain)
        .help("切换到 \(tab.nodeName) 实时终端")
        .accessibilityLabel("切换到 \(tab.nodeName) 终端")
        .accessibilityAddTraits(tab.isSelected ? .isSelected : [])
    }

    private var trailingActions: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(availableNodes) { node in
                    Button {
                        onAttachNode(node.id)
                    } label: {
                        Label(node.name, systemImage: node.nodeSymbolName)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("连机器")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(MonitorColor.secondary)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("为当前 Bot 添加并连接一台机器")
            .accessibilityLabel("添加机器到当前 Bot")

            if showsStepsGraphButton {
                Button(action: onOpenStepsGraph) {
                    HStack(spacing: 3) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 10, weight: .medium))
                        Text("步骤图")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                }
                .buttonStyle(WorkbenchPressableStyle(cornerRadius: 5, minHeight: 22))
                .help("查看多步骤执行图 (⌥⌘G)")
                .accessibilityLabel("查看步骤图")
            }

            if let completion = bot.lastCompletion {
                Button {
                    acceptancePopoverPresented.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: completion.testsPassed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(completion.testsPassed ? MonitorColor.mint : MonitorColor.copper)
                        Text("验收单")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.text)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(
                        (completion.testsPassed ? MonitorColor.mint : MonitorColor.copper).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .popover(isPresented: $acceptancePopoverPresented, arrowEdge: .bottom) {
                    WorkbenchBotAcceptancePopover(
                        bot: bot,
                        summary: completion,
                        onOpenDiff: {
                            acceptancePopoverPresented = false
                            onOpenDiff()
                        },
                        onArchive: {
                            acceptancePopoverPresented = false
                            onArchiveBot()
                        }
                    )
                }
                .help("查看最近一次任务完成验收单")
                .accessibilityLabel("查看验收单")
            }
        }
    }

    private var pausedQuotaBanner: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let clock = bot.formattedResumeClock()
            let countdown = bot.formattedResumeCountdown(now: context.date)
            let isManual = bot.resumeTask?.status == .pausedManual
            let scheduleText: String = {
                if isManual {
                    return "额度已用完 · 已暂停等待手动处理"
                }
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
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Button("立即重试", action: onRetryNow)
                    .font(.system(size: 11, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Menu {
                    ForEach(GlobalAutonomyDefaults.concreteEngines, id: \.self) { engine in
                        Button {
                            onSwitchEngine(engine)
                        } label: {
                            HStack {
                                Text(verbatim: "切换到 \(WorkbenchBot.engineDisplayName(engine))")
                                if bot.activeEngine == engine {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("换引擎继续")
                            .font(.system(size: 11, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(MonitorColor.copper)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(MonitorColor.copper.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(MonitorColor.copper.opacity(0.32), lineWidth: 0.65)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()

                Button("取消", action: onCancelResume)
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .buttonStyle(.plain)
                    .frame(minWidth: 28, minHeight: 22)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(MonitorColor.copper.opacity(0.10))
            .overlay(alignment: .leading) {
                MonitorColor.copper.frame(width: 3)
            }
            .overlay(alignment: .bottom) {
                MonitorColor.copper.opacity(0.28).frame(height: 0.75)
            }
        }
    }
}
