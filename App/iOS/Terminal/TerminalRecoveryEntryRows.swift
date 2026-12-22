import SSHMonCore
import SwiftUI

// MARK: - Standard iOS Two-Group Recovery Rows (「正在进行」 & 「上次画面」)

/// Standard iOS list row for 「正在进行」 entries (open live sessions + remote managed PTYs).
/// Tapping the row attaches or focuses; secondary actions live strictly in swipe actions & context menu.
struct TerminalActiveRecoveryRow: View {
    let entry: MobileTerminalActiveEntry
    var diffStatBadge: String? = nil
    var quotaSnapshot: AgentQuotaSnapshot? = nil
    var isThisMac: Bool = false
    let onTap: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var capabilities: TerminalRecoveryRowCapabilities {
        TerminalRecoveryRowCapabilities.resolve(for: entry)
    }

    private var isTappable: Bool {
        capabilities.canAttachOrFocus || capabilities.canViewLastScreen
    }

    private var statusMeta: (text: String, symbol: String, tint: Color) {
        if entry.isShareGuest {
            if let expires = entry.shareExpiresAt {
                return ("共享访客 · 到期 \(expires.formatted(date: .omitted, time: .shortened))", "person.badge.clock", MobilePalette.secondary)
            }
            return ("共享访客 · 仅管理", "person.2", MobilePalette.secondary)
        }
        if entry.isPeerOffline {
            if capabilities.canViewLastScreen {
                return ("对端离线 · 可只读查看上次画面", "wifi.slash", MobilePalette.amber)
            }
            return ("对端离线 · 原会话保留", "wifi.slash", MobilePalette.amber)
        }
        if entry.activity == .waitingApproval {
            return ("等待审批", "hand.raised", MobilePalette.amber)
        }
        switch entry.controlRole {
        case .controller:
            return ("可输入 · 本机控制", "keyboard", MobilePalette.pulse)
        case .observer:
            return (entry.canWrite ? "旁观 · 可输入" : "旁观 · 只读", "eye", MobilePalette.secondary)
        case nil:
            return (entry.openSessionID != nil ? "已打开" : "后台运行", "terminal", MobilePalette.secondary)
        }
    }

    private var metadataLine: String {
        var parts: [String] = []
        if !entry.subtitle.isEmpty { parts.append(entry.subtitle) }
        if let osc = entry.terminalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !osc.isEmpty, osc != entry.title {
            parts.append(osc)
        }
        if let started = entry.startedAt {
            parts.append(formattedUptime(since: started))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if isTappable {
                Button(action: onTap) { rowContent }
                    .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isTappable ? .isButton : [])
        .accessibilityHint(capabilities.canViewLastScreen ? "以只读方式查看上次保存的终端画面" : "")
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: entry.title)
                    .font(MobileType.bodyStrong)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                if isThisMac {
                    Text("This Mac")
                        .font(MobileType.monoMicro)
                        .foregroundStyle(MobilePalette.badgePurple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MobilePalette.badgePurple.opacity(0.14), in: Capsule())
                        .fixedSize()
                }
                Spacer(minLength: 4)
                if isTappable {
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                        .accessibilityHidden(true)
                }
            }

            if diffStatBadge != nil || quotaSnapshot != nil {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        badgePills
                    }
                } else {
                    HStack(spacing: 6) {
                        badgePills
                    }
                }
            }

            if !metadataLine.isEmpty {
                Text(verbatim: metadataLine)
                    .font(MobileType.caption)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }

            statusAndRouteRow
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var badgePills: some View {
        if let diffStatBadge {
            Text(verbatim: diffStatBadge)
                .font(MobileType.monoMicro)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(MobilePalette.accentSoft, in: Capsule())
                .fixedSize()
        }
        AgentQuotaPill(snapshot: quotaSnapshot)
    }

    @ViewBuilder
    private var statusAndRouteRow: some View {
        let meta = statusMeta
        let statusView = Label {
            Text(verbatim: meta.text)
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: meta.symbol)
                .font(MobileType.captionStrong)
                .accessibilityHidden(true)
        }
        .foregroundStyle(meta.tint)

        let showRoute = !entry.isPeerOffline && !entry.isShareGuest && entry.routeSource.state != .hidden
        if showRoute {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    statusView
                    RouteBadgeView(source: entry.routeSource, destination: entry.title)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    statusView
                    Spacer(minLength: 4)
                    RouteBadgeView(source: entry.routeSource, destination: entry.title)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else {
            statusView
        }
    }

    private func formattedUptime(since date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(max(1, minutes))m"
    }
}

/// Standard iOS list row for 「上次画面」 entries (verified local checkpoints opened in `.historyOnly`).
struct TerminalHistoryRecoveryRow: View {
    let entry: MobileTerminalHistoryEntry
    let onTap: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var statusLine: (symbol: String, text: String) {
        let timeText = entry.savedAt.formatted(date: .abbreviated, time: .shortened)
        if entry.isHostExitConfirmed {
            return ("checkmark.circle", "已结束 · \(timeText)")
        }
        return ("clock.arrow.circlepath", "上次画面 · \(timeText)")
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: entry.title)
                        .font(MobileType.bodyStrong)
                        .foregroundStyle(MobilePalette.text)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.muted)
                        .accessibilityHidden(true)
                }

                if !entry.subtitle.isEmpty {
                    Text(verbatim: entry.subtitle)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let meta = statusLine
                Label {
                    Text(verbatim: meta.text)
                        .font(MobileType.caption)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: meta.symbol)
                        .font(MobileType.captionStrong)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(MobilePalette.secondary)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("以只读方式查看上次保存的终端画面")
    }
}

/// Non-blocking inline banner shown when one or more remote peers are unreachable.
/// Never misclassifies remote hosted sessions as ended and never blocks browsing local checkpoints.
struct TerminalRecoveryOfflineBannerRow: View {
    let offlineCount: Int
    let onRetry: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    messageBlock
                    retryButton
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    messageBlock
                    Spacer(minLength: 6)
                    retryButton.fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var messageBlock: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.amber)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(offlineCount > 1 ? "\(offlineCount) 台对端节点离线" : "对端节点暂时离线")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text("暂无法同步远端托管会话，原会话身份已保留；仍可只读查看上次画面。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var retryButton: some View {
        Button(action: onRetry) {
            Text("重试")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.accentText)
                .padding(.horizontal, 12)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .background(MobilePalette.accentSoft, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }
}

/// Non-blocking inline loading indicator shown while refreshing remote managed PTYs.
struct TerminalRecoveryLoadingRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            if reduceMotion {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(MobilePalette.secondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
            Text("正在同步托管会话…")
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.secondary)
        }
        .frame(minHeight: MobileMetrics.minTapSize)
        .accessibilityElement(children: .combine)
    }
}
