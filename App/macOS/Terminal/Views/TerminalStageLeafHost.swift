import SSHMonCore
import SwiftUI

/// Stable leaf host placing `TerminalEmulatorSurface` at one invariant structural identity across
/// local ↔ remote switches, started ↔ unstarted transitions, and split/single stage composition.
///
/// The terminal canvas ALWAYS occupies 100% of the leaf bounds across all states; interactive
/// control, status, and confirmation capsules float inside `canvasOverlay` so pane height never
/// shifts and zero `SIGWINCH` cascades are triggered.
struct TerminalStageLeafHost<CanvasOverlay: View>: View {
    let paneID: TerminalPaneID
    let terminal: SSHShellView
    let canvasColor: Color
    let isCanvasInteractive: Bool
    @ViewBuilder let canvasOverlay: () -> CanvasOverlay

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            TerminalEmulatorSurface(
                sessionID: paneID,
                view: terminal
            )
            .equatable()
            .allowsHitTesting(isCanvasInteractive)
            .accessibilityHidden(!isCanvasInteractive)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            canvasOverlay()
        }
        .background(canvasColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Reusable remote leaf view composing `TerminalStageLeafHost` (invariant `TerminalEmulatorSurface`
/// identity across single/split and started/unstarted transitions) with floating top-leading,
/// top-trailing, and bottom-trailing overlays.
struct SSHStageLeafView: View {
    let paneSession: SSHTerminalSession
    let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    let hostState: HostState
    let canvasColor: Color
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connectPane: (SSHTerminalSession) -> Void

    var body: some View {
        let hasSplits = splitContainer.hasSplits
        let isFocused = (splitContainer.focusedSessionID == paneSession.id)
        let isBroadcast = splitContainer.isBroadcastInputEnabled
        let accentColor = isBroadcast ? TerminalActivityPalette.broadcastAmber : mint

        TerminalStageLeafHost(
            paneID: paneSession.id,
            terminal: paneSession.terminal,
            canvasColor: canvasColor,
            isCanvasInteractive: paneSession.isCanvasInteractive,
            canvasOverlay: {
                SSHLeafCanvasOverlay(
                    paneSession: paneSession,
                    splitContainer: splitContainer,
                    hostState: hostState,
                    canvasColor: canvasColor,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: mint,
                    pillBackground: pillBackground,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    connectPane: connectPane
                )
            }
        )
        .overlay(alignment: .top) {
            if hasSplits {
                Rectangle()
                    .fill((isFocused || isBroadcast) ? accentColor.opacity(isDark ? 0.78 : 0.86) : Color.clear)
                    .frame(height: isBroadcast ? 2.0 : 1.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            if hasSplits {
                Rectangle()
                    .strokeBorder(
                        isBroadcast
                            ? TerminalActivityPalette.broadcastAmber.opacity(isDark ? 0.55 : 0.65)
                            : (isFocused ? mint.opacity(isDark ? 0.24 : 0.30) : Color.clear),
                        lineWidth: isBroadcast ? 1.25 : 0.75
                    )
                    .allowsHitTesting(false)
            }
        }
        .clipped()
    }
}

struct SSHLeafCanvasOverlay: View {
    let paneSession: SSHTerminalSession
    let splitContainer: TerminalSplitContainer<SSHTerminalSession>
    let hostState: HostState
    let canvasColor: Color
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connectPane: (SSHTerminalSession) -> Void

    var body: some View {
        let isFocused = (splitContainer.focusedSessionID == paneSession.id)
        let hasLeading = splitContainer.hasCrossServerPanes
            || (paneSession.isCanvasInteractive && paneSession.host.overlay.stickyCommandBanner != nil)
        let hasBroadcast = isFocused && splitContainer.isBroadcastInputEnabled && splitContainer.hasSplits
        let hasTrailing = hasBroadcast
            || TerminalSessionStatusBanner.hasVisibleContent(for: paneSession)
            || paneSession.host.overlay.pendingMultilinePaste != nil
            || paneSession.host.overlay.pendingOSC52Clipboard != nil
            || paneSession.linkChrome.pendingLocalhostForward != nil
        ZStack(alignment: .bottomTrailing) {
            if !paneSession.isCanvasInteractive {
                unstartedView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(canvasColor)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if splitContainer.hasSplits {
                            splitContainer.focus(paneSession.id)
                        }
                    }
            }

            TerminalTopFloatingOverlayLayout(
                hasLeading: hasLeading,
                hasTrailing: hasTrailing
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    if splitContainer.hasCrossServerPanes {
                        crossServerBadge(isFocused: isFocused)
                    }
                    if paneSession.isCanvasInteractive {
                        TerminalStickyCommandBannerSlot(
                            host: paneSession.host,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            lineSeparator: lineSeparator
                        )
                    }
                }
            } trailing: {
                VStack(alignment: .trailing, spacing: 6) {
                    if isFocused {
                        TerminalBroadcastSafetySlot(
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            lineSeparator: lineSeparator
                        )
                    }
                    TerminalSessionStatusBanner(
                        session: paneSession,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                    TerminalMultilinePasteSlot(
                        host: paneSession.host,
                        isDark: isDark,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                    TerminalInlineActionPromptsSlot(
                        session: paneSession,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: mint,
                        lineSeparator: lineSeparator
                    )
                }
            }

            TerminalFloatingOverlayPills(
                session: paneSession,
                isDark: isDark,
                primaryText: primaryText,
                mint: mint,
                pillBackground: pillBackground,
                lineSeparator: lineSeparator,
                reduceMotion: reduceMotion,
                focusPane: { splitContainer.focus(paneSession.id) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func crossServerBadge(isFocused: Bool) -> some View {
        let isBroadcast = splitContainer.isBroadcastInputEnabled
        return Button {
            splitContainer.focus(paneSession.id)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(paneSession.tabActivityState.accentTint(mint: mint))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(cleanLabel(paneSession.server.displayName))
                    .font(.system(size: 11, weight: isFocused ? .semibold : .medium))
                    .foregroundStyle(isFocused ? primaryText : secondary)
                    .lineLimit(1)
                if !paneSession.compactDirectoryLabel.isEmpty {
                    Text("· \(paneSession.compactDirectoryLabel)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(secondary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if isBroadcast {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(TerminalActivityPalette.broadcastAmber)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 12, minWidth: 28, minHeight: 28))
        .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 12))
        .accessibilityLabel("切换到 \(cleanLabel(paneSession.server.displayName)) 分屏")
    }

    @ViewBuilder
    private var unstartedView: some View {
        if splitContainer.hasSplits {
            VStack(spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(secondary)
                Text("连接到 " + cleanLabel(paneSession.server.displayName))
                    .font(.system(size: 12, weight: .medium))
                Button(paneSession.isDemo ? "预览分屏" : (paneSession.isPeerDirect ? "启动终端" : "连接 SSH")) {
                    connectPane(paneSession)
                }
                .buttonStyle(.bordered)
                .tint(mint)
                .controlSize(.small)
                .disabled(!paneSession.isDemo && !paneSession.canStartConnection)
            }
        } else {
            let server = hostState.server.id == paneSession.server.id ? hostState.server : paneSession.server
            let symbol = server.isPeerDirect ? "point.3.connected.trianglepath.dotted"
                : (server.jumpChannelID != nil || server.peerNodeID != nil ? "network" : "server.rack")
            VStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(secondary)
                    .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text(cleanLabel(server.displayName))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(primaryText)
                    Group {
                        if paneSession.isDemo {
                            Text("演示终端不会连接服务器")
                        } else if server.isPeerDirect {
                            Text("组网节点")
                        } else {
                            Text(verbatim: server.username.isEmpty ? server.host : "\(server.username)@\(server.host)")
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(secondary)
                }
                Button {
                    connectPane(paneSession)
                } label: {
                    Text(paneSession.isDemo ? "预览终端" : (server.isPeerDirect ? "启动终端" : "连接 SSH"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.onAccent)
                        .padding(.horizontal, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .controlSize(.regular)
                .disabled(!paneSession.isDemo && !paneSession.canStartConnection)
            }
        }
    }
}
