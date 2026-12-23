import AppKit
import SSHMonCore
import SwiftUI

/// Keep the node action and route popover as separate keyboard and VoiceOver targets.
struct WorkbenchSidebarNodeRow: View {
    let node: WorkbenchNodeItem
    let sessionCount: Int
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
            if node.hasAlert {
                parts.append("异常")
            } else if !node.isOnline {
                parts.append("离线")
            }
        }
        if let summary = node.routeSource.summary(languageCode: AppLanguageStore.shared.resolvedLanguageCode) {
            parts.append(summary)
        }
        if sessionCount > 0 {
            parts.append("\(sessionCount) 个会话")
        }
        return parts.joined(separator: " · ")
    }

    private var nodeHeader: some View {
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

            Text(verbatim: node.isLocal ? "这台 Mac" : node.name)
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
                        .frame(width: 28, height: 28)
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
            } else if sessionCount > 0 {
                Text("\(sessionCount)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    .frame(minWidth: 16, alignment: .trailing)
            }
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
        .onTapGesture {
            if NSApp.currentEvent?.clickCount == 2 { onInstantNewShell() }
            else { onSelectNode() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(node.name)
        .accessibilityValue(statusAccessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onSelectNode() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            nodeHeader
            if node.routeSource.state != .hidden {
                RouteBadgeView(source: node.routeSource, destination: node.name)
                    .padding(.leading, 24)
                    .padding(.bottom, 3)
            }
        }
        .padding(.horizontal, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.selectedSidebar : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isAddHovered = false }
        }
        .help(tooltipSummary)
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
