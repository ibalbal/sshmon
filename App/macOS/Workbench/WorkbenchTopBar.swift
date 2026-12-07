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
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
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
/// - Zero RTT / latency / CPU / RAM digits anywhere in the top bar (telemetry lives in the bottom bar).
/// - Adaptive traffic-light leading inset (`0pt` in full-screen, `68pt` windowed).
/// - Trailing controls are strictly borderless monochrome SF Symbols (`28×28pt` hit targets).
struct WorkbenchTopBar: View {
    let activeNode: WorkbenchNodeItem
    let activeSessionContext: String?
    let activeSessionPose: PixelSpritePose
    let activeSessionRawSpriteID: String?
    let activeNodeSessions: [WorkbenchSidebarSessionEntry]
    let allSessions: [WorkbenchSidebarSessionEntry]
    let selectedSessionID: UUID?
    let activeRemoteTerminal: SSHTerminalSession?
    let activeLocalPTY: LocalPTYSession?
    let availableServers: [ServerDefinition]
    let isFullScreen: Bool
    let pendingCount: Int
    let hasTierCApproval: Bool
    let sidebarVisible: Bool
    let companionVisible: Bool
    let autopilotVisible: Bool
    var orchestrationStore: OrchestrationWorkbenchStore? = nil
    let onToggleSidebar: () -> Void
    let onToggleCompanion: () -> Void
    let onOpenInbox: () -> Void
    let onSelectSession: (UUID, UUID) -> Void
    let onCloseSession: (UUID, UUID) -> Void
    let onInstantNewShell: () -> Void
    let onLaunchPreset: (WorkbenchCommandPreset) -> Void
    let onNewTabInCurrentDirectory: () -> Void
    let onNewWindow: () -> Void
    let onOpenQuickLauncher: () -> Void
    let onOpenCommandPalette: () -> Void
    let onToggleAutopilot: () -> Void
    let onOpenWorktrees: () -> Void
    let onOpenOrchestration: () -> Void
    let onOpenSandboxPlanner: () -> Void
    let onOpenTeamGovernance: () -> Void
    let onOpenAuditSheet: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var displayedTabs: [WorkbenchSidebarSessionEntry] {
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
            PixelSpriteView(
                rawSpriteID: activeSessionRawSpriteID,
                pose: activeSessionPose,
                size: 18,
                isLocal: activeNode.isLocal,
                isPeerDirect: activeNode.isPeerDirect,
                isJump: activeNode.isJump,
                nameHint: activeNode.nameHint,
                isDecorative: true
            )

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

/// Compact session tab chip used in `WorkbenchTopBar` (strictly sprite + name + `20×20pt` `×`, ZERO `ms`).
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

    var body: some View {
        let showClose = isHovered || isSelected
        HStack(spacing: 2) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    PixelSpriteView(
                        rawSpriteID: entry.effectiveRawSpriteID,
                        pose: entry.pose,
                        size: 16,
                        isLocal: entry.node.isLocal,
                        isPeerDirect: entry.node.isPeerDirect,
                        isJump: entry.node.isJump,
                        nameHint: entry.node.nameHint,
                        isDecorative: true
                    )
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
