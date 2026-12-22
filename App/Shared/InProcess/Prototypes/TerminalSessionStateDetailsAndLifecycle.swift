import SSHMonCore
import SwiftUI

struct TerminalSessionStateCheckpointDetailView: View {
    let sessionName: String
    let status: TerminalSessionStateCheckpointKind
    var showPolicyComparison: Bool = false
    let retryAction: () -> Void
    let closeAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        #if os(macOS)
        ScrollView {
            content
        }
        .frame(
            width: dynamicTypeSize.isAccessibilitySize ? 470 : 430,
            height: showPolicyComparison
                ? (dynamicTypeSize.isAccessibilitySize ? 840 : 650)
                : (dynamicTypeSize.isAccessibilitySize ? 480 : 360)
        )
        #else
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(action: closeAction) {
                    Text(verbatim: copy.close)
                        .airttyConnectionPromptFont(.body, weight: .semibold)
                        .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target)
                        .contentShape(.rect)
                }
                .tint(.primary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            ScrollView {
                content
            }
        }
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionCard(
                title: copy.text("本地存档详情", "Local Archive Details"),
                sessionName: sessionName,
                status: status,
                showsRetry: !status.isPolicyDisabled
            )
            if showPolicyComparison {
                sectionCard(
                    title: copy.text("不存档策略对照（非失败）", "No-Archive Policies (Not Errors)"),
                    sessionName: "vault-prod / shared-guest",
                    status: .policySensitive,
                    showsRetry: false,
                    extraPolicy: copy.text(
                        "访客会话同样遵循不存档策略：共享自 Mac Studio 的终端输出不会写入本机磁盘，不显示为失败。",
                        "Guest sessions follow the same policy: shared terminal output from Mac Studio isn’t written to local disk and never appears as a failure."
                    )
                )
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionCard(
        title: String,
        sessionName: String,
        status: TerminalSessionStateCheckpointKind,
        showsRetry: Bool,
        extraPolicy: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol(for: status))
                    .foregroundStyle(status.hasWarning ? TerminalSessionStatePalette.warningIcon(colorScheme) : .primary)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.headline, weight: .semibold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }

            TerminalSessionStateStatusLabel(
                text: headline(for: status),
                symbol: symbol(for: status),
                warning: status.hasWarning,
                subtleBackground: true
            )

            detailField(copy.text("会话", "Session"), sessionName)
            detailField(copy.text("说明", "Details"), explanation(for: status))
            if let time = savedTimeText(for: status) {
                detailField(copy.text("最近成功保存", "Last Successful Save"), time)
            }
            if let usage = usageText(for: status) {
                detailField(copy.text("本地配额", "Local Storage"), usage)
            }
            if let extraPolicy {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "shield")
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    Text(verbatim: copy.policyGuest)
                        .airttyConnectionPromptFont(.caption, weight: .semibold)
                }
                Text(verbatim: extraPolicy)
                    .airttyConnectionPromptFont(.subheadline)
                    .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsRetry {
                TerminalSessionStateActionButton(
                    title: status.hasWarning ? copy.retrySave : copy.saveNow,
                    symbol: "arrow.clockwise",
                    prominent: true,
                    action: retryAction
                )
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TerminalSessionStatePalette.panelFill(colorScheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : 0.14), lineWidth: 1)
        }
    }

    private func detailField(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
            Text(verbatim: value)
                .airttyConnectionPromptFont(.subheadline)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func symbol(for status: TerminalSessionStateCheckpointKind) -> String {
        switch status {
        case .pending, .saved: "archivebox"
        case .failedIO, .failedCapacity: "exclamationmark.triangle"
        case .policySensitive: "lock.shield"
        case .policyGuest: "shield"
        }
    }

    private func headline(for status: TerminalSessionStateCheckpointKind) -> String {
        switch status {
        case .pending: copy.checkpointPending
        case let .saved(time, _): copy.savedAt(time)
        case let .failedIO(time): copy.notSavedWithTime(time)
        case let .failedCapacity(time, _): copy.notSavedWithTime(time)
        case .policySensitive: copy.policySensitive
        case .policyGuest: copy.policyGuest
        }
    }

    private func explanation(for status: TerminalSessionStateCheckpointKind) -> String {
        switch status {
        case .pending:
            copy.text("正在核对会话归属与存档资格，确认后自动保存本地画面。", "Verifying session ownership before enabling local checkpoints.")
        case .saved:
            copy.text("本地存档正常。强退或重启后可立即显示上次画面并续接原会话。", "Local archive is up to date. Relaunching restores the last screen before reattaching.")
        case .failedIO:
            copy.text("本地写入失败，终端仍正常运行。提示将在失败期间持续保留，下次保存成功后自动消失。", "Local write failed. The terminal stays live and this notice clears on the next successful save.")
        case .failedCapacity:
            copy.text("存档容量已达上限，最新画面未保存。忘记不再需要的历史会话后可释放空间并重试；下次保存成功后自动消失。", "Archive capacity limit reached. Forget unused history sessions to free space, then retry. Clears on next successful save.")
        case .policySensitive:
            copy.text("策略生效（非异常）：此会话标记为敏感会话，按安全策略不写入本地磁盘。", "Policy active (not an error): marked sensitive, so output is never saved to local disk.")
        case let .policyGuest(owner):
            copy.text("策略生效（非异常）：此会话来自 \(owner) 共享，访客侧不保留本地存档。", "Policy active (not an error): guest session shared by \(owner) is not saved locally.")
        }
    }

    private func savedTimeText(for status: TerminalSessionStateCheckpointKind) -> String? {
        switch status {
        case let .saved(time, _):
            copy.text("今天 \(time)", "Today at \(time)")
        case let .failedIO(time), let .failedCapacity(time, _):
            if let time {
                copy.text("今天 \(time)（之后的最新画面未保存）", "Today at \(time) (newer output not saved)")
            } else {
                copy.text("尚无成功保存记录", "No successful save yet")
            }
        case .pending, .policySensitive, .policyGuest:
            nil
        }
    }

    private func usageText(for status: TerminalSessionStateCheckpointKind) -> String? {
        switch status {
        case let .saved(_, used), let .failedCapacity(_, used): used
        default: nil
        }
    }
}

struct TerminalSessionStateConfirmationAction: Identifiable {
    enum Tone: Sendable {
        case destructiveSecondary
        case destructiveProminent
    }

    let id: String
    let title: String
    let tone: Tone
    let action: () -> Void
}

struct TerminalSessionStateConfirmationCard: View {
    let title: String
    let message: String
    let actions: [TerminalSessionStateConfirmationAction]
    var footnote: String? = nil
    let cancelAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title)
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: message)
                .airttyConnectionPromptFont(.subheadline)
                .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                .fixedSize(horizontal: false, vertical: true)

            if let footnote {
                Text(verbatim: footnote)
                    .airttyConnectionPromptFont(.caption)
                    .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    cancelButton(expandsWidth: false)
                    ForEach(actions) { item in
                        destructiveButton(item, expandsWidth: false)
                    }
                }
                VStack(spacing: 8) {
                    ForEach(actions) { item in
                        destructiveButton(item, expandsWidth: true)
                    }
                    cancelButton(expandsWidth: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TerminalSessionStatePalette.panelFill(colorScheme), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.55 : 0.16), lineWidth: 1)
        }
    }

    private func cancelButton(expandsWidth: Bool) -> some View {
        TerminalSessionStateConfirmationButton(
            title: copy.cancel,
            role: .cancel,
            style: .cancel,
            expandsWidth: expandsWidth,
            action: cancelAction
        )
    }

    private func destructiveButton(_ item: TerminalSessionStateConfirmationAction, expandsWidth: Bool) -> some View {
        TerminalSessionStateConfirmationButton(
            title: item.title,
            role: .destructive,
            style: item.tone == .destructiveProminent ? .destructiveProminent : .destructiveSecondary,
            expandsWidth: expandsWidth,
            action: item.action
        )
    }
}

private struct TerminalSessionStateConfirmationButton: View {
    enum Style {
        case cancel
        case destructiveSecondary
        case destructiveProminent
    }

    let title: String
    let role: ButtonRole?
    let style: Style
    let expandsWidth: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovering = false

    var body: some View {
        Button(role: role, action: action) {
            Text(verbatim: title)
                .airttyConnectionPromptFont(.subheadline, weight: style == .cancel ? .medium : .semibold)
                .foregroundStyle(foreground)
                .fixedSize(horizontal: !expandsWidth, vertical: true)
                .frame(
                    minWidth: TerminalSessionStateMetrics.target,
                    maxWidth: expandsWidth ? .infinity : nil,
                    minHeight: TerminalSessionStateMetrics.target
                )
                .padding(.horizontal, 12)
                .background(background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if let border {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(border, lineWidth: 1)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var foreground: Color {
        switch style {
        case .cancel:
            .primary
        case .destructiveSecondary:
            TerminalSessionStatePalette.destructiveText(colorScheme)
        case .destructiveProminent:
            .white
        }
    }

    private var background: Color {
        switch style {
        case .cancel:
            Color.primary.opacity(isHovering ? 0.14 : 0.08)
        case .destructiveSecondary:
            isHovering
                ? TerminalSessionStatePalette.destructiveFill.opacity(0.12)
                : TerminalSessionStatePalette.panelFill(colorScheme)
        case .destructiveProminent:
            TerminalSessionStatePalette.destructiveFill.opacity(isHovering ? 0.90 : 1.0)
        }
    }

    private var border: Color? {
        switch style {
        case .cancel:
            Color.primary.opacity(contrast == .increased ? 0.55 : 0.24)
        case .destructiveSecondary:
            TerminalSessionStatePalette.destructiveText(colorScheme).opacity(contrast == .increased ? 0.90 : 0.55)
        case .destructiveProminent:
            nil
        }
    }
}
