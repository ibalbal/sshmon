import AppKit
import SwiftUI
import SSHMonCore

/// Flat 1-level active session row rendered inside the top `会话` sidebar group (zero tree indentation).
struct WorkbenchSidebarSessionRow: View {
    let entry: WorkbenchSidebarSessionEntry
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovered = false
    @State private var isCloseHovered = false

    private var waitingTint: Color {
        entry.session.pendingApproval?.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper
    }

    var body: some View {
        HStack(spacing: 8) {
            PixelSpriteView(
                rawSpriteID: entry.effectiveRawSpriteID,
                pose: entry.pose,
                size: 20,
                isLocal: entry.node.isLocal,
                isPeerDirect: entry.node.isPeerDirect,
                isJump: entry.node.isJump,
                nameHint: entry.node.nameHint,
                isDecorative: true
            )

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: entry.session.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(verbatim: entry.compactSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            trailingSlot
                .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(minHeight: 38)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isCloseHovered = false }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.session.title)，\(entry.node.name)")
        .accessibilityValue(entry.pose.localizedStatusLabel())
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .help("\(entry.session.title) · \(entry.compactSubtitle) · \(entry.pose.localizedStatusLabel())")
        .contextMenu {
            Button(action: onSelect) {
                Label("切换到此会话", systemImage: "terminal")
            }
            Divider()
            Button(role: .destructive, action: onClose) {
                Label("关闭会话", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var trailingSlot: some View {
        if isHovered {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isCloseHovered ? MonitorColor.text : MonitorColor.secondary)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle().fill(isCloseHovered ? AirTTYPalette.Surface.selectedRow : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isCloseHovered = $0 }
            .help("关闭会话 (⌘W)")
            .accessibilityLabel("关闭会话 \(entry.session.title)")
        } else if entry.session.isWaitingApproval {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(waitingTint)
                .accessibilityHidden(true)
        } else if entry.session.isCompletedUnread {
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(MonitorColor.mint)
                .accessibilityHidden(true)
        } else if entry.session.hasUnreadOutput {
            Circle()
                .fill(MonitorColor.blue)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
        }
    }
}

/// Flat host directory row rendered inside the bottom `节点` sidebar group.
///
/// Design invariants:
/// - Zero `T1 SSH` / `T2 SMLD` / `T3 Mesh` capsule pills.
/// - Zero ticking `ms` RTT or CPU% digits (exact latency lives in hover tooltip & bottom status bar).
/// - Single-click selects node (focusing most recent active session if any, else landing page).
/// - Double-click instantly opens a new shell on this node.
struct WorkbenchSidebarNodeRow: View {
    let node: WorkbenchNodeItem
    let isSelected: Bool
    let onSelectNode: () -> Void
    let onInstantNewShell: () -> Void
    let onOpenQuickLauncher: () -> Void
    let onOpenSFTP: () -> Void
    let onChangeSprite: (String?) -> Void
    let onEditNode: () -> Void
    let onOpenInNewWindow: () -> Void

    @State private var isHovered = false
    @State private var isAddHovered = false

    private var pose: PixelSpritePose { node.aggregatedSpritePose }

    private var showsSubtleStatusDot: Bool {
        !node.isLocal && (node.hasAlert || !node.isOnline)
    }

    private var tooltipSummary: String {
        var parts = [node.name]
        if node.isLocal {
            parts.append("本机")
        } else {
            let endpoint = node.username.isEmpty ? node.subtitle : "\(node.username)@\(node.subtitle)"
            parts.append(endpoint)
            parts.append(node.tier.badgeLabel)
            if let rtt = node.rttMillis, rtt > 0 {
                parts.append("\(rtt)ms")
            }
            if node.hasAlert {
                parts.append("异常")
            } else if !node.isOnline {
                parts.append("离线")
            }
        }
        if !node.sessions.isEmpty {
            parts.append("\(node.sessions.count) 个活跃会话")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            PixelSpriteView(
                rawSpriteID: node.spriteID,
                pose: pose,
                size: 20,
                isLocal: node.isLocal,
                isPeerDirect: node.isPeerDirect,
                isJump: node.isJump,
                nameHint: node.nameHint,
                isDecorative: true
            )

            Text(verbatim: node.name)
                .font(.system(size: 12.5, weight: (isSelected || node.isLocal) ? .semibold : .regular))
                .foregroundStyle(MonitorColor.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if showsSubtleStatusDot {
                Circle()
                    .fill(node.hasAlert ? MonitorColor.copper : AirTTYPalette.Ink.tertiary.opacity(0.75))
                    .frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
            }

            Spacer(minLength: 4)

            if isHovered {
                Button(action: onInstantNewShell) {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isAddHovered ? MonitorColor.text : MonitorColor.secondary)
                        .frame(width: 20, height: 20)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(isAddHovered ? AirTTYPalette.Surface.selectedRow : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isAddHovered = $0 }
                .help("在 \(node.name) 新建终端 (⌘T)")
                .accessibilityLabel("在 \(node.name) 新建终端")
            } else if !node.sessions.isEmpty {
                Text("\(node.sessions.count)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                    .padding(.horizontal, 5.5)
                    .frame(minWidth: 18, minHeight: 16)
                    .background(AirTTYPalette.Surface.subtleFill, in: Capsule())
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(minHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture {
            if NSApp.currentEvent?.clickCount == 2 {
                onInstantNewShell()
            } else {
                onSelectNode()
            }
        }
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isAddHovered = false }
        }
        .help(tooltipSummary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(node.name)
        .accessibilityValue(pose.localizedStatusLabel())
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .contextMenu {
            nodeContextMenu
        }
    }

    @ViewBuilder
    private var nodeContextMenu: some View {
        Button(action: onInstantNewShell) {
            Label("新建终端  ⌘T", systemImage: "terminal")
        }
        Button(action: onOpenQuickLauncher) {
            Label("快速启动预设…  ⌥⌘T", systemImage: "sparkles")
        }
        if !node.isLocal {
            Button(action: onOpenSFTP) {
                Label("打开文件 (SFTP)", systemImage: "folder")
            }
        }
        Divider()
        Menu {
            Button {
                onChangeSprite(nil)
            } label: {
                HStack {
                    Text("自动（按节点特征）")
                    if node.spriteID == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
            Divider()
            ForEach(PixelSpriteRegistry.shared.allSprites) { sprite in
                Button {
                    onChangeSprite(sprite.id.rawValue)
                } label: {
                    HStack {
                        Text(verbatim: sprite.displayName.localized())
                        if node.spriteID == sprite.id.rawValue {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("更换像素小人", systemImage: "face.smiling")
        }
        Divider()
        if !node.isLocal {
            Button(action: onEditNode) {
                Label("编辑节点…", systemImage: "pencil")
            }
        }
        Button(action: onOpenInNewWindow) {
            Label("在新窗口打开", systemImage: "macwindow.badge.plus")
        }
    }
}
