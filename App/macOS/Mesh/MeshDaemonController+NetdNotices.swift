import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Read-only notice/feedback projections and verified restart entry points
/// delegated to `AirTTYNetdLifecycle` (P2-11 F.1–F.3 & NETD-login).
extension MeshDaemonController {
    /// The notices to show, netd's own first: an update waiting to restart
    /// stays visible while background running awaits approval.
    var netdNotices: [NetdNotice] {
        lifecycle.notices(for: status)
    }

    /// Account / peer operation banner (non-lifecycle), scoped to Settings and
    /// Account sheets so it never leaks into Workbench or 2FA chrome and never
    /// overwrites unresolved daemon lifecycle feedback.
    var operationBannerMessage: String { operationBanner?.message ?? "" }
    var operationBannerIsError: Bool { operationBanner?.isError ?? false }

    func setOperationBanner(_ text: String, isError: Bool) {
        operationBanner = text.isEmpty ? nil : OperationBanner(message: text, isError: isError)
    }

    func setDaemonLifecycleFeedback(_ kind: NetdLifecycleFeedback.Kind, content: NetdLifecycleFeedback.Content) {
        lifecycle.setFeedback(kind, content: content)
    }

    func clearOperationBanner() {
        operationBanner = nil
    }

    func clearDaemonLifecycleFeedback() {
        lifecycle.clearFeedback()
    }

    func action(for notice: NetdNotice) -> NetdNoticeAction? {
        lifecycle.action(for: notice)
    }

    /// Local sessions that quitting the App ends: those served by its own child.
    /// A managed netd keeps its sessions when the App quits.
    var sessionsEndingOnQuit: Int {
        lifecycle.sessionsEndingOnQuit(for: status)
    }

    func prepareRestartConfirmation(for notice: NetdNotice) async -> NetdRestartConfirmationPreparation {
        await lifecycle.prepareRestartConfirmation(for: notice)
    }

    @discardableResult
    func restartNetd(confirmed target: NetdRestartConfirmationTarget) async -> Bool {
        await lifecycle.restartNetd(confirmed: target)
    }

    func openLoginItemsSettings() {
        lifecycle.openLoginItemsSettings()
    }

    @discardableResult
    func retryBackgroundRegistration() async -> Bool {
        await lifecycle.retryBackgroundRegistration()
    }
}
