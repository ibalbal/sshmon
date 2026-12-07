import SSHMonCore
import SSHMonShared
import SwiftUI
import UIKit

/// Regular-width iPad 2-up Split-Pane Workspace supporting:
/// 1. Side-by-side Dual Terminals (same host or cross-server, draggable divider, Broadcast Input pill)
/// 2. Live Host Telemetry + Interactive Terminal (isolated `FleetStore` subscription so Terminal has 0 poll re-renders!)
struct TerminalSplitWorkspaceView: View {
    @Environment(TerminalStore.self) private var terminalStore

    let primarySession: MobileTerminalSessionController
    var previewShowFontHUD: Bool = false

    @State private var dragBaseFraction: Double?

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(320, geo.size.width)
            let dividerWidth: CGFloat = 10
            let clampedFraction = min(0.72, max(0.28, terminalStore.splitFraction))
            let leftWidth = floor((totalWidth - dividerWidth) * clampedFraction)
            let rightWidth = max(140, totalWidth - dividerWidth - leftWidth)

            VStack(spacing: 0) {
                if terminalStore.splitMode == .sideBySideTerminals && terminalStore.isBroadcastInputEnabled {
                    broadcastSafetyBanner
                }

                HStack(spacing: 0) {
                    switch terminalStore.splitMode {
                    case .telemetryAndTerminal:
                        if let hostID = primarySession.serverID {
                            TerminalSplitHostTelemetryPane(hostID: hostID)
                                .frame(width: leftWidth)
                        } else {
                            emptyTelemetryFallback(width: leftWidth)
                        }

                        splitDividerHandle(totalWidth: totalWidth)

                        TerminalSessionPage(
                            session: primarySession,
                            isActive: true,
                            previewShowFontHUD: previewShowFontHUD
                        )
                        .frame(width: rightWidth)

                    case .sideBySideTerminals:
                        let isPrimaryFocused = terminalStore.focusedSplitPane == .primary
                        TerminalSessionPage(
                            session: primarySession,
                            isActive: isPrimaryFocused,
                            previewShowFontHUD: previewShowFontHUD && isPrimaryFocused,
                            onFocusRequested: {
                                terminalStore.focusedSplitPane = .primary
                            }
                        )
                        .frame(width: leftWidth)
                        .overlay(
                            Rectangle()
                                .strokeBorder(
                                    isPrimaryFocused ? MobilePalette.accentText.opacity(0.65) : Color.clear,
                                    lineWidth: 1.5
                                )
                                .allowsHitTesting(false)
                        )

                        splitDividerHandle(totalWidth: totalWidth)

                        if let sec = terminalStore.secondarySession {
                            let isSecondaryFocused = terminalStore.focusedSplitPane == .secondary
                            TerminalSessionPage(
                                session: sec,
                                isActive: isSecondaryFocused,
                                previewShowFontHUD: previewShowFontHUD && isSecondaryFocused,
                                onFocusRequested: {
                                    terminalStore.focusedSplitPane = .secondary
                                }
                            )
                            .frame(width: rightWidth)
                            .overlay(
                                Rectangle()
                                    .strokeBorder(
                                        isSecondaryFocused ? MobilePalette.accentText.opacity(0.65) : Color.clear,
                                        lineWidth: 1.5
                                    )
                                    .allowsHitTesting(false)
                            )
                        } else {
                            emptyRightSplitPrompt(width: rightWidth)
                        }

                    case .diffAndTerminal:
                        TerminalSplitDiffCompanionPane(session: primarySession)
                            .frame(width: leftWidth)

                        splitDividerHandle(totalWidth: totalWidth)

                        TerminalSessionPage(
                            session: primarySession,
                            isActive: true,
                            previewShowFontHUD: previewShowFontHUD
                        )
                        .frame(width: rightWidth)

                    case .sftpAndTerminal:
                        TerminalSplitSFTPCompanionPane(session: primarySession)
                            .frame(width: leftWidth)

                        splitDividerHandle(totalWidth: totalWidth)

                        TerminalSessionPage(
                            session: primarySession,
                            isActive: true,
                            previewShowFontHUD: previewShowFontHUD
                        )
                        .frame(width: rightWidth)

                    case .single:
                        TerminalSessionPage(
                            session: primarySession,
                            isActive: true,
                            previewShowFontHUD: previewShowFontHUD
                        )
                        .frame(width: totalWidth)
                    }
                }
            }
        }
    }

    private var broadcastSafetyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(MobilePalette.amber)
            Text("广播输入已开启 · 键入内容将同步发送至左右两个分屏终端")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer()
            Button("关闭广播") {
                terminalStore.isBroadcastInputEnabled = false
            }
            .font(MobileType.captionStrong)
            .foregroundStyle(MobilePalette.amber)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(MobilePalette.amber.opacity(0.14))
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.amber.opacity(0.35)).frame(height: 0.5)
        }
    }

    private func splitDividerHandle(totalWidth: CGFloat) -> some View {
        ZStack {
            MobilePalette.surface.opacity(0.85)
            Rectangle()
                .fill(MobilePalette.line)
                .frame(width: 0.5)
            Capsule()
                .fill(MobilePalette.muted)
                .frame(width: 3.5, height: 36)
        }
        .frame(width: 10)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if dragBaseFraction == nil {
                        dragBaseFraction = terminalStore.splitFraction
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    let base = dragBaseFraction ?? 0.5
                    let next = min(0.72, max(0.28, base + Double(value.translation.width / max(1, totalWidth))))
                    terminalStore.splitFraction = next
                }
                .onEnded { _ in
                    dragBaseFraction = nil
                }
        )
        .onTapGesture(count: 2) {
            terminalStore.splitFraction = 0.50
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        .accessibilityLabel("拖动调整分屏宽度（双击恢复等宽）")
    }

    private func emptyRightSplitPrompt(width: CGFloat) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(MobilePalette.secondary)
            Text("右侧分屏尚未绑定会话")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
            Button {
                terminalStore.duplicateSessionIntoSplit(primarySession)
            } label: {
                Text("克隆当前主机终端")
                    .font(MobileType.footnoteStrong)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(MobilePalette.terminalBackground)
    }

    private func emptyTelemetryFallback(width: CGFloat) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 26))
                .foregroundStyle(MobilePalette.secondary)
            Text("自定义直连会话暂无主机监控卡片")
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.secondary)
            Button("切换为双终端分屏") {
                terminalStore.duplicateSessionIntoSplit(primarySession)
            }
            .font(MobileType.footnoteStrong)
            .foregroundStyle(MobilePalette.accentText)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(MobilePalette.background)
    }
}

/// Isolated `FleetStore` observer for iPad's Telemetry + Terminal 2-up mode.
/// Keeping `@Environment(FleetStore.self)` strictly inside this leaf view guarantees that
/// 3s/15s fleet snapshot polls NEVER trigger body re-evaluations on `MobileFullScreenTerminalView` or `TerminalSessionPage`!
private struct TerminalSplitHostTelemetryPane: View {
    @Environment(FleetStore.self) private var fleetStore
    let hostID: UUID

    private var host: HostSnapshot {
        fleetStore.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "监控主机", status: .disconnected, sampledAt: nil)
    }

    private var health: HostHealth {
        fleetStore.hostHealth(host)
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(health == .offline ? MobilePalette.coral : MobilePalette.pulse)
                        .frame(width: 8, height: 8)
                    Text(host.name)
                        .font(MobileType.headline)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(1)
                    Spacer()
                    Text("实时遥测伴侣")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.secondary)
                }

                HostDetailEnvironmentStrip(host: host, health: health, liveMetrics: nil)
                HostDetailHardwareSpecGrid(host: host, liveMetrics: nil, isOffline: health == .offline)

                if !host.cpuHistory.isEmpty || !host.memoryHistory.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("近 1 小时负载曲线")
                            .font(MobileType.captionStrong)
                            .foregroundStyle(MobilePalette.secondary)
                        MobileDualSparkline(
                            cpuPoints: host.cpuHistory,
                            memoryPoints: host.memoryHistory
                        )
                        .frame(height: 88)
                    }
                    .padding(12)
                    .serverCard()
                }
            }
            .padding(14)
        }
        .background(MobilePalette.background)
    }
}
