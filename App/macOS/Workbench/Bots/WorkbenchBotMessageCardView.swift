import AppKit
import SSHMonCore
import SwiftUI

/// Renders one semantic entry in a `WorkbenchBot`'s unified `对话` stream:
/// `.user`, `.assistant`, `.subtask` (synced child CLI / tool card), `.approval`, `.quota`, and `.system`.
struct WorkbenchBotMessageCardView: View {
    let bot: WorkbenchBot
    let message: WorkbenchBotMessage
    let nodeName: String
    let isPrimaryNode: Bool
    let canSplit: Bool
    let onViewTerminal: () -> Void
    let onSplitTerminal: () -> Void
    let onOpenRemoteTerminal: () -> Void
    let onRetryQuota: () -> Void
    let onSwitchEngineQuota: (String) -> Void
    let onCancelQuota: () -> Void
    let onOpenDiff: () -> Void
    let onArchiveBot: () -> Void

    @State private var copiedRecently = false
    @State private var isHovered = false

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private var formattedTime: String {
        Self.clockFormatter.string(from: Date(timeIntervalSince1970: Double(message.createdAtUnixMs) / 1000.0))
    }

    private var engineLabel: String {
        guard let eng = message.engine, !eng.isEmpty else {
            return WorkbenchBot.engineDisplayName(bot.activeEngine)
        }
        return WorkbenchBot.engineDisplayName(eng)
    }

    var body: some View {
        Group {
            switch message.role {
            case .user: userBubble
            case .assistant: assistantRow
            case .subtask:
                WorkbenchBotSubtaskCardView(
                    message: message,
                    nodeName: nodeName,
                    isPrimaryNode: isPrimaryNode,
                    canSplit: canSplit,
                    onViewTerminal: onViewTerminal,
                    onSplitTerminal: onSplitTerminal
                )
            case .approval: approvalCard
            case .quota: quotaCard
            case .system: systemCard
            }
        }
        .onHover { isHovered = $0 }
    }

    // MARK: - .user

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 72)
            VStack(alignment: .trailing, spacing: 4) {
                Text(verbatim: message.text)
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .foregroundStyle(MonitorColor.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(MonitorColor.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(MonitorColor.mint.opacity(0.30), lineWidth: 0.75)
                    }

                HStack(spacing: 6) {
                    if isHovered || copiedRecently {
                        copyButton(text: message.text)
                    }
                    Text(verbatim: formattedTime)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                }
            }
        }
    }

    // MARK: - .assistant

    private var assistantRow: some View {
        let isFailed = message.status == .failed
        let isRemoteFailure = isFailed && (message.nodeID ?? bot.primaryNodeID) != WorkbenchNodeItem.localMacNodeID
        return HStack(alignment: .top, spacing: 10) {
            PixelSpriteView(
                spriteID: bot.spriteID,
                pose: message.isStreaming ? .working : (isFailed ? .waiting : .idle),
                size: 24,
                isDecorative: true
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(verbatim: "\(engineLabel) · \(nodeName)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isFailed ? MonitorColor.coral : MonitorColor.secondary)
                    if message.isStreaming {
                        ProgressView().controlSize(.mini)
                        Text("输出中…")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MonitorColor.mint)
                    }
                    Text(verbatim: formattedTime)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Spacer(minLength: 4)
                    if !message.text.isEmpty && (isHovered || copiedRecently) {
                        copyButton(text: message.text)
                    }
                }

                if message.text.isEmpty && message.isStreaming {
                    Text("正在思考并规划步骤…")
                        .font(.system(size: 12))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                } else {
                    Text(verbatim: message.text + (message.isStreaming ? " ▍" : ""))
                        .font(.system(size: 12.5))
                        .lineSpacing(3.5)
                        .foregroundStyle(isFailed ? MonitorColor.coral : MonitorColor.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if isRemoteFailure {
                    Button(action: onOpenRemoteTerminal) {
                        Label("打开远端终端", systemImage: "terminal")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    // MARK: - .approval / .quota / .system

    private var approvalCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.copper)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: message.title ?? "需要审批")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                if let cmd = message.command ?? (message.text.isEmpty ? nil : message.text) {
                    Text(verbatim: cmd)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            compactCardAction("查看 CLI", icon: "terminal", action: onViewTerminal)
        }
        .padding(10)
        .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: MonitorColor.copper.opacity(0.45), fillColor: MonitorColor.copper.opacity(0.08)))
        .padding(.leading, 34)
    }

    private var quotaCard: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let clock = bot.formattedResumeClock()
            let countdown = bot.formattedResumeCountdown(now: context.date)
            let isManual = bot.resumeTask?.status == .pausedManual
            let subtitle: String = {
                if bot.status != .pausedQuota { return message.text }
                if isManual { return "已暂停等待手动处理" }
                switch (clock, countdown) {
                case let (c?, cd?): return "预计 \(c)（\(cd) 后）同引擎自动续跑"
                case let (c?, nil): return "预计 \(c) 同引擎自动续跑"
                case let (nil, cd?): return "预计 \(cd) 后同引擎自动续跑"
                default: return message.text.isEmpty ? "等待额度重置后自动续跑" : message.text
                }
            }()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    PixelSpriteView(spriteID: bot.spriteID, pose: .pausedQuota, size: 24, isDecorative: true)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(verbatim: message.title ?? "额度已耗尽")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(MonitorColor.text)
                        Text(verbatim: subtitle)
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    Spacer()
                }
                if bot.status == .pausedQuota {
                    HStack(spacing: 8) {
                        Button("立即重试", action: onRetryQuota)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Menu {
                            ForEach(GlobalAutonomyDefaults.concreteEngines, id: \.self) { eng in
                                Button("切换到 \(WorkbenchBot.engineDisplayName(eng))") {
                                    onSwitchEngineQuota(eng)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("换引擎继续").font(.system(size: 11, weight: .semibold))
                                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(MonitorColor.copper)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(MonitorColor.copper.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        Button("取消", action: onCancelQuota)
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .buttonStyle(.plain)
                            .frame(minWidth: 32, minHeight: 24)
                    }
                }
            }
            .padding(11)
            .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: MonitorColor.copper.opacity(0.45), fillColor: MonitorColor.copper.opacity(0.08)))
            .padding(.leading, 34)
        }
    }

    private var systemCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MonitorColor.mint)
            VStack(alignment: .leading, spacing: 1.5) {
                if let title = message.title {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MonitorColor.text)
                }
                if !message.text.isEmpty {
                    Text(verbatim: message.text)
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                }
            }
            Spacer(minLength: 8)
            if bot.lastCompletion != nil {
                Button("看 Diff", action: onOpenDiff).buttonStyle(.bordered).controlSize(.small)
                Button("归档", action: onArchiveBot).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .modifier(WorkbenchSolidCard(cornerRadius: 8, borderColor: MonitorColor.mint.opacity(0.32), fillColor: MonitorColor.mint.opacity(0.06)))
        .padding(.leading, 34)
    }

    // MARK: - Helpers

    private func compactCardAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 10, weight: .medium))
                Text(verbatim: title).font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(MonitorColor.secondary)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.6)
            }
        }
        .buttonStyle(.plain)
    }

    private func copyButton(text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copiedRecently = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                copiedRecently = false
            }
        } label: {
            Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(copiedRecently ? MonitorColor.mint : AirTTYPalette.Ink.tertiary)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help("复制")
        .accessibilityLabel("复制消息内容")
    }
}
