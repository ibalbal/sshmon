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

    private var isAbnormal: Bool {
        !session.isDemo && (tabState.status == .failed || (session.canvasState.hasStarted && tabState.status == .ended))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }

    private var iconName: String {
        switch tabState.status {
        case .connected, .connecting, .daemonRestarting, .preview:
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
        case .connecting, .daemonRestarting: return .orange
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
                    .help(ms.map { AppLanguageStore.shared.trFormat("终端实时往返延迟：%lld ms", $0) } ?? AppLanguageStore.shared.tr("不可用"))

                Text("·")
                    .foregroundStyle(secondary.opacity(0.55))

                linkModeText
                    .fontWeight(.medium)
                    .foregroundStyle(
                        session.isRelayFallback
                            ? warmAmber
                            : primaryText.opacity(0.88)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(connectedEndpointLabel)

                if !tabState.remoteDirectory.isEmpty {
                    Text("·")
                        .foregroundStyle(secondary.opacity(0.55))
                    Text(tabState.remoteDirectory)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(tabState.remoteDirectory)
                }
            } else {
                Text(AppLanguageStore.shared.tr(session.statusText))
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
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
        .onChange(of: tabState.status) { _, _ in syncBlink() }
    }

    private var linkModeText: some View {
        Text(session.localizedLinkModeText)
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
