import SSHMonCore
import SwiftUI

struct TerminalSessionStateLifecycleShowcaseView: View {
    let platformStyle: TerminalSessionStatePlatformStyle
    @Binding var removalResolved: Bool
    @Binding var lastFeedback: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }
    private var supportsTouchGestures: Bool { platformStyle != .macOS }

    private var closeEntryLabel: String {
        switch platformStyle {
        case .macOS: "⌘W"
        case .iPhone: copy.text("左滑 / 更多菜单", "Swipe / More")
        case .iPadSplit: copy.text("⌘W / 左滑 / 更多", "⌘W / Swipe / More")
        }
    }

    private var detachEntryLabel: String {
        switch platformStyle {
        case .macOS: copy.text("菜单栏 / 右键", "Menu / Right-Click")
        case .iPhone: copy.text("长按 / 更多菜单", "Long Press / More")
        case .iPadSplit: copy.text("菜单 / 右键 / 长按", "Menu / Right-Click / Long Press")
        }
    }

    private var forgetEntryLabel: String {
        switch platformStyle {
        case .macOS: copy.text("菜单栏 / 右键", "Menu / Right-Click")
        case .iPhone: copy.text("长按 / 左滑", "Long Press / Swipe")
        case .iPadSplit: copy.text("长按 / 右键 / 左滑", "Long Press / Right-Click / Swipe")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            entryOverviewCard
            confirmationGrid
            outcomeRecoveryCard
        }
    }

    private var entryOverviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: copy.text("操作入口与后果一览", "Actions & Consequences"))
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

            actionDescriptionRow(
                symbol: "xmark",
                title: copy.text("关闭标签（结束进程）", "Close Tab (End Process)"),
                shortcut: closeEntryLabel,
                detail: copy.text(
                    "活跃会话关闭前确认并结束进程；宿主拒绝时保留标签并说明原因。已结束的会话关闭时无需确认。",
                    "Active sessions confirm and end the process; denied closures keep the tab and explain why. Ended sessions close without confirmation."
                ),
                destructive: true
            )
            Divider()
            actionDescriptionRow(
                symbol: "rectangle.portrait.and.arrow.right",
                title: copy.detachSession,
                shortcut: detachEntryLabel,
                detail: copy.text(
                    "写出最终存档后关闭标签，会话进程继续在后台运行，随时可重新接回；不占用 ⌘W。",
                    "Saves final checkpoint and closes the tab while keeping the process running in the background. Does not occupy ⌘W."
                ),
                destructive: false
            )
            Divider()
            actionDescriptionRow(
                symbol: "trash",
                title: copy.forgetSession,
                shortcut: forgetEntryLabel,
                detail: copy.text(
                    "删除历史画面；活跃会话以明确按钮区分「删除历史」（保留后台进程）或「结束进程并删除」。",
                    "Deletes saved history. Active sessions offer explicit buttons for Delete History (keeps process) or End Process & Delete."
                ),
                destructive: true
            )

            if supportsTouchGestures {
                swipePreviewRow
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

    private var swipePreviewRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(verbatim: copy.text("触控滑动与长按操作（热区 ≥ 44 pt）", "Touch Swipe & Long-Press Actions (≥ 44 pt)"))
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    swipeButton(copy.text("分离", "Detach"), symbol: "rectangle.portrait.and.arrow.right", destructive: false)
                    swipeButton(copy.text("关闭", "Close"), symbol: "xmark", destructive: true)
                    swipeButton(copy.text("忘记", "Forget"), symbol: "trash", destructive: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    swipeButton(copy.detachSession, symbol: "rectangle.portrait.and.arrow.right", destructive: false)
                    swipeButton(copy.closeTabActiveMenu, symbol: "xmark", destructive: true)
                    swipeButton(copy.forgetSession, symbol: "trash", destructive: true)
                }
            }
        }
    }

    private func swipeButton(_ title: String, symbol: String, destructive: Bool) -> some View {
        Button {
            lastFeedback = title
        } label: {
            Label(title, systemImage: symbol)
                .airttyConnectionPromptFont(.caption, weight: .semibold)
                .foregroundStyle(destructive ? .white : .primary)
                .frame(minWidth: TerminalSessionStateMetrics.target, minHeight: TerminalSessionStateMetrics.target)
                .padding(.horizontal, 10)
                .contentShape(.rect)
        }
        .buttonStyle(.borderedProminent)
        .tint(destructive ? TerminalSessionStatePalette.destructiveFill : Color.primary.opacity(0.14))
    }

    private var confirmationGrid: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 14) {
                closeActiveConfirmationCard
                forgetConfirmationCard
            }
            VStack(alignment: .leading, spacing: 14) {
                closeActiveConfirmationCard
                forgetConfirmationCard
            }
        }
    }

    private var closeActiveConfirmationCard: some View {
        TerminalSessionStateConfirmationCard(
            title: copy.text("关闭「prod-db 2」并结束进程？", "Close “prod-db 2” and End Process?"),
            message: copy.text(
                "正在运行的进程将被结束且无法恢复。若要保留进程在后台运行，请改用菜单中的「分离」。已结束的会话关闭时无需确认。",
                "The running process will be ended and cannot be resumed. Use Detach from the menu to keep it running. Ended sessions close without confirmation."
            ),
            actions: [
                TerminalSessionStateConfirmationAction(
                    id: "close-and-end",
                    title: copy.closeTabAndEndAction,
                    tone: .destructiveProminent,
                    action: { lastFeedback = copy.closeTabAndEndAction }
                ),
            ],
            cancelAction: { lastFeedback = copy.cancel }
        )
    }

    private var forgetConfirmationCard: some View {
        let actions = TerminalSessionStateForgetChoice.allCases.map { choice in
            let title = copy.title(for: choice, leadsToSecondaryConfirmation: supportsTouchGestures)
            return TerminalSessionStateConfirmationAction(
                id: choice.terminatesProcess ? "forget-end-and-delete" : "forget-delete-history",
                title: title,
                tone: choice.terminatesProcess ? .destructiveProminent : .destructiveSecondary,
                action: { lastFeedback = title }
            )
        }
        return TerminalSessionStateConfirmationCard(
            title: copy.forgetDialogTitle(for: "prod-db 2"),
            message: copy.forgetActiveMessage,
            actions: actions,
            footnote: supportsTouchGestures
                ? copy.text("iOS / iPadOS 点按「结束进程并删除…」后会再弹出二次确认，说明进程将被结束。", "On iOS and iPadOS, choosing End Process & Delete… opens a secondary confirmation.")
                : nil,
            cancelAction: { lastFeedback = copy.cancel }
        )
    }

    private var outcomeRecoveryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: copy.text("宿主拒绝与删除失败重试（§13.8.2）", "Host Denial & Removal Retry"))
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .accessibilityAddTraits(.isHeader)

            TerminalSessionStateInlineNoticeStrip(
                notice: .closeDenied(reason: copy.text("仅控制方或会话所有者可结束此进程。", "Only the controller or session owner can terminate this process.")),
                primaryAction: {},
                dismissAction: {}
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if removalResolved {
                TerminalSessionStateStatusLabel(
                    text: copy.text("已重新删除本地历史存档", "Local Archive Removed"),
                    symbol: "checkmark.circle",
                    subtleBackground: true
                )
            } else {
                TerminalSessionStateInlineNoticeStrip(
                    notice: .removalFailed(hostExitConfirmed: true),
                    primaryAction: { removalResolved = true },
                    dismissAction: {}
                )
                .clipShape(RoundedRectangle(cornerRadius: 8))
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

    private func actionDescriptionRow(
        symbol: String,
        title: String,
        shortcut: String,
        detail: String,
        destructive: Bool
    ) -> some View {
        let color: Color = destructive ? TerminalSessionStatePalette.destructiveText(colorScheme) : .primary
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 10) {
                actionTitleBlock(symbol: symbol, title: title, detail: detail, color: color)
                Spacer(minLength: 8)
                shortcutBadge(shortcut)
            }
            VStack(alignment: .leading, spacing: 6) {
                actionTitleBlock(symbol: symbol, title: title, detail: detail, color: color)
                shortcutBadge(shortcut)
            }
        }
    }

    private func actionTitleBlock(symbol: String, title: String, detail: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.subheadline, weight: .semibold)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail)
                    .airttyConnectionPromptFont(.caption)
                    .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func shortcutBadge(_ text: String) -> some View {
        Text(verbatim: text)
            .airttyConnectionPromptFont(.caption, weight: .medium, design: .monospaced)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .fixedSize(horizontal: false, vertical: true)
    }
}
