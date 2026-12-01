import AppKit
import Foundation
import SwiftUI
import SSHMonCore

struct SSHLightningStatusIndicator: View {
    let session: SSHTerminalSession
    let primaryText: Color
    let mint: Color
    let secondary: Color
    let reduceMotion: Bool
    @State private var blinking = false

    private var warmAmber: Color {
        Color(red: 0.98, green: 0.62, blue: 0.22)
    }

    private var tabState: TerminalTabState { session.tabState }
    private var overlayState: SSHTerminalSession.ViewportOverlayState { session.overlayState }

    private var isAbnormal: Bool {
        !session.isDemo && (tabState.status == .failed || (session.canvasState.hasStarted && tabState.status == .ended))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }

    private var iconName: String {
        switch tabState.status {
        case .connected, .connecting, .preview:
            return "bolt.fill"
        case .ended, .failed:
            return "bolt.slash.fill"
        case .idle:
            return "bolt.fill"
        }
    }

    private var iconTint: Color {
        if tabState.bellActive { return MonitorColor.text }
        if isAbnormal { return .red }
        switch tabState.status {
        case .connected, .preview: return mint
        case .connecting: return .orange
        case .failed, .ended: return .red
        case .idle: return secondary.opacity(0.45)
        }
    }

    private func latencyTint(for ms: Int) -> Color {
        if ms < 50 {
            return mint
        }
        if ms <= 150 {
            return warmAmber
        }
        return Color(red: 0.95, green: 0.37, blue: 0.37)
    }

    private var connectedEndpointLabel: String {
        if session.isPeerDirect {
            return cleanLabel(session.server.displayName)
        }
        let hostPart = (session.isDemo && session.server.host == "demo.invalid")
            ? cleanLabel(session.server.displayName)
            : cleanLabel(session.server.host)
        return "\(session.userLabel)@\(hostPart)"
    }

    private var isShowingRelayAccent: Bool {
        if case .upgrading = overlayState.directUpgradePhase {
            return true
        }
        return session.isRelayFallback
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(iconTint)
                .scaleEffect(tabState.bellActive ? 1.25 : 1.0)
                .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)

            if tabState.status == .connected || tabState.status == .preview {
                let ms = tabState.latencyMilliseconds
                Text(ms.map { "\(min($0, 9999)) ms" } ?? "-- ms")
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .foregroundStyle(ms.map { latencyTint(for: $0) } ?? secondary.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .help(ms.map { AppLanguageStore.shared.trFormat("终端实时往返延迟：%lld ms", $0) } ?? AppLanguageStore.shared.tr("正在测量终端往返延迟…"))

                Text("·")
                    .foregroundStyle(secondary.opacity(0.55))

                linkModeText
                    .fontWeight(.medium)
                    .foregroundStyle(
                        isShowingRelayAccent
                            ? warmAmber
                            : primaryText.opacity(0.88)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(connectedEndpointLabel)

                directUpgradeStatusItem

                if !tabState.remoteDirectory.isEmpty {
                    Text("·")
                        .foregroundStyle(secondary.opacity(0.55))
                    Text(tabState.remoteDirectory)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(tabState.remoteDirectory)
                }
            } else {
                Text(session.statusText)
                    .foregroundStyle(isAbnormal ? Color.red.opacity(0.92) : secondary)
                    .lineLimit(1)
                if !tabState.message.isEmpty {
                    Text("·")
                    Text(tabState.message)
                        .foregroundStyle(isAbnormal ? Color.red.opacity(0.85) : secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(tabState.message)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: overlayState.directUpgradePhase)
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
        .onChange(of: tabState.status) { _, _ in syncBlink() }
    }

    @ViewBuilder
    private var linkModeText: some View {
        if case .upgrading = overlayState.directUpgradePhase {
            Text("中继连通")
        } else {
            switch session.linkDisplayKind {
            case .meshDirect:
                Text("已直连")
            case .meshRelay:
                Text("中继连通")
            case .jumpSSH:
                Text("跳板 SSH")
            case .directSSH:
                Text("SSH 直连")
            }
        }
    }

    @ViewBuilder
    private var directUpgradeStatusItem: some View {
        switch overlayState.directUpgradePhase {
        case .upgrading:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.62)
                    .frame(width: 9, height: 9)
                Text("正在升级协议…")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(warmAmber)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Color.orange.opacity(0.16), in: Capsule())
            .overlay {
                Capsule().strokeBorder(warmAmber.opacity(0.34), lineWidth: 0.6)
            }
            .fixedSize(horizontal: true, vertical: false)
            .transition(.opacity)
            .help(Text("正在协商点对点加密直连路径，当前会话保持不断流"))

        case .succeeded(let rttMillis):
            HStack(spacing: 3.5) {
                Image(systemName: "checkmark")
                    .font(.system(size: 8, weight: .bold))
                if let rttMillis, rttMillis > 0 {
                    Text("已切换直连 · \(rttMillis) ms")
                        .monospacedDigit()
                } else {
                    Text("已切换直连")
                }
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(mint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(mint.opacity(0.16), in: Capsule())
            .overlay {
                Capsule().strokeBorder(mint.opacity(0.45), lineWidth: 0.6)
            }
            .fixedSize(horizontal: true, vertical: false)
            .transition(.opacity)

        case .fallback(let reason):
            Text("已保持中继")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(secondary.opacity(0.9))
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(secondary.opacity(0.12), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
                .transition(.opacity)
                .help(reason)

        case .idle:
            if session.isRelayFallback && session.canTriggerDirectUpgrade {
                Button {
                    session.triggerDirectUpgrade()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.right.circle.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("升级直连")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                }
                .buttonStyle(TerminalDirectUpgradeCapsuleStyle(tint: warmAmber, reduceMotion: reduceMotion))
                .fixedSize(horizontal: true, vertical: false)
                .transition(.opacity)
                .help(Text("尝试建立点对点加密直连以降低延迟，不断开当前会话"))
            }
        }
    }

    private func syncBlink() {
        guard shouldBlinkAlert else {
            withAnimation(nil) { blinking = false }
            return
        }
        blinking = false
        withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
            blinking = true
        }
    }
}

private struct TerminalDirectUpgradeCapsuleStyle: ButtonStyle {
    let tint: Color
    let reduceMotion: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false
    @State private var cursorPushed = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint.opacity(configuration.isPressed ? 0.95 : 1.0))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Color.orange.opacity(configuration.isPressed ? 0.26 : (hovered ? 0.22 : 0.14)),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        tint.opacity(configuration.isPressed ? 0.55 : (hovered ? 0.45 : 0.24)),
                        lineWidth: 0.65
                    )
            }
            .scaleEffect(!reduceMotion && configuration.isPressed && isEnabled ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.55)
            .contentShape(Capsule())
            .onHover { hovering in
                let activeHover = isEnabled && hovering
                hovered = activeHover
                if activeHover && !cursorPushed {
                    NSCursor.pointingHand.push()
                    cursorPushed = true
                } else if !activeHover && cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .onDisappear {
                hovered = false
                if cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
