import SSHMonCore
import SwiftUI

struct TerminalSessionStateMatrixView: View {
    @Binding var controlDemo: TerminalSessionStateControlKind
    @Binding var restoredConfirmed: Bool
    @Binding var reconnectedDemo: Bool
    @Binding var archiveRetried: Bool
    let openCheckpointDetail: (TerminalSessionStateCheckpointKind) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            section(copy.text("连接与启动恢复（不重复路由徽标）", "Connection & Launch Restore")) {
                matrixRow(copy.text("正在连接", "Connecting")) {
                    HStack(spacing: 8) {
                        RouteBadgeView(route: nil, state: .observing)
                        TerminalSessionStateStatusLabel(text: copy.connecting, symbol: "arrow.triangle.2.circlepath", showsProgress: true)
                    }
                }
                Divider()
                matrixRow(copy.text("断线正在重连", "Reconnecting")) {
                    adaptiveCluster {
                        RouteBadgeView(
                            route: reconnectedDemo ? TerminalSessionStateFixture.directRoute : nil,
                            state: reconnectedDemo ? .observing : .reconnecting(waitedSeconds: 18),
                            reconnect: reconnectedDemo ? nil : { reconnectedDemo = true }
                        )
                        if !reconnectedDemo {
                            TerminalSessionStateStatusLabel(text: copy.text("输入已排队", "Input Queued"), symbol: "keyboard")
                        }
                    }
                }
                Divider()
                matrixRow(copy.text("已断开", "Disconnected")) {
                    RouteBadgeView(route: nil, state: .disconnected)
                }
                Divider()
                matrixRow(copy.text("启动恢复 · 前台", "Launch Restore · Foreground")) {
                    adaptiveCluster {
                        if restoredConfirmed {
                            RouteBadgeView(route: TerminalSessionStateFixture.lanRoute, state: .observing)
                            TerminalSessionStateStatusLabel(text: copy.sessionRestored, symbol: "checkmark.circle")
                        } else {
                            TerminalSessionStateStatusLabel(
                                text: "\(copy.lastScreen("14:32")) · \(copy.reattaching)",
                                symbol: "arrow.triangle.2.circlepath",
                                showsProgress: true
                            )
                        }
                    }
                }
                Divider()
                matrixRow(copy.text("启动恢复 · 后台标签", "Launch Restore · Background Tab")) {
                    TerminalSessionStateStatusLabel(text: copy.backgroundStandby, symbol: "archivebox")
                }
            }

            section(copy.text("旁观与控制权（§14.4 第 1 条）", "Observer & Control Claim")) {
                matrixRow(copy.text("旁观（只读）", "Observer (Read-Only)")) {
                    TerminalSessionStateControlStrip(control: controlDemo, requestAction: advanceControlDemo)
                }
                Divider()
                matrixRow(copy.text("只读时尝试输入（一次性轻提示）", "Typing While Read-Only (One-Shot Hint)")) {
                    TerminalSessionStateInlineNoticeStrip(
                        notice: .readOnlyInputHint,
                        primaryAction: advanceControlDemo,
                        dismissAction: {}
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Divider()
                matrixRow(copy.text("正在申请控制", "Claiming Control")) {
                    TerminalSessionStateControlStrip(control: .requestingControl(controllerDevice: "Mac Studio"), requestAction: {})
                }
                Divider()
                matrixRow(copy.text("获得控制", "Control Granted")) {
                    TerminalSessionStateControlStrip(control: .controlGranted, requestAction: {})
                }
                Divider()
                matrixRow(copy.text("申请被拒绝", "Control Denied")) {
                    TerminalSessionStateControlStrip(
                        control: .controlDenied(reason: copy.text("Mac Studio 仍持有", "Held by Mac Studio")),
                        requestAction: { controlDemo = .requestingControl(controllerDevice: "Mac Studio") }
                    )
                }
                Divider()
                matrixRow(copy.text("旁观（共享可输入）", "Observer (Shared Input)")) {
                    TerminalSessionStateControlStrip(
                        control: .observerSharedWritable(controllerDevice: "Mac Studio"),
                        requestAction: advanceControlDemo
                    )
                }
            }

            section(copy.text("历史只读（§13.9.2）", "History Read-Only")) {
                matrixRow(copy.text("会话已结束", "Session Ended")) {
                    historyRow(title: copy.historyEndedFull)
                }
                Divider()
                matrixRow(copy.text("无法续接（直连历史）", "Unresumable History")) {
                    historyRow(title: copy.historyUnresumable)
                }
                Text(verbatim: copy.historyCapabilities)
                    .airttyConnectionPromptFont(.caption)
                    .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }

            section(copy.text("存档状态与不存档策略（用户裁定 A）", "Archive Status & Policies")) {
                matrixRow(copy.text("正常已保存", "Saved")) {
                    let saved: TerminalSessionStateCheckpointKind = .saved(lastSavedTime: "14:32", usedLabel: "1.4 MB / 64 MB")
                    TerminalSessionStateCheckpointButton(status: saved) { openCheckpointDetail(saved) }
                }
                Divider()
                matrixRow(copy.text("写入失败", "Save Failed")) {
                    let status: TerminalSessionStateCheckpointKind = archiveRetried
                        ? .saved(lastSavedTime: "14:35", usedLabel: "1.4 MB / 64 MB")
                        : .failedIO(lastSavedTime: "14:32")
                    TerminalSessionStateCheckpointButton(status: status) { openCheckpointDetail(status) }
                }
                Divider()
                matrixRow(copy.text("容量受限", "Capacity Limit")) {
                    let status: TerminalSessionStateCheckpointKind = .failedCapacity(lastSavedTime: "14:32", usedLabel: "64 MB / 64 MB")
                    TerminalSessionStateCheckpointButton(status: status) { openCheckpointDetail(status) }
                }
                Divider()
                matrixRow(copy.text("敏感会话（策略）", "Sensitive Session (Policy)")) {
                    TerminalSessionStateCheckpointButton(status: .policySensitive) { openCheckpointDetail(.policySensitive) }
                }
                Divider()
                matrixRow(copy.text("访客会话（策略）", "Guest Session (Policy)")) {
                    let status: TerminalSessionStateCheckpointKind = .policyGuest(ownerDevice: "Mac Studio")
                    TerminalSessionStateCheckpointButton(status: status) { openCheckpointDetail(status) }
                }
            }

            section(copy.text("回放缺口与一次性提示（§3）", "Replay Gap & One-Shot Notices")) {
                TerminalSessionStateInlineNoticeStrip(
                    notice: .restoreGap,
                    primaryAction: { openCheckpointDetail(.saved(lastSavedTime: "14:32", usedLabel: "1.4 MB / 64 MB")) },
                    dismissAction: {}
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
                TerminalSessionStateInlineNoticeStrip(
                    notice: .shellReplaced,
                    primaryAction: {},
                    dismissAction: {}
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func advanceControlDemo() {
        switch controlDemo {
        case .observerReadOnly, .observerSharedWritable, .controlDenied:
            controlDemo = .requestingControl(controllerDevice: "Mac Studio")
        case .requestingControl:
            controlDemo = .controlGranted
        case .controlGranted, .controller:
            controlDemo = .observerReadOnly(controllerDevice: "Mac Studio")
        }
    }

    private func adaptiveCluster<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content() }
            VStack(alignment: .leading, spacing: 6) { content() }
        }
    }

    private func historyRow(title: String) -> some View {
        adaptiveCluster {
            TerminalSessionStateStatusLabel(text: title, symbol: "clock.arrow.circlepath")
            TerminalSessionStateActionButton(
                title: copy.reconnectNewShell,
                symbol: "arrow.clockwise",
                prominent: true,
                action: { restoredConfirmed.toggle() }
            )
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title)
                .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 8, content: content)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TerminalSessionStatePalette.panelFill(colorScheme), in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : 0.14), lineWidth: 1)
                }
        }
    }

    private func matrixRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                Text(verbatim: label)
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                content()
                    .layoutPriority(1)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: label)
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                content()
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
