import AppKit
import SSHMonCore
import SwiftUI

/// Compact single-line (`28pt`) standalone manual terminal row inside the `终端` sidebar section.
/// Calm, pure terminal aesthetic — crisp status dot + `nodeName · cwd/cmd` + hover `×` (NO pixel sprite!).
struct WorkbenchSidebarSessionRow: View {
    let entry: WorkbenchSidebarSessionEntry
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovered = false
    @State private var isCloseHovered = false

    private var statusDotTint: Color {
        if entry.session.isWaitingApproval {
            return entry.session.pendingApproval?.riskTier == .tierC ? MonitorColor.coral : MonitorColor.copper
        }
        if entry.session.turnState == .working { return MonitorColor.mint }
        if entry.session.isOffline || entry.session.turnState == .failed { return MonitorColor.coral }
        if entry.session.isCompletedUnread { return MonitorColor.mint }
        if entry.session.isConnected { return MonitorColor.mint.opacity(0.75) }
        return AirTTYPalette.Ink.tertiary
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotTint)
                .frame(width: 6, height: 6)
                .padding(.leading, 2)
                .accessibilityHidden(true)

            Text(verbatim: entry.compactSingleLineTitle)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? MonitorColor.text : MonitorColor.text.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Spacer(minLength: 4)

            trailingSlot
                .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isCloseHovered = false }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.compactSingleLineTitle)
        .accessibilityValue(entry.session.localizedStatusLabel)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .help("\(entry.compactSingleLineTitle) · \(entry.session.localizedStatusLabel)")
        .contextMenu {
            Button(action: onSelect) {
                Label("切换到此终端", systemImage: "terminal")
            }
            Divider()
            Button(role: .destructive, action: onClose) {
                Label("关闭终端", systemImage: "xmark.circle")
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
            .help("关闭终端 (⌘W)")
            .accessibilityLabel("关闭终端 \(entry.compactSingleLineTitle)")
        } else if entry.session.isWaitingApproval {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(statusDotTint)
                .accessibilityHidden(true)
        } else if entry.session.isCompletedUnread {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(MonitorColor.mint)
                .accessibilityHidden(true)
        } else if entry.session.hasUnreadOutput {
            Circle()
                .fill(MonitorColor.blue)
                .frame(width: 5.5, height: 5.5)
                .accessibilityHidden(true)
        }
    }
}

/// Calm single-line (`28pt`) infrastructure directory row inside the bottom `节点` sidebar section.
///
/// Design invariants:
/// - Calm SF Symbols (`laptopcomputer`, `point.3.connected.trianglepath.dotted`, `network`, `server.rack`)
///   + small online/offline status dot. ZERO pixel sprites!
/// - ZERO `T1/T2/T3` pills and ZERO ticking `ms` RTT digits (latency lives in hover tooltip & bottom bar).
/// - Single-click directly switches to latest standalone terminal OR creates & connects a pure terminal!
struct WorkbenchSidebarNodeRow: View {
    let node: WorkbenchNodeItem
    let standaloneSessionCount: Int
    let isSelected: Bool
    let onSelectNode: () -> Void
    let onInstantNewShell: () -> Void
    let onDispatchBot: () -> Void
    let onOpenSFTP: () -> Void
    let onEditNode: () -> Void
    let onOpenInNewWindow: () -> Void

    @Environment(\.colorScheme) private var connectionColorScheme
    @State private var isHovered = false
    @State private var isAddHovered = false

    private var statusDotTint: Color {
        if node.isLocal { return MonitorColor.mint }
        if node.hasAlert { return MonitorColor.copper }
        return node.isOnline ? MonitorColor.mint : AirTTYPalette.Ink.tertiary.opacity(0.65)
    }

    private var statusAccessibilityValue: String {
        if node.isLocal { return "本机在线" }
        if node.hasAlert { return "异常" }
        return node.isOnline ? "在线" : "离线"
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
        if standaloneSessionCount > 0 {
            parts.append("\(standaloneSessionCount) 个活跃终端")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: node.nodeSymbolName)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle((node.isLocal || node.isOnline) ? MonitorColor.secondary : AirTTYPalette.Ink.tertiary)
                    .frame(width: 17, height: 17)
                Circle()
                    .fill(statusDotTint)
                    .frame(width: 5.5, height: 5.5)
                    .overlay {
                        Circle().strokeBorder(AirTTYPalette.Surface.sidebar, lineWidth: 1.1)
                    }
                    .offset(x: 2, y: 1.5)
            }
            .accessibilityHidden(true)

            Text(verbatim: node.name)
                .font(.system(size: 12.5, weight: (isSelected || node.isLocal) ? .medium : .regular))
                .foregroundStyle((node.isLocal || node.isOnline) ? MonitorColor.text : MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if let serverID = node.serverID,
               AirTTYConnectionPresentation.shared.presentation.waiting.contains(where: {
                   UUID(uuidString: $0.prompt.serverID ?? "") == serverID
               }) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(Color.airttyConnectionAttention(connectionColorScheme))
                    .accessibilityLabel(AirTTYConnectionText.string("attention.needed"))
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
                .help("在 \(node.name) 新建纯终端 (⌘T)")
                .accessibilityLabel("在 \(node.name) 新建终端")
            } else if standaloneSessionCount > 0 {
                Text("\(standaloneSessionCount)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .frame(minWidth: 16, alignment: .trailing)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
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
        .accessibilityValue(statusAccessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .contextMenu {
            Button(action: onInstantNewShell) {
                Label("新建终端  ⌘T", systemImage: "terminal")
            }
            Button(action: onDispatchBot) {
                Label("派 Bot 到此节点…  ⇧⌘B", systemImage: "sparkles")
            }
            if !node.isLocal {
                Button(action: onOpenSFTP) {
                    Label("打开文件 (SFTP)", systemImage: "folder")
                }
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
}
