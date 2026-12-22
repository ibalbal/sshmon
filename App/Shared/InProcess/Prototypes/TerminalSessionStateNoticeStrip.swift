import SSHMonCore
import SwiftUI

struct TerminalSessionStateInlineNoticeStrip: View {
    let notice: TerminalSessionStateNoticeKind
    let primaryAction: () -> Void
    let dismissAction: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.locale) private var locale

    private var copy: TerminalSessionStateCopy { .init(locale: locale) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                noticeText
                Spacer(minLength: 8)
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                noticeText
                actions
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TerminalSessionStatePalette.panelFill(colorScheme))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(contrast == .increased ? 0.45 : 0.14))
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var noticeText: some View {
        switch notice {
        case .restoreGap:
            rowLabel(title: copy.restoreGap, detail: nil, symbol: "exclamationmark.circle", warning: false)
        case .shellReplaced:
            rowLabel(title: copy.shellReplaced, detail: nil, symbol: "terminal", warning: false)
        case .readOnlyInputHint:
            rowLabel(title: copy.readOnlyInputHint, detail: nil, symbol: "eye", warning: false)
        case let .closeDenied(reason):
            rowLabel(
                title: copy.text("无法关闭并结束会话 · 已保留标签", "Cannot End Session · Tab Kept"),
                detail: reason,
                symbol: "lock.slash",
                warning: false
            )
        case .terminationUnconfirmed:
            rowLabel(
                title: copy.text("尚未确认进程是否已结束 · 已保留标签与存档", "Process Exit Unconfirmed · Tab and Archive Kept"),
                detail: nil,
                symbol: "exclamationmark.circle",
                warning: false
            )
        case let .removalFailed(hostExitConfirmed):
            rowLabel(
                title: hostExitConfirmed
                    ? copy.text("进程已结束，历史存档删除失败", "Process Ended · Archive Removal Failed")
                    : copy.text("历史存档删除失败", "Archive Removal Failed"),
                detail: hostExitConfirmed
                    ? copy.text("重试仅删除本地存档，不会再次结束进程。", "Retrying only deletes the local archive and won’t terminate again.")
                    : copy.text("重试仅删除本地存档，期间不会写入新存档。", "Retrying only deletes the local archive. No new saves will be written."),
                symbol: "exclamationmark.triangle",
                warning: true
            )
        }
    }

    private func rowLabel(title: String, detail: String?, symbol: String, warning: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .foregroundStyle(warning ? TerminalSessionStatePalette.warningIcon(colorScheme) : TerminalSessionStatePalette.subtleText(colorScheme))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .airttyConnectionPromptFont(.caption, weight: .semibold)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(verbatim: detail)
                        .airttyConnectionPromptFont(.caption2)
                        .foregroundStyle(TerminalSessionStatePalette.subtleText(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 8) {
            switch notice {
            case .restoreGap:
                TerminalSessionStateActionButton(title: copy.details, action: primaryAction)
                TerminalSessionStateActionButton(title: copy.dismiss, action: dismissAction)
            case .readOnlyInputHint:
                TerminalSessionStateActionButton(title: copy.requestControl, symbol: "hand.raised", action: primaryAction)
                TerminalSessionStateActionButton(title: copy.dismiss, action: dismissAction)
            case .removalFailed:
                TerminalSessionStateActionButton(
                    title: copy.retry,
                    prominent: true,
                    accessibilityTitle: copy.text("重试删除存档", "Retry Archive Removal"),
                    action: primaryAction
                )
            case .shellReplaced, .closeDenied, .terminationUnconfirmed:
                TerminalSessionStateActionButton(title: copy.dismiss, action: dismissAction)
            }
        }
    }
}
