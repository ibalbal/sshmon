import SSHMonCore
import SwiftUI

/// Non-layout-shifting canvas overlays for `LocalPTYSession`:
/// - Top-leading: sticky command banner ONLY when scrolled back (`scrollbackDistance > 0`).
/// - Top-trailing: compact floating Liquid Glass status, shared-guest control, broadcast safety,
///   multiline paste, and OSC 52 confirmation capsules (zero height shift, zero `SIGWINCH`).
/// - Bottom-trailing: writable constrained size HUD, copy/toast pills, and jump-to-latest.
struct WorkbenchLocalTerminalCanvasOverlays: View {
    let activeSession: LocalPTYSession
    var splitContainer: TerminalSplitContainer<LocalPTYSession>? = nil
    var onRestartSession: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let appIsDark = (colorScheme == .dark)
        let isDark = SSHTerminalAppearance.resolvedTheme(from: activeSession.appearanceStore, isDark: appIsDark)
            .resolvesDark(appIsDark: appIsDark)
        let primaryText = isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
        let secondary = isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
        let lineSeparator = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
        let pillBackground = isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
        let hostOverlay = activeSession.host.overlay
        let hasToastOrCopied = hostOverlay.statusToastMessage != nil || hostOverlay.copiedBannerVisible

        let showInitialStartupPill = !activeSession.isDemo
            && activeSession.isAwaitingInitialControlClaim
            && activeSession.isConnecting
            && activeSession.createFailure == nil
        let showBroadcast = splitContainer?.isBroadcastInputEnabled == true
            && splitContainer?.hasSplits == true
            && splitContainer?.focusedSessionID == activeSession.id
        let hasLeading = hostOverlay.stickyCommandBanner != nil
        let hasTrailing = showInitialStartupPill
            || showBroadcast
            || WorkbenchLocalTerminalFloatingStatus.hasVisibleContent(for: activeSession)
            || hostOverlay.pendingMultilinePaste != nil
            || hostOverlay.pendingOSC52Clipboard != nil

        ZStack(alignment: .bottomTrailing) {
            TerminalTopFloatingOverlayLayout(
                hasLeading: hasLeading,
                hasTrailing: hasTrailing
            ) {
                TerminalStickyCommandBannerSlot(
                    host: activeSession.host,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    mint: MonitorColor.mint,
                    lineSeparator: lineSeparator
                )
            } trailing: {
                VStack(alignment: .trailing, spacing: 6) {
                    if showInitialStartupPill {
                        HStack(spacing: 6) {
                            if reduceMotion {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(secondary)
                                    .accessibilityHidden(true)
                            } else {
                                ProgressView().controlSize(.mini).accessibilityHidden(true)
                            }
                            Text("正在启动本机终端…")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(primaryText.opacity(0.92))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .modifier(TerminalFloatingGlassSurface(isDark: isDark, cornerRadius: 15))
                        .allowsHitTesting(false)
                    }

                    if let splitContainer, splitContainer.focusedSessionID == activeSession.id {
                        TerminalBroadcastSafetySlot(
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            lineSeparator: lineSeparator
                        )
                    }

                    WorkbenchLocalTerminalFloatingStatus(
                        activeSession: activeSession,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        onRestartSession: onRestartSession
                    )

                    TerminalMultilinePasteSlot(
                        host: activeSession.host,
                        isDark: isDark,
                        secondary: secondary,
                        mint: MonitorColor.mint,
                        lineSeparator: lineSeparator
                    )

                    MacTerminalOSC52PromptSlot(
                        host: activeSession.host,
                        isDark: isDark,
                        primaryText: primaryText,
                        secondary: secondary,
                        mint: MonitorColor.mint,
                        lineSeparator: lineSeparator
                    )
                }
            }

            VStack(alignment: .trailing, spacing: 0) {
                TerminalViewportFitHUD(
                    fit: activeSession.viewportFit,
                    isDark: isDark,
                    primaryText: primaryText,
                    secondary: secondary,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion
                )
                .padding(.trailing, 16)
                .padding(.bottom, 6)

                Group {
                    if hasToastOrCopied {
                        HStack(spacing: 8) {
                            if let toast = hostOverlay.statusToastMessage {
                                Text(toast)
                                    .font(.system(size: 11, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .foregroundStyle(primaryText.opacity(0.95))
                                    .background(pillBackground, in: Capsule())
                                    .overlay { Capsule().strokeBorder(MonitorColor.mint.opacity(0.45), lineWidth: 0.75) }
                                    .transition(.opacity)
                            }
                            if hostOverlay.copiedBannerVisible {
                                Label("已复制", systemImage: "checkmark")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .foregroundStyle(isDark ? Color.white : primaryText)
                                    .background(MonitorColor.mint.opacity(isDark ? 0.24 : 0.16), in: Capsule())
                                    .overlay { Capsule().strokeBorder(MonitorColor.mint.opacity(0.55), lineWidth: 0.75) }
                                    .transition(.opacity)
                            }
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hasToastOrCopied)

                JumpToLatestOverlay(hint: .init(count: activeSession.core?.historyOutputCount)) {
                    activeSession.terminal.returnToLatest()
                    activeSession.terminal.requestFocusWhenAttached()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
