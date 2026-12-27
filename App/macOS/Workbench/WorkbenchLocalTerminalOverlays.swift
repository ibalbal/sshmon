import SSHMonCore
import SwiftUI

/// Non-layout-shifting canvas overlays for `LocalPTYSession`:
/// - Sticky command banner floating at top ONLY when scrolled back (`scrollbackDistance > 0`).
/// - Writable constrained size HUD, copy/toast pills (opacity-animated only), and jump-to-latest at bottom-trailing.
struct WorkbenchLocalTerminalCanvasOverlays: View {
    let activeSession: LocalPTYSession

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = (colorScheme == .dark)
        let primaryText = isDark ? Color.white.opacity(0.93) : Color(red: 0.12, green: 0.15, blue: 0.18)
        let secondary = isDark ? Color(red: 0.68, green: 0.71, blue: 0.74) : Color(red: 0.35, green: 0.39, blue: 0.42)
        let lineSeparator = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.10)
        let pillBackground = isDark ? Color(red: 0.16, green: 0.19, blue: 0.22) : Color(red: 0.92, green: 0.94, blue: 0.96)
        let hostOverlay = activeSession.host.overlay
        let hasToastOrCopied = hostOverlay.statusToastMessage != nil || hostOverlay.copiedBannerVisible

        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .allowsHitTesting(false)
                .overlay(alignment: .top) {
                    VStack(spacing: 6) {
                        if !activeSession.isDemo,
                           activeSession.isAwaitingInitialControlClaim,
                           activeSession.isConnecting,
                           activeSession.createFailure == nil {
                            HStack(spacing: 6) {
                                if reduceMotion {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(secondary)
                                } else {
                                    ProgressView().controlSize(.mini)
                                }
                                Text("正在启动本机终端…")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(primaryText.opacity(0.92))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(pillBackground, in: Capsule())
                            .overlay { Capsule().strokeBorder(lineSeparator, lineWidth: 0.75) }
                            .padding(.top, 10)
                            .allowsHitTesting(false)
                        }
                        TerminalStickyCommandBannerSlot(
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
