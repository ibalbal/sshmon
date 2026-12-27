import SwiftUI

/// Single view owner for netd notices and daemon lifecycle feedback across
/// Settings, Account/2FA sheets, and Workbench windows (P2-11 patches F.1–F.3).
/// A restart ends local sessions, so it captures an immutable confirmation
/// target when the dialog opens and validates that target inside the
/// controller's serialized lifecycle queue before executing.
struct NetdNoticeCallout: View {
    enum Presentation {
        /// Card callout used inside Settings and Account / 2FA modal sheets.
        case callout
        /// Compact horizontal strip docked at the top of the Workbench stage.
        case workbenchStrip
    }

    static let lifecycleFeedbackAccessibilityIdentifier = "airtty.netdLifecycleFeedback"

    let mesh: MeshDaemonController
    var presentation: Presentation = .callout
    @State private var confirming: NetdRestartConfirmationTarget?
    @State private var isPreparingRestart = false
    @State private var isRetryingRegistration = false

    static func accessibilityIdentifier(for notice: NetdNotice) -> String {
        "airtty.netdNotice.\(notice.accessibilityTag)"
    }

    var body: some View {
        // Subscribe to live display-language switches so notice text, actions,
        // lifecycle feedback, and confirmation copy re-render immediately.
        let _ = AppLanguageStore.shared.resolvedLanguageCode
        let notices = mesh.netdNotices
        let feedback = mesh.daemonLifecycleFeedback
        if !notices.isEmpty || feedback != nil {
            noticeList(notices: notices, feedback: feedback)
                .onChange(of: notices) { _, latest in
                    if let active = confirming, !latest.contains(active.notice) {
                        confirming = nil
                    }
                }
                .confirmationDialog(
                    confirming?.dialogTitle ?? AppLanguageStore.shared.tr("立即重启 AirTTY 后台服务？"),
                    isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                    titleVisibility: .visible,
                    presenting: confirming
                ) { target in
                    Button(target.confirmButtonTitle, role: target.isDestructive ? .destructive : nil) {
                        confirming = nil
                        Task { await mesh.restartNetd(confirmed: target) }
                    }
                    Button(AppLanguageStore.shared.tr("取消"), role: .cancel) { confirming = nil }
                } message: { target in
                    Text(verbatim: target.confirmation)
                }
        }
    }

    @ViewBuilder
    private func noticeList(notices: [NetdNotice], feedback: NetdLifecycleFeedback?) -> some View {
        switch presentation {
        case .callout:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(notices, id: \.self) { notice in
                    calloutRow(for: notice)
                }
                if let feedback {
                    feedbackCalloutRow(feedback)
                }
            }
        case .workbenchStrip:
            VStack(spacing: 0) {
                ForEach(notices, id: \.self) { notice in
                    workbenchStripRow(for: notice)
                }
                if let feedback {
                    feedbackWorkbenchStripRow(feedback)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func calloutRow(for notice: NetdNotice) -> some View {
        let action = mesh.action(for: notice)
        return calloutCard(
            severity: notice.severity,
            message: notice.message,
            accessibilityID: Self.accessibilityIdentifier(for: notice),
            actionTitle: action?.title,
            actionDisabled: action.map(isActionDisabled) ?? false
        ) {
            if let action { perform(action, for: notice) }
        }
    }

    private func feedbackCalloutRow(_ feedback: NetdLifecycleFeedback) -> some View {
        calloutCard(
            severity: feedback.isError ? .warning : .info,
            message: feedback.message,
            accessibilityID: Self.lifecycleFeedbackAccessibilityIdentifier,
            actionTitle: AppLanguageStore.shared.tr("关闭"),
            actionDisabled: false
        ) {
            mesh.clearDaemonLifecycleFeedback()
        }
    }

    private func calloutCard(
        severity: NetdNoticeSeverity,
        message: String,
        accessibilityID: String,
        actionTitle: String?,
        actionDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let tint = tintColor(for: severity)
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbolName(for: severity))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 15)
                .padding(.top, 2)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MonitorColor.text.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(1.5)

                if let actionTitle {
                    Button(actionTitle, action: action)
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                        .disabled(actionDisabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }

    private func workbenchStripRow(for notice: NetdNotice) -> some View {
        let action = mesh.action(for: notice)
        return stripRow(
            severity: notice.severity,
            message: notice.message,
            accessibilityID: Self.accessibilityIdentifier(for: notice),
            actionTitle: action?.title,
            actionDisabled: action.map(isActionDisabled) ?? false
        ) {
            if let action { perform(action, for: notice) }
        }
    }

    private func feedbackWorkbenchStripRow(_ feedback: NetdLifecycleFeedback) -> some View {
        stripRow(
            severity: feedback.isError ? .warning : .info,
            message: feedback.message,
            accessibilityID: Self.lifecycleFeedbackAccessibilityIdentifier,
            actionTitle: AppLanguageStore.shared.tr("关闭"),
            actionDisabled: false
        ) {
            mesh.clearDaemonLifecycleFeedback()
        }
    }

    private func stripRow(
        severity: NetdNoticeSeverity,
        message: String,
        accessibilityID: String,
        actionTitle: String?,
        actionDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let tint = tintColor(for: severity)
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: symbolName(for: severity))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
                .accessibilityHidden(true)

            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(actionDisabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 34)
        .background(tint.opacity(0.08))
        .overlay(alignment: .bottom) {
            tint.opacity(0.24).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }

    private func symbolName(for severity: NetdNoticeSeverity) -> String {
        switch severity {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }

    private func tintColor(for severity: NetdNoticeSeverity) -> Color {
        switch severity {
        case .info: return MonitorColor.blue
        case .warning: return MonitorColor.copper
        }
    }

    private func isActionDisabled(_ action: NetdNoticeAction) -> Bool {
        switch action {
        case .openLoginItemsSettings:
            return false
        case .retryBackgroundRegistration:
            return mesh.isBusy || isRetryingRegistration
        case .restartNetd:
            return mesh.isBusy || isPreparingRestart
        }
    }

    private func perform(_ action: NetdNoticeAction, for notice: NetdNotice) {
        switch action {
        case .openLoginItemsSettings:
            mesh.openLoginItemsSettings()
        case .retryBackgroundRegistration:
            guard !isRetryingRegistration else { return }
            isRetryingRegistration = true
            Task {
                defer { isRetryingRegistration = false }
                await mesh.retryBackgroundRegistration()
            }
        case .restartNetd:
            guard !isPreparingRestart else { return }
            isPreparingRestart = true
            Task {
                defer { isPreparingRestart = false }
                switch await mesh.prepareRestartConfirmation(for: notice) {
                case .ready(let target):
                    guard !Task.isCancelled, mesh.netdNotices.contains(target.notice) else { return }
                    confirming = target
                case .refused(let reason):
                    guard !Task.isCancelled else { return }
                    mesh.setDaemonLifecycleFeedback(.restartRefused, content: reason)
                }
            }
        }
    }
}
