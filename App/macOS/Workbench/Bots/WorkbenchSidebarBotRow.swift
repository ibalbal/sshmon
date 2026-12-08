import SSHMonCore
import SwiftUI

/// Exact 3-part compact `Bot` sidebar row (`~46pt` height):
/// - Left (`24×24pt` exact `2×` integer scale): chunky `12×12` colorful `PixelSpriteView` (zero extra dot!).
/// - Middle (2 lines): top = dynamic live step (`12pt Medium`), bottom-left = task description (`10.5pt`),
///   bottom-right = machine name or `"N 台机"` (`10pt Regular`, tertiary ink, NO bordered pill!).
/// - Right (`24×24pt`): single `···` menu button (NO exposed `×` button to prevent accidental kills).
struct WorkbenchSidebarBotRow: View {
    let bot: WorkbenchBot
    let isSelected: Bool
    let machineSummary: String
    let activeForegroundCommand: String?
    let globalDefaults: GlobalAutonomyDefaults
    let onSelect: () -> Void
    let onRetryNow: () -> Void
    let onSwitchEngine: (String) -> Void
    let onChangeApprovalMode: (ApprovalMode?) -> Void
    let onChangeQuotaStrategy: (QuotaExhaustedStrategy?) -> Void
    let onChangeSprite: (PixelSpriteID) -> Void
    let onDetachActiveSession: () -> Void
    let onRequestRename: () -> Void
    let onArchive: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false

    private var headlineText: String {
        bot.displayHeadline(activeForegroundCommand: activeForegroundCommand)
    }

    private var headlineTint: Color {
        switch bot.status {
        case .pausedQuota: return MonitorColor.copper
        case .failed: return MonitorColor.coral
        default: return MonitorColor.text
        }
    }

    private var defaultApprovalShortLabel: String {
        switch globalDefaults.approvalMode {
        case .balanced: return "需审批"
        case .autonomous: return "放手跑"
        case .strict: return "严格"
        }
    }

    private var defaultQuotaShortLabel: String {
        switch globalDefaults.quotaStrategy {
        case .sameEngineResume: return "同引擎续跑"
        case .failoverChain: return "切备用引擎"
        case .manual: return "暂不续跑"
        }
    }

    private var hasActiveSession: Bool {
        bot.activeSessionID != nil || !bot.sessionIDs.isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            PixelSpriteView(
                spriteID: bot.spriteID,
                pose: bot.spritePose,
                size: 24,
                isDecorative: true
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: headlineText)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(headlineTint)
                    .lineLimit(1)
                    .truncationMode(.tail)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: bot.displayDescription)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Text(verbatim: machineSummary)
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            Menu {
                botActionMenuItems
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle((isHovered || isSelected) ? MonitorColor.text : AirTTYPalette.Ink.tertiary)
                    .opacity((isHovered || isSelected) ? 0.95 : 0.48)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isHovered ? AirTTYPalette.Surface.selectedRow.opacity(0.65) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Bot 操作与策略设置")
            .accessibilityLabel("\(bot.name) 更多操作")
        }
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .frame(minHeight: 46)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(bot.name)，\(headlineText)，\(machineSummary)")
        .accessibilityValue(bot.status.localizedLabel())
        .help("\(bot.name) · \(headlineText) · \(machineSummary)")
        .contextMenu {
            botActionMenuItems
        }
    }

    @ViewBuilder
    private var botActionMenuItems: some View {
        if bot.status == .pausedQuota {
            Button(action: onRetryNow) {
                Label("立即重试", systemImage: "arrow.clockwise")
            }
            Menu {
                ForEach(GlobalAutonomyDefaults.concreteEngines, id: \.self) { engine in
                    Button {
                        onSwitchEngine(engine)
                    } label: {
                        HStack {
                            Text(verbatim: WorkbenchBot.engineDisplayName(engine))
                            if bot.activeEngine == engine {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("换引擎立刻继续", systemImage: "arrow.triangle.2.circlepath")
            }
            Divider()
        }

        Menu {
            ForEach(WorkbenchBot.supportedEngines, id: \.self) { engine in
                Button {
                    onSwitchEngine(engine)
                } label: {
                    HStack {
                        Text(verbatim: engine == "agy" ? "Antigravity (agy)" : WorkbenchBot.engineDisplayName(engine))
                        if bot.activeEngine == engine {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("执行引擎", systemImage: "cpu")
        }

        Menu {
            approvalMenuItem("跟随默认 (\(defaultApprovalShortLabel))", mode: nil)
            Divider()
            approvalMenuItem("需要审批", mode: .balanced)
            approvalMenuItem("放手跑 (仅拦高危)", mode: .autonomous)
            approvalMenuItem("严格", mode: .strict)
        } label: {
            Label("执行权限", systemImage: "checkmark.shield")
        }

        Menu {
            quotaMenuItem("跟随默认 (\(defaultQuotaShortLabel))", strategy: nil)
            Divider()
            quotaMenuItem("同引擎到点自动续跑", strategy: .sameEngineResume)
            quotaMenuItem("自动切备用引擎", strategy: .failoverChain)
            quotaMenuItem("暂不续跑", strategy: .manual)
        } label: {
            Label("额度耗尽策略", systemImage: "hourglass")
        }

        Menu {
            ForEach(PixelSpriteRegistry.shared.allSprites) { sprite in
                Button {
                    onChangeSprite(sprite.id)
                } label: {
                    HStack {
                        Text(verbatim: sprite.displayName.localized())
                        if bot.spriteID.canonicalBuiltInID() == sprite.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("更换像素小人", systemImage: "face.smiling")
        }

        Divider()

        Button(action: onDetachActiveSession) {
            Label("拆出当前终端到「终端」区", systemImage: "arrow.up.right.square")
        }
        .disabled(!hasActiveSession)

        Button(action: onRequestRename) {
            Label("重命名…", systemImage: "pencil")
        }

        Divider()

        Button(action: onArchive) {
            Label("归档 Bot", systemImage: "archivebox")
        }

        Button(role: .destructive, action: onDelete) {
            Label("删除 Bot", systemImage: "trash")
        }
    }

    private func approvalMenuItem(_ title: String, mode: ApprovalMode?) -> some View {
        Button {
            onChangeApprovalMode(mode)
        } label: {
            HStack {
                Text(verbatim: title)
                if bot.policy.approvalMode == mode {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    private func quotaMenuItem(_ title: String, strategy: QuotaExhaustedStrategy?) -> some View {
        Button {
            onChangeQuotaStrategy(strategy)
        } label: {
            HStack {
                Text(verbatim: title)
                if bot.policy.quotaStrategy == strategy {
                    Image(systemName: "checkmark")
                }
            }
        }
    }
}
