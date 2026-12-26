import SSHMonCore
import SwiftUI

// MARK: - Single-Line Compact Terminal Header Bar (Zero Blank Expansion Anomaly)

struct TerminalSessionHeaderBar: View {
    let presentation: TerminalSessionHeaderPresentation
    let sessionTitle: String
    let routeSource: AirTTYRouteBadgeSource
    var compactPane: Bool = false
    let onRequestControl: () -> Void
    let onResetViewportZoom: () -> Void
    let onReconnectNow: () -> Void
    let onReconnectAsNew: () -> Void
    let onOpenCheckpointDetail: () -> Void
    let onDetach: () -> Void
    let onRequestClose: () -> Void
    let onRequestForget: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var displayedPrimaryAction: TerminalSessionPrimaryAction? {
        presentation.isHistoryOnly ? nil : presentation.primaryAction
    }

    private var hasSecondaryStatusRow: Bool {
        presentation.showsRouteBadge
            || presentation.status != nil
            || displayedPrimaryAction != nil
            || presentation.showsResetViewportZoom
    }

    private func showsArchiveButton(showArchiveLabel: Bool) -> Bool {
        if presentation.isHistoryOnly {
            return presentation.archive.hasWarning
        }
        return showArchiveLabel || presentation.archive.hasWarning || presentation.archive.isPolicyDisabled
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                accessibilityStackedLayout
            } else {
                ViewThatFits(in: .horizontal) {
                    singleLineLayout(showArchiveLabel: true)
                    singleLineLayout(showArchiveLabel: false)
                    compactTwoLineLayout
                    compactWrappedLayout
                }
            }
        }
        .padding(.horizontal, compactPane ? 10 : 14)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
        .animation(TerminalMotion.statusFade(reduceMotion: reduceMotion), value: presentation.status)
    }

    private func singleLineLayout(showArchiveLabel: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            titleLabel(singleLine: true)
            if presentation.showsRouteBadge {
                routeBadge.fixedSize(horizontal: true, vertical: false)
            }
            if let status = presentation.status {
                statusLabel(status, singleLine: true).fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 4)
            if showsArchiveButton(showArchiveLabel: showArchiveLabel) {
                archiveButton(showLabel: showArchiveLabel).fixedSize(horizontal: true, vertical: false)
            }
            if presentation.showsResetViewportZoom {
                resetViewportZoomButton.fixedSize(horizontal: true, vertical: false)
            }
            if let action = displayedPrimaryAction {
                primaryActionButton(action).fixedSize(horizontal: true, vertical: false)
            }
            overflowMenu
        }
    }

    private var compactTitleRow: some View {
        HStack(alignment: .center, spacing: 6) {
            titleLabel(singleLine: true)
            Spacer(minLength: 4)
            if showsArchiveButton(showArchiveLabel: false) {
                archiveButton(showLabel: false).fixedSize(horizontal: true, vertical: false)
            }
            overflowMenu
        }
    }

    private var compactTwoLineLayout: some View {
        VStack(alignment: .leading, spacing: 2) {
            compactTitleRow
            if hasSecondaryStatusRow {
                HStack(alignment: .center, spacing: 8) {
                    if presentation.showsRouteBadge {
                        routeBadge.fixedSize(horizontal: true, vertical: false)
                    }
                    if let status = presentation.status {
                        statusLabel(status, singleLine: true).fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 4)
                    if presentation.showsResetViewportZoom {
                        resetViewportZoomButton.fixedSize(horizontal: true, vertical: false)
                    }
                    if let action = displayedPrimaryAction {
                        primaryActionButton(action).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    /// Guaranteed non-overflowing compact fallback for narrow iPhones (390pt), Split View (320pt),
    /// and large Dynamic Type sizes: wraps status text freely and places >=44pt actions on their own row.
    private var compactWrappedLayout: some View {
        VStack(alignment: .leading, spacing: 4) {
            compactTitleRow
            if presentation.showsRouteBadge || presentation.status != nil {
                HStack(alignment: .top, spacing: 8) {
                    if presentation.showsRouteBadge {
                        routeBadge.fixedSize(horizontal: true, vertical: false)
                    }
                    if let status = presentation.status {
                        statusLabel(status, singleLine: false)
                    }
                }
            }
            if presentation.showsResetViewportZoom || displayedPrimaryAction != nil {
                HStack(alignment: .center, spacing: 8) {
                    Spacer(minLength: 0)
                    if presentation.showsResetViewportZoom {
                        resetViewportZoomButton.fixedSize(horizontal: true, vertical: false)
                    }
                    if let action = displayedPrimaryAction {
                        primaryActionButton(action).fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    private var accessibilityStackedLayout: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                titleLabel(singleLine: false)
                Spacer(minLength: 4)
                if !presentation.isHistoryOnly || presentation.archive.hasWarning {
                    archiveButton(showLabel: false)
                }
                overflowMenu
            }
            if presentation.showsRouteBadge { routeBadge }
            if let status = presentation.status { statusLabel(status, singleLine: false) }
            if presentation.showsResetViewportZoom { resetViewportZoomButton }
            if let action = displayedPrimaryAction { primaryActionButton(action) }
        }
        .padding(.vertical, 4)
    }

    private func titleLabel(singleLine: Bool) -> some View {
        Text(verbatim: sessionTitle)
            .font(compactPane ? MobileType.footnoteStrong : MobileType.subheadlineStrong)
            .foregroundStyle(MobilePalette.text)
            .lineLimit(singleLine ? 1 : 2)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var routeBadge: some View {
        RouteBadgeView(
            source: routeSource,
            destination: sessionTitle,
            reconnect: nil
        )
    }

    private func statusLabel(_ status: TerminalSessionStatusBadge, singleLine: Bool) -> some View {
        HStack(spacing: 5) {
            if status.showsProgress && !reduceMotion {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
                Image(systemName: status.symbol)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(status.isWarning ? MobilePalette.amber : MobilePalette.secondary)
                    .accessibilityHidden(true)
            }
            Text(verbatim: status.label)
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .foregroundStyle(status.isWarning ? MobilePalette.text : MobilePalette.secondary)
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: status.accessibilityText))
    }

    private func archiveButton(showLabel: Bool) -> some View {
        let arch = presentation.archive
        return Button(action: onOpenCheckpointDetail) {
            HStack(spacing: 4) {
                Image(systemName: arch.symbol)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(arch.hasWarning ? MobilePalette.amber : MobilePalette.secondary)
                    .accessibilityHidden(true)
                if showLabel, let compactText = arch.compactLabel {
                    Text(verbatim: compactText)
                        .font(MobileType.monoMicro)
                        .monospacedDigit()
                        .foregroundStyle(arch.hasWarning ? MobilePalette.text : MobilePalette.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, showLabel ? 8 : 6)
            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: arch.accessibilityLabel))
        .accessibilityHint("查看本地存档状态与详情")
    }

    func performTakeoverAction() {
        onRequestControl()
    }

    func performResetViewportZoomAction() {
        onResetViewportZoom()
    }

    private var resetViewportZoomButton: some View {
        headerActionButton(
            title: "适应屏幕",
            symbol: "arrow.up.left.and.arrow.down.right",
            prominent: false,
            action: performResetViewportZoomAction
        )
        .accessibilityHint("恢复终端视图至自动适应屏幕比例")
    }

    @ViewBuilder
    private func primaryActionButton(_ action: TerminalSessionPrimaryAction) -> some View {
        switch action {
        case .requestControl:
            headerActionButton(title: "接管控制", symbol: "hand.raised", prominent: false, action: performTakeoverAction)
        case .requestControlAgain:
            headerActionButton(title: "重新申请", symbol: "hand.raised", prominent: false, action: performTakeoverAction)
        case .reconnectNow:
            headerActionButton(title: "立即重连", symbol: "arrow.clockwise", prominent: false, action: onReconnectNow)
        case .reconnectAsNew:
            headerActionButton(title: "重新连接", symbol: "arrow.clockwise", prominent: true, action: onReconnectAsNew)
        }
    }

    private func headerActionButton(title: String, symbol: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                Text(verbatim: title).font(MobileType.captionStrong).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).font(MobileType.captionStrong).accessibilityHidden(true)
            }
            .foregroundStyle(prominent ? MobilePalette.ctaForeground : MobilePalette.text)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(prominent ? MobilePalette.ctaFill : MobilePalette.elevated, in: Capsule())
            .overlay {
                if !prominent {
                    Capsule().strokeBorder(
                        contrast == .increased ? MobilePalette.strongLine : MobilePalette.line,
                        lineWidth: contrast == .increased ? 1.2 : 0.75
                    )
                }
            }
            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
    }

    private var overflowMenu: some View {
        Menu {
            Button(action: onOpenCheckpointDetail) {
                Label(presentation.archive.fullLabel, systemImage: presentation.archive.symbol)
            }
            Divider()
            if presentation.canDetach {
                Button(action: onDetach) {
                    Label("分离（保留后台运行）", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            Button(role: presentation.requiresCloseConfirmation ? .destructive : nil, action: onRequestClose) {
                Label(presentation.closeMenuTitle, systemImage: "xmark.circle")
            }
            if presentation.canForget {
                Button(role: .destructive, action: onRequestForget) {
                    Label(presentation.forgetMenuTitle, systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("会话状态与生命周期操作")
    }
}

// MARK: - Compact Inline Notice Strip (Zero Blank Vertical Expansion)

struct TerminalSessionNoticeStrip: View {
    let notice: TerminalSessionNotice
    let onPrimaryAction: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    noticeContent
                    actionButtons
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    noticeContent
                    Spacer(minLength: 6)
                    actionButtons.fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(notice.isWarning ? MobilePalette.attentionFill : MobilePalette.elevated)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(contrast == .increased ? MobilePalette.strongLine : MobilePalette.line)
                .frame(height: contrast == .increased ? 1 : 0.5)
        }
    }

    private var noticeContent: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: notice.symbol)
                .font(MobileType.footnoteStrong)
                .foregroundStyle(notice.isWarning ? MobilePalette.amber : MobilePalette.secondary)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: notice.title)
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = notice.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(MobileType.caption)
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            if let actionTitle = notice.primaryActionTitle {
                Button(action: onPrimaryAction) {
                    Text(verbatim: actionTitle)
                        .font(MobileType.captionStrong)
                        .foregroundStyle(notice.usesProminentAction ? MobilePalette.ctaForeground : MobilePalette.text)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            notice.usesProminentAction ? MobilePalette.ctaFill : MobilePalette.surface,
                            in: Capsule()
                        )
                        .overlay {
                            if !notice.usesProminentAction {
                                Capsule().strokeBorder(
                                    contrast == .increased ? MobilePalette.strongLine : MobilePalette.line,
                                    lineWidth: contrast == .increased ? 1.2 : 0.75
                                )
                            }
                        }
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
            }
            if notice.dismissible {
                Button(action: onDismiss) {
                    Text("知道了")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.secondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
