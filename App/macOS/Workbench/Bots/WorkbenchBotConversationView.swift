import SSHMonCore
import SwiftUI

/// Unified Bot main `对话` (Conversation) stage — default view whenever a `WorkbenchBot` is selected.
/// Streams structured CLI responses and renders synced child CLI `.subtask` cards with one-click
/// `[查看 CLI]` and `[◫ 分屏]` jump targets. Auto-scrolls softly without fighting manual scroll-up.
struct WorkbenchBotConversationView: View {
    let bot: WorkbenchBot
    let primaryNodeName: String
    let detectedCLIs: [DetectedAgentCLI]
    let isProbingPrimary: Bool
    let nodeNameResolver: (UUID) -> String
    let canSplit: Bool
    let onSendSuggestion: (String) -> Void
    let onOpenInteractiveCLI: () -> Void
    let onViewTerminal: (TerminalTabID?) -> Void
    let onSplitTerminal: (TerminalTabID?) -> Void
    let onOpenRemoteTerminal: () -> Void
    let onRetryQuota: () -> Void
    let onSwitchEngineQuota: (String) -> Void
    let onCancelQuota: () -> Void
    let onOpenDiff: () -> Void
    let onArchiveBot: () -> Void

    @State private var stickToBottom = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomAnchorID = "workbench.bot.conversation.bottom"
    private static let suggestions: [(icon: String, text: String)] = [
        ("arrow.triangle.branch", "检查仓库状态"),
        ("doc.text.magnifyingglass", "排查服务日志"),
        ("clock.arrow.circlepath", "总结最近变更"),
    ]

    private var installedCLIs: [DetectedAgentCLI] {
        detectedCLIs.filter(\.isInstalled)
    }

    private var scrollSignature: String {
        let last = bot.messages.last
        return "\(bot.id.uuidString)|\(bot.messages.count)|\(last?.id.uuidString ?? "")|\(last?.text.count ?? 0)|\(last?.outputExcerpt?.count ?? 0)|\(last?.status.rawValue ?? "")"
    }

    var body: some View {
        if bot.messages.isEmpty {
            emptyStateView
        } else {
            threadView
        }
    }

    private var threadView: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        contextStrip

                        ForEach(bot.messages) { message in
                            WorkbenchBotMessageCardView(
                                bot: bot,
                                message: message,
                                nodeName: message.nodeID.map(nodeNameResolver) ?? primaryNodeName,
                                isPrimaryNode: (message.nodeID ?? bot.primaryNodeID) == bot.primaryNodeID,
                                canSplit: canSplit,
                                onViewTerminal: { onViewTerminal(message.sessionID) },
                                onSplitTerminal: { onSplitTerminal(message.sessionID) },
                                onOpenRemoteTerminal: onOpenRemoteTerminal,
                                onRetryQuota: onRetryQuota,
                                onSwitchEngineQuota: onSwitchEngineQuota,
                                onCancelQuota: onCancelQuota,
                                onOpenDiff: onOpenDiff,
                                onArchiveBot: onArchiveBot
                            )
                            .id(message.id)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorID)
                            .onAppear { stickToBottom = true }
                            .onDisappear { stickToBottom = false }
                    }
                    .frame(maxWidth: 840, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 18)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .background(AirTTYPalette.Surface.canvas)

                if !stickToBottom {
                    Button {
                        stickToBottom = true
                        scrollToBottom(proxy: proxy, animated: !reduceMotion)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 10, weight: .semibold))
                            Text("回到底部")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(MonitorColor.text)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .modifier(WorkbenchSolidCard(cornerRadius: 13))
                        .shadow(color: Color.black.opacity(0.14), radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 18)
                    .padding(.bottom, 12)
                    .accessibilityLabel("滚动到最新对话")
                }
            }
            .onAppear {
                stickToBottom = true
                scrollToBottom(proxy: proxy, animated: false)
            }
            .onChange(of: bot.id) { _, _ in
                stickToBottom = true
                scrollToBottom(proxy: proxy, animated: false)
            }
            .onChange(of: scrollSignature) { _, _ in
                guard stickToBottom else { return }
                scrollToBottom(proxy: proxy, animated: !reduceMotion)
            }
        }
    }

    private var contextStrip: some View {
        HStack(spacing: 8) {
            PixelSpriteView(spriteID: bot.spriteID, pose: bot.spritePose, size: 18, isDecorative: true)
            Text(verbatim: primaryNodeName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MonitorColor.secondary)
            Text(verbatim: bot.workingDirectory)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if bot.connectedNodeIDs.count > 0 {
                Text(verbatim: "+\(bot.connectedNodeIDs.count) 台协从机")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
            if let ref = bot.primaryCLISessionRef {
                Text(verbatim: "会话 \(ref.prefix(8))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
        }
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) {
            AirTTYPalette.Border.divider.opacity(0.6).frame(height: 0.5)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            PixelSpriteView(spriteID: bot.spriteID, pose: bot.spritePose, size: 40, isDecorative: false)

            VStack(spacing: 5) {
                Text(verbatim: bot.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)

                HStack(spacing: 6) {
                    Image(systemName: bot.primaryNodeID == WorkbenchNodeItem.localMacNodeID ? "laptopcomputer" : "server.rack")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.mint)
                    Text(verbatim: primaryNodeName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.secondary)
                    Text(verbatim: "·")
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: bot.workingDirectory)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: 460)
            }

            readyCLIBadges

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Self.suggestions, id: \.text) { item in
                        Button { onSendSuggestion(item.text) } label: {
                            HStack(spacing: 5) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.mint)
                                Text(verbatim: item.text)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(MonitorColor.text)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .modifier(WorkbenchSolidCard(cornerRadius: 7))
                        }
                        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 7, minHeight: 28))
                    }
                }

                Button(action: onOpenInteractiveCLI) {
                    HStack(spacing: 5) {
                        Image(systemName: "terminal")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("先开一个交互式 CLI 终端")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AirTTYPalette.Surface.canvas)
    }

    @ViewBuilder
    private var readyCLIBadges: some View {
        if isProbingPrimary && detectedCLIs.isEmpty {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("正在检测主节点已安装的 AI CLI…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
            }
        } else if !installedCLIs.isEmpty {
            HStack(spacing: 6) {
                ForEach(installedCLIs) { cli in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(MonitorColor.mint)
                            .frame(width: 6, height: 6)
                        Text(verbatim: WorkbenchBot.engineDisplayName(cli.engine))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.text)
                        if let ver = cli.version, !ver.isEmpty {
                            Text(verbatim: ver)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        }
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(SettingsPalette.subtleFill, in: Capsule())
                    .overlay { Capsule().strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.6) }
                }
            }
        } else if !detectedCLIs.isEmpty {
            Text("当前主节点暂未检测到已安装的 AI CLI，可打开子终端安装或切换引擎。")
                .font(.system(size: 11))
                .foregroundStyle(MonitorColor.copper)
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }
}
