import SSHMonShared
import AppKit
import SwiftUI
import SSHMonCore

/// AppKit drag surface sitting behind empty regions of `WorkbenchTopBar` so dragging
/// moves the window smoothly and double-clicking follows macOS titlebar behavior.
private struct WorkbenchWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else {
                super.mouseDown(with: event)
                return
            }
            if event.clickCount == 2 {
                let action = AirTTYDataRoot.systemPreference("AppleActionOnDoubleClick") as? String ?? "Maximize"
                if action == "Minimize" {
                    window.performMiniaturize(nil)
                } else if action != "None" {
                    window.performZoom(nil)
                }
                return
            }
            window.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.wantsLayer = false
        return view
    }

    func updateNSView(_ nsView: DragView, context: Context) {}
}

/// Single `38pt` native integrated macOS window toolbar for `WorkbenchRootView`.
///
/// Invariants:
/// - The focused pane owns the route badge, including when the tabs are collapsed.
/// - Adaptive traffic-light leading inset (`0pt` in full-screen, `68pt` windowed).
/// - Trailing controls are strictly borderless monochrome SF Symbols (`28×28pt` hit targets).
struct WorkbenchTopBar: View {
    let commandsForTab: (TerminalTabID) -> [MacSessionCommand]
    let activeBot: WorkbenchBot?
    let activeNode: WorkbenchNodeItem
    let activeSessionContext: String?
    let activeNodeSessions: [WorkbenchSidebarSessionEntry]
    let allSessions: [WorkbenchSidebarSessionEntry]
    let selectedSessionID: TerminalTabID?
    let activeRemoteTerminal: SSHTerminalSession?
    let activeLocalPTY: LocalPTYSession?
    let availableServers: [ServerDefinition]
    let isFullScreen: Bool
    let pendingCount: Int
    let hasTierCApproval: Bool
    let sidebarVisible: Bool
    let companionVisible: Bool
    let onToggleSidebar: () -> Void
    let onToggleCompanion: () -> Void
    let onOpenInbox: () -> Void
    let onSelectSession: (UUID, TerminalTabID) -> Void
    let onCloseSession: (UUID, TerminalTabID) -> Void
    let onInstantNewShell: () -> Void
    let onCreateNewBot: () -> Void
    let onNewTabInCurrentDirectory: () -> Void
    let onNewWindow: () -> Void
    let onOpenQuickLauncher: () -> Void
    let onOpenCommandPalette: () -> Void
    let onToggleCommandBar: () -> Void
    let onToggleCopilotBar: () -> Void
    let onOpenWorktrees: () -> Void
    let onOpenOrchestration: () -> Void
    let onOpenSandboxPlanner: () -> Void
    let onOpenTeamGovernance: () -> Void
    let onOpenAuditSheet: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var displayedTabs: [WorkbenchSidebarSessionEntry] {
        guard activeBot == nil else { return [] }
        if !sidebarVisible {
            return allSessions
        }
        return activeNodeSessions.count >= 2 ? activeNodeSessions : []
    }

    var body: some View {
        let pendingTint = hasTierCApproval ? MonitorColor.coral : MonitorColor.copper
        ZStack {
            topBarBackground
            WorkbenchWindowDragArea()

            HStack(spacing: 4) {
                if !isFullScreen {
                    Color.clear
                        .frame(width: WorkbenchLayoutMetrics.trafficLightLeadingInset, height: 1)
                        .allowsHitTesting(false)
                }

                Button(action: onToggleSidebar) {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(sidebarVisible ? MonitorColor.text : MonitorColor.secondary)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("显示 / 隐藏侧边栏 (⌘\\)")
                .accessibilityLabel(sidebarVisible ? "隐藏侧边栏" : "显示侧边栏")

                if !displayedTabs.isEmpty {
                    compactTabStrip(displayedTabs, showNodePrefix: !sidebarVisible)
                } else {
                    activeSessionTitleView
                        .allowsHitTesting(false)
                }

                if let terminal = activeRemoteTerminal {
                    let pane = terminal.splitContainer.displaySession
                    if !pane.isAutoReconnecting && pane.status != .daemonRestarting {
                        RouteBadgeView(source: pane.routeSource, destination: pane.tabServerTitle)
                            .fixedSize()
                    }
                }

                if pendingCount > 0 {
                    Button(action: onOpenInbox) {
                        HStack(spacing: 4) {
                            Image(systemName: hasTierCApproval ? "exclamationmark.shield.fill" : "hand.raised.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(pendingCount)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(pendingTint)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(pendingTint.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(WorkbenchPressableStyle(cornerRadius: 999, minHeight: 22))
                    .help("\(pendingCount) 项待处理审批")
                    .accessibilityLabel("\(pendingCount) 项待处理审批")
                }

                Spacer(minLength: 8)
                    .allowsHitTesting(false)

                AirTTYConnectionAttention()
                trailingControls
            }
            .padding(.horizontal, 10)
        }
        .frame(height: WorkbenchLayoutMetrics.topBarHeight)
        .overlay(alignment: .bottom) {
            AirTTYPalette.Border.divider.frame(height: 1)
        }
    }

    private var activeSessionTitleView: some View {
        HStack(spacing: 7) {
            if let bot = activeBot {
                PixelSpriteView(
                    spriteID: bot.spriteID,
                    pose: bot.spritePose,
                    size: 18,
                    isDecorative: true
                )

                Text(verbatim: bot.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .layoutPriority(1)

                let subtitle = bot.displayHeadline()
                if !subtitle.isEmpty && subtitle != bot.name {
                    Text(verbatim: "·")
                        .font(.system(size: 12))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: subtitle)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(bot.status == .pausedQuota ? MonitorColor.copper : MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                Image(systemName: activeNode.nodeSymbolName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MonitorColor.secondary)
                    .accessibilityHidden(true)

                Text(verbatim: activeNode.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MonitorColor.text)
                    .lineLimit(1)
                    .layoutPriority(1)

                if let ctx = activeSessionContext, !ctx.isEmpty, ctx != activeNode.name {
                    Text(verbatim: "·")
                        .font(.system(size: 12))
                        .foregroundStyle(AirTTYPalette.Ink.tertiary)
                    Text(verbatim: ctx)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(.leading, 4)
        .accessibilityElement(children: .combine)
    }

    private func compactTabStrip(
        _ entries: [WorkbenchSidebarSessionEntry],
        showNodePrefix: Bool
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(entries) { entry in
                        WorkbenchTopBarTabChip(
                            entry: entry,
                            isSelected: entry.id == selectedSessionID,
                            showNodePrefix: showNodePrefix,
                            onSelect: { onSelectSession(entry.node.id, entry.id) },
                            onClose: { onCloseSession(entry.node.id, entry.id) }
                        )
                        .contextMenu { MacSessionMenu(commands: commandsForTab(entry.id)) }
                        .id(entry.id)
                    }
                }
                .padding(.vertical, 5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear {
                if let selectedSessionID {
                    proxy.scrollTo(selectedSessionID, anchor: .trailing)
                }
            }
            .onChange(of: selectedSessionID) { _, nextID in
                guard let nextID else { return }
                proxy.scrollTo(nextID, anchor: .center)
            }
        }
    }

    @ViewBuilder
    private var topBarBackground: some View {
        if reduceTransparency {
            AirTTYPalette.Surface.headerBar
        } else if #available(macOS 26.0, *) {
            ZStack {
                AirTTYPalette.Surface.headerBar.opacity(0.72)
                Rectangle().fill(.ultraThinMaterial)
            }
        } else {
            AirTTYPalette.Surface.headerBar
        }
    }
}

/// Compact standalone terminal tab chip used in `WorkbenchTopBar` (status dot + name + `20×20pt` `×`, ZERO sprites / `ms`).
private struct WorkbenchTopBarTabChip: View {
    let entry: WorkbenchSidebarSessionEntry
    let isSelected: Bool
    let showNodePrefix: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovered = false

    private var labelText: String {
        if showNodePrefix, entry.session.title != entry.node.name {
            return "\(entry.node.name) · \(entry.session.title)"
        }
        return entry.session.title
    }

    private var dotTint: Color {
        if entry.session.isWaitingApproval { return MonitorColor.copper }
        if entry.session.isOffline || entry.session.turnState == .failed { return MonitorColor.coral }
        return entry.session.isConnected ? MonitorColor.mint : AirTTYPalette.Ink.tertiary
    }

    var body: some View {
        let showClose = isHovered || isSelected
        HStack(spacing: 2) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotTint)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(verbatim: labelText)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? MonitorColor.text : MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(0)
                }
                .padding(.leading, 7)
                .padding(.trailing, showClose ? 2 : 8)
                .frame(minWidth: 0, maxWidth: showClose ? 148 : 156, alignment: .leading)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isHovered ? MonitorColor.text : AirTTYPalette.Ink.tertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .layoutPriority(2)
                .padding(.trailing, 3)
                .help("关闭会话 (⌘W)")
                .accessibilityLabel("关闭 \(entry.session.title)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? AirTTYPalette.Surface.segmentThumb : (isHovered ? AirTTYPalette.Surface.hover : Color.clear))
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(AirTTYPalette.Border.card, lineWidth: 0.75)
            }
        }
        .onHover { isHovered = $0 }
        .help(entry.compactSubtitle)
    }
}
