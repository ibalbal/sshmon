import SSHMonCore
import SwiftUI
import SSHMonShared

/// Bottom floating "Pro Terminal" action bar for `MobileHostDetailView`.
struct HostDetailBottomOpsBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.terminalZoomNamespace) private var terminalZoomNS

    let canConnect: Bool
    let isManualRefreshing: Bool
    let onOpenTerminal: () -> Void
    var onOpenSFTP: (() -> Void)?
    var onOpenPortForwards: (() -> Void)?
    let onConfigureSSH: () -> Void
    let onRefresh: () -> Void

    @State private var openTerminalTrigger = 0
    @State private var manualRefreshTrigger = 0

    var body: some View {
        let title = canConnect ? "打开 SSH 终端" : "配置 SSH 后连接"

        return HStack(spacing: 10) {
            Button {
                openTerminalTrigger += 1
                if canConnect {
                    onOpenTerminal()
                } else {
                    onConfigureSSH()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(canConnect ? ">_" : "KEY")
                        .font(.system(.subheadline, design: .monospaced, weight: .bold))
                    Text(title)
                        .font(MobileType.headline)
                }
                .frame(maxWidth: .infinity)
                .frame(height: MobileMetrics.ctaButtonHeight)
                .background(MobilePalette.ctaFill, in: Capsule())
                .foregroundStyle(MobilePalette.ctaForeground)
                .shadow(
                    color: MobilePalette.ctaFill.opacity(colorScheme == .dark ? 0.32 : 0.24),
                    radius: 14,
                    x: 0,
                    y: 6
                )
            }
            .buttonStyle(PressableButtonStyle())
            .zoomTransitionSource(id: "terminalCover", in: terminalZoomNS)
            .sensoryFeedback(.impact(weight: .medium), trigger: openTerminalTrigger)

            if canConnect, let onOpenSFTP {
                Button(action: onOpenSFTP) {
                    Image(systemName: "folder")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                        .frame(width: MobileMetrics.ctaButtonHeight, height: MobileMetrics.ctaButtonHeight)
                        .liquidGlassChrome(in: Circle(), interactive: true)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("打开 SFTP 文件浏览")
            }

            if canConnect, let onOpenPortForwards {
                Button(action: onOpenPortForwards) {
                    Image(systemName: "globe")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(MobilePalette.text)
                        .frame(width: MobileMetrics.ctaButtonHeight, height: MobileMetrics.ctaButtonHeight)
                        .liquidGlassChrome(in: Circle(), interactive: true)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("打开端口转发与本地 Web 预览")
            }

            Button {
                manualRefreshTrigger += 1
                onRefresh()
            } label: {
                Group {
                    if #available(iOS 18.0, *), !reduceMotion {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 17, weight: .semibold))
                            .symbolEffect(.rotate, isActive: isManualRefreshing)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 17, weight: .semibold))
                            .symbolEffect(.pulse, isActive: isManualRefreshing && !reduceMotion)
                    }
                }
                .foregroundStyle(MobilePalette.text)
                .frame(width: MobileMetrics.ctaButtonHeight, height: MobileMetrics.ctaButtonHeight)
                .liquidGlassChrome(in: Circle(), interactive: true)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(isManualRefreshing)
            .sensoryFeedback(.impact(weight: .light), trigger: manualRefreshTrigger)
            .accessibilityLabel("刷新当前主机遥测数据")
        }
        .padding(.horizontal, MobileMetrics.horizontalPadding)
        .padding(.top, 14)
        .padding(.bottom, MobileMetrics.ctaBottomInset)
        .background {
            LinearGradient(
                stops: [
                    .init(color: MobilePalette.background.opacity(0.0), location: 0.0),
                    .init(color: MobilePalette.background.opacity(0.92), location: 0.28),
                    .init(color: MobilePalette.background, location: 0.56),
                    .init(color: MobilePalette.background, location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}
