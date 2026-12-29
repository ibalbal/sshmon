import SSHMonCore
import SwiftUI

/// Non-layout-shifting floating canvas overlay hosting the single-mouth Soul Copilot pill
/// at bottom-leading of the terminal canvas (zero terminal frame height mutation).
///
/// Always remains mounted while a terminal pane is active (`isSuppressedByBar` only hides the pill visual)
/// so output/mode observers never miss `[sudo] password:` or `alternateScreen` transitions while the Bar is open,
/// and `.task(id:)` reconciles on initial mount, pane switch, and Bar dismissal.
struct MacCopilotCanvasOverlaySlot: View {
    private struct ReconcileTrigger: Equatable {
        let paneID: TerminalPaneID
        let hasCue: Bool
        let isSuppressedByBar: Bool
    }

    let coordinator: MacCopilotCoordinator
    let attachment: MacCopilotPaneAttachment
    let inputTick: UInt64
    let isSuppressedByBar: Bool
    let isDark: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var primaryText: Color {
        isDark ? Color.white.opacity(0.94) : Color(red: 0.11, green: 0.14, blue: 0.17)
    }

    private var secondaryText: Color {
        isDark ? Color(red: 0.69, green: 0.72, blue: 0.76) : Color(red: 0.34, green: 0.38, blue: 0.42)
    }

    private var surfaceFill: Color {
        isDark ? Color(red: 0.14, green: 0.17, blue: 0.20) : Color(red: 0.94, green: 0.96, blue: 0.97)
    }

    private var borderStroke: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.12)
    }

    var body: some View {
        let cue = coordinator.activeCue(for: attachment.paneID)
        let activeCore = (cue != nil) ? attachment.core() : nil
        let isAltScreen = activeCore?.state.modes.alternateScreen ?? false
        let outputBytes = (cue != nil) ? (activeCore?.metrics.totalParsedBytes ?? 0) : 0
        let trigger = ReconcileTrigger(paneID: attachment.paneID, hasCue: cue != nil, isSuppressedByBar: isSuppressedByBar)

        ZStack(alignment: .bottomLeading) {
            Color.clear.allowsHitTesting(false)

            if let cue, !isAltScreen, !isSuppressedByBar {
                cueCard(for: cue)
                    .padding(.leading, 14)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: cue)
        .task(id: trigger) {
            if cue != nil {
                coordinator.reconcileActiveCueWithLiveOutput(for: attachment)
            }
        }
        .onChange(of: inputTick) { _, _ in
            coordinator.scheduleInputPerception(for: attachment)
        }
        .onChange(of: isAltScreen) { _, enteredAlt in
            if enteredAlt {
                coordinator.evictCueImmediately(for: attachment.paneID)
            }
        }
        .onChange(of: outputBytes) { _, _ in
            if cue != nil {
                coordinator.reconcileActiveCueWithLiveOutput(for: attachment)
            }
        }
    }

    @ViewBuilder
    private func cueCard(for cue: AirTTYCopilotCanvasCue) -> some View {
        switch cue {
        case .riskWarning(_, _, let risk):
            let tint = riskTint(for: risk.level)
            HStack(spacing: 8) {
                Image(systemName: risk.level == .critical ? "octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)

                Text(risk.level.badgeTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)

                Text(verbatim: "\(risk.reason) · \(risk.scope)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                dismissButton(label: "关闭风险提示")
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: 540)
            .background(pillSurface)
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(tint.opacity(0.55), lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(risk.level.badgeTitle)：\(risk.reason)，影响范围 \(risk.scope)")

        case .completion(let anchor, _, let ghostSuffix, let risk):
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.mint)
                    .accessibilityHidden(true)

                HStack(spacing: 0) {
                    Text(verbatim: anchor.promptInput)
                        .foregroundStyle(secondaryText)
                    Text(verbatim: ghostSuffix)
                        .foregroundStyle(primaryText)
                        .fontWeight(.semibold)
                }
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)

                if let risk, risk.level >= .high {
                    Text(risk.level.badgeTitle)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(riskTint(for: risk.level))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(riskTint(for: risk.level).opacity(0.15), in: Capsule())
                }

                Button {
                    coordinator.acceptCanvasCompletion(for: attachment)
                } label: {
                    Text("补全")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MonitorColor.mint)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 36, minHeight: 24)
                        .background(MonitorColor.mint.opacity(isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("将建议补全插入当前输入行")
                .accessibilityLabel("采纳命令补全 \(anchor.promptInput + ghostSuffix)")

                dismissButton(label: "忽略此补全建议")
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: 560)
            .background(pillSurface)
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(borderStroke, lineWidth: 0.75)
            }

        case .failedCommand(_, let cmd, let exitCode, let explanation, let isDiagnosing):
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MonitorColor.copper)
                    .accessibilityHidden(true)

                if isDiagnosing {
                    if !reduceMotion {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                    Text(verbatim: "退出码 \(exitCode) · 正在诊断 \(cmd)…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                } else if let explanation {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "退出码 \(exitCode)：\(explanation.reason)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(primaryText)
                            .lineLimit(2)
                        if let fix = explanation.fixCommand {
                            Text(verbatim: fix)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MonitorColor.mint)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    if explanation.fixCommand != nil {
                        Button {
                            coordinator.acceptFailedCommandFix(for: attachment)
                        } label: {
                            Text("填入修复")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(MonitorColor.mint)
                                .padding(.horizontal, 8)
                                .frame(minWidth: 44, minHeight: 24)
                                .background(MonitorColor.mint.opacity(isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("将修复命令填入终端输入行（不自动回车执行）")
                        .accessibilityLabel("将修复命令填入终端")
                    }
                }

                dismissButton(label: "关闭报错诊断提示")
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .frame(maxWidth: 580)
            .background(pillSurface)
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(MonitorColor.copper.opacity(0.45), lineWidth: 0.85)
            }
        }
    }

    private func dismissButton(label: String) -> some View {
        Button {
            coordinator.dismissCanvasCue(for: attachment)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(secondaryText)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var pillSurface: some View {
        if reduceTransparency {
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(surfaceFill)
        } else {
            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(surfaceFill.opacity(0.94))
        }
    }

    private func riskTint(for level: AirTTYCopilotRiskLevel) -> Color {
        switch level {
        case .low: return MonitorColor.mint
        case .medium: return MonitorColor.copper
        case .high, .critical: return MonitorColor.coral
        }
    }
}
