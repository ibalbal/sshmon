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

    private var isAbnormal: Bool {
        !session.isDemo && (session.status == .failed || (session.hasStarted && session.status == .ended))
    }
    private var shouldBlinkAlert: Bool {
        !reduceMotion && isAbnormal
    }

    private var iconName: String {
        switch session.status {
        case .connected, .connecting, .preview:
            return "bolt.fill"
        case .ended, .failed:
            return "bolt.slash.fill"
        case .idle:
            return "bolt.fill"
        }
    }

    private var iconTint: Color {
        if session.bellActive { return MonitorColor.text }
        if isAbnormal { return .red }
        switch session.status {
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
            return Color(red: 0.98, green: 0.62, blue: 0.22)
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
                .scaleEffect(session.bellActive ? 1.25 : 1.0)
                .opacity(shouldBlinkAlert ? (blinking ? 0.22 : 1.0) : 1.0)
                .shadow(color: isAbnormal ? Color.red.opacity(shouldBlinkAlert && blinking ? 0.1 : 0.55) : .clear, radius: 2.5)

            if session.status == .connected || session.status == .preview {
                let ms = session.latencyMilliseconds
                Text(ms.map { "\(min($0, 9999)) ms" } ?? "-- ms")
                    .monospacedDigit()
                    .fontWeight(.medium)
                    .foregroundStyle(ms.map { latencyTint(for: $0) } ?? secondary.opacity(0.75))
                    .lineLimit(1)
                    .frame(width: 44, alignment: .trailing)
                    .help(ms.map { "终端实时往返延迟：\($0) ms" } ?? "正在测量终端往返延迟…")

                Text("·")
                    .foregroundStyle(secondary.opacity(0.55))

                Text(session.connectionModeLabel)
                    .fontWeight(.medium)
                    .foregroundStyle(
                        session.isRelayFallback
                            ? Color(red: 0.98, green: 0.62, blue: 0.22)
                            : primaryText.opacity(0.88)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(connectedEndpointLabel)

                if session.isRelayFallback, let upgradeAction = session.onUpgradePeerDirect {
                    Button {
                        upgradeAction()
                    } label: {
                        Text("尝试直连")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.98, green: 0.62, blue: 0.22))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("立即发起 P2P 打洞并无缝切换直连")
                }

                if !session.remoteDirectory.isEmpty {
                    Text("·")
                        .foregroundStyle(secondary.opacity(0.55))
                    Text(session.remoteDirectory)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(session.remoteDirectory)
                }
            } else {
                Text(session.statusText)
                    .foregroundStyle(isAbnormal ? Color.red.opacity(0.92) : secondary)
                    .lineLimit(1)
                if !session.message.isEmpty {
                    Text("·")
                    Text(session.message)
                        .foregroundStyle(isAbnormal ? Color.red.opacity(0.85) : secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(session.message)
                }
            }
        }
        .onAppear { syncBlink() }
        .onChange(of: shouldBlinkAlert) { _, _ in syncBlink() }
        .onChange(of: session.status) { _, _ in syncBlink() }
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
