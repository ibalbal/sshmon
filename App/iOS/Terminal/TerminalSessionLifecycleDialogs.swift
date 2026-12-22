import Foundation
import Observation
import SSHMonCore
import SwiftUI

// MARK: - Workspace Presentation State (B -> C & Toolbar -> Page Unified Seam)

/// Single `@MainActor` UI state shared between `TerminalTopStrip` and `TerminalSessionPage`
/// so search visibility and workspace sheets have one owner without putting SwiftUI flags on Core controllers.
/// Close outcomes stay owned exclusively by `TerminalSessionCore.lastCloseOutcome` (06C-C #2).
@Observable
@MainActor
final class TerminalWorkspacePresentationState {
    enum CommandKind: Equatable, Sendable {
        case toggleSearch
        case openTextSnapshot
        case openSnippets(parameterSnippet: TerminalSnippet?)
        case openSFTP(initialPath: String?)
        case openPortForward(port: Int?)
    }

    struct ActiveSheet: Identifiable, Equatable, Sendable {
        let id: UInt64
        let sessionID: UUID
        let kind: CommandKind
    }

    private(set) var searchVisibleSessionIDs: Set<UUID> = []
    var activeSheet: ActiveSheet?
    private(set) var transientFeedbackBySessionID: [UUID: String] = [:]
    @ObservationIgnored private var nextCommandID: UInt64 = 0
    @ObservationIgnored private var queuedSheet: ActiveSheet?

    func isSearchVisible(for sessionID: UUID) -> Bool {
        searchVisibleSessionIDs.contains(sessionID)
    }

    func setSearchVisible(_ visible: Bool, for sessionID: UUID) {
        if visible { searchVisibleSessionIDs.insert(sessionID) }
        else { searchVisibleSessionIDs.remove(sessionID) }
    }

    func toggleSearch(for sessionID: UUID) {
        setSearchVisible(!isSearchVisible(for: sessionID), for: sessionID)
    }

    func dispatch(_ kind: CommandKind, to sessionID: UUID) {
        if case .toggleSearch = kind {
            toggleSearch(for: sessionID)
            return
        }
        nextCommandID &+= 1
        let request = ActiveSheet(id: nextCommandID, sessionID: sessionID, kind: kind)
        queuedSheet = nil
        activeSheet = request
    }

    func enqueueAfterDismiss(_ kind: CommandKind, to sessionID: UUID) {
        if case .toggleSearch = kind {
            toggleSearch(for: sessionID)
            return
        }
        nextCommandID &+= 1
        let request = ActiveSheet(id: nextCommandID, sessionID: sessionID, kind: kind)
        if activeSheet == nil {
            activeSheet = request
        } else {
            queuedSheet = request
        }
    }

    func presentQueuedSheetIfNeeded() {
        guard activeSheet == nil, let next = queuedSheet else { return }
        queuedSheet = nil
        activeSheet = next
    }

    func transientFeedback(for sessionID: UUID) -> String? {
        transientFeedbackBySessionID[sessionID]
    }

    func showTransientFeedback(_ message: String, for sessionID: UUID) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transientFeedbackBySessionID[sessionID] = trimmed
    }

    func clearTransientFeedback(for sessionID: UUID) {
        transientFeedbackBySessionID.removeValue(forKey: sessionID)
    }
}

enum TerminalTabRenamePolicy {
    static func normalizedTitle(_ draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Resolves 1-tap clipboard copy payload per HEAD `copySelectionOrScreen()` parity:
/// prefers current selection, falls back to visible screen text off main thread via Core.
@MainActor
enum TerminalSessionClipboardAction {
    static func resolveCopyPayload<Session: MobileTerminalSessionDriving>(from session: Session) async -> String? {
        if let selected = await session.selectedText(), !selected.isEmpty {
            return selected
        }
        let snapshot = await session.captureTextSnapshot(maxScrollbackLines: 0)
        return snapshot.visibleText.isEmpty ? nil : snapshot.visibleText
    }
}

/// Any confirmation payload that carries a `TerminalLifecycleConfirmationSpec` alongside the
/// immutable target context captured when the confirmation dialog opened.
protocol TerminalLifecycleConfirmationPresenting {
    var confirmationSpec: TerminalLifecycleConfirmationSpec { get }
}

/// Immutable confirmation request binding the confirmation dialog to the exact
/// `TerminalAttachmentIdentity` captured when the dialog opened (P2-0506-confirm-target).
struct BoundTerminalLifecycleConfirmation: Equatable, Sendable, TerminalLifecycleConfirmationPresenting {
    let sessionID: UUID
    let spec: TerminalLifecycleConfirmationSpec
    let expectedAttachment: TerminalAttachmentIdentity?

    var confirmationSpec: TerminalLifecycleConfirmationSpec { spec }
}

/// Single owner routing Close Tab & Forget requests strictly per §13.8.2, Ruling D, and
/// P2-0506-confirm-target, shared by `TerminalSessionPage` and `MobileFullScreenTerminalView`.
@MainActor
enum TerminalSessionLifecycleRouter {
    enum CloseDecision: Equatable, Sendable {
        case presentConfirmation(BoundTerminalLifecycleConfirmation)
        case forgetConfirmedExit
        case detachPreservingRecord
    }

    static let targetChangedMessage = "会话已变化，未执行"

    /// Synchronously resolves close action and captures `currentAttachmentIdentity` at user tap / `⌘W`
    /// time (zero async hop before binding confirmation target; P2-0506-confirm-target).
    static func planClose<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation
    ) -> CloseDecision {
        switch presentation.closeBehavior {
        case .confirmAndTerminate:
            guard let expected = session.currentAttachmentIdentity else {
                return .detachPreservingRecord
            }
            return .presentConfirmation(
                BoundTerminalLifecycleConfirmation(
                    sessionID: session.id,
                    spec: .closeActive(title: session.title, canDetach: presentation.canDetach),
                    expectedAttachment: expected
                )
            )
        case .forgetConfirmedExit:
            return .forgetConfirmedExit
        case .preserveUnconfirmedExit, .closeHistoryOnlyPreservingRecord:
            return .detachPreservingRecord
        }
    }

    /// Captures `currentAttachmentIdentity` synchronously when opening the Forget confirmation dialog.
    static func forgetConfirmation<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation
    ) -> BoundTerminalLifecycleConfirmation {
        switch presentation.forgetBehavior {
        case .running:
            if let expected = session.currentAttachmentIdentity {
                return BoundTerminalLifecycleConfirmation(
                    sessionID: session.id,
                    spec: .forgetRunning(title: session.title),
                    expectedAttachment: expected
                )
            }
            return BoundTerminalLifecycleConfirmation(
                sessionID: session.id,
                spec: .forgetHistoryOnly(title: session.title),
                expectedAttachment: nil
            )
        case .historyOnly:
            return BoundTerminalLifecycleConfirmation(
                sessionID: session.id,
                spec: .forgetHistoryOnly(title: session.title),
                expectedAttachment: nil
            )
        case .confirmedEnded:
            return BoundTerminalLifecycleConfirmation(
                sessionID: session.id,
                spec: .forgetHistory(title: session.title),
                expectedAttachment: nil
            )
        }
    }

    static func executeConfirmationAction(
        _ action: TerminalLifecycleConfirmationSpec.ActionKind,
        bound: BoundTerminalLifecycleConfirmation,
        onForget: @escaping (TerminalForgetMode) async -> TerminalForgetOutcome
    ) async -> TerminalForgetOutcome? {
        switch action {
        case .confirmCloseAndTerminate, .forgetAndTerminate:
            guard let expected = bound.expectedAttachment else { return .targetChanged }
            return await onForget(.terminating(expecting: expected))
        case .forgetHistoryOnly, .forgetEndedHistory:
            return await onForget(.historyOnly)
        case .confirmTerminateRemote, .confirmRevokeShare, .cancel:
            return nil
        }
    }
}

/// Single view-layer coordinator for session lifecycle confirmations (`⌘W`, close tab,
/// forget session, unconfirmed-exit history deletion) shared by `MobileFullScreenTerminalView`
/// and `TerminalSessionPage`.
@Observable
@MainActor
final class TerminalSessionConfirmationCoordinator {
    var pendingConfirmation: BoundTerminalLifecycleConfirmation?

    func requestClose<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation,
        onDetach: @escaping () async -> Void,
        onForget: @escaping (TerminalForgetMode) async -> TerminalForgetOutcome
    ) {
        switch TerminalSessionLifecycleRouter.planClose(for: session, presentation: presentation) {
        case .presentConfirmation(let bound):
            pendingConfirmation = bound
        case .forgetConfirmedExit:
            Task { _ = await onForget(.historyOnly) }
        case .detachPreservingRecord:
            Task { await onDetach() }
        }
    }

    func requestForget<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation
    ) {
        pendingConfirmation = TerminalSessionLifecycleRouter.forgetConfirmation(
            for: session,
            presentation: presentation
        )
    }

    func requestForgetHistoryOnly(sessionID: UUID, title: String) {
        pendingConfirmation = BoundTerminalLifecycleConfirmation(
            sessionID: sessionID,
            spec: .forgetHistoryOnly(title: title),
            expectedAttachment: nil
        )
    }

    /// Executes a confirmed dialog action strictly against the `bound` payload passed in by
    /// `TerminalLifecycleConfirmationModifier` (never re-reads `pendingConfirmation`).
    func performConfirmation(
        _ action: TerminalLifecycleConfirmationSpec.ActionKind,
        bound: BoundTerminalLifecycleConfirmation,
        presentationState: TerminalWorkspacePresentationState,
        onForget: @escaping (UUID, TerminalForgetMode) async -> TerminalForgetOutcome
    ) {
        Task {
            let outcome = await TerminalSessionLifecycleRouter.executeConfirmationAction(
                action,
                bound: bound,
                onForget: { mode in await onForget(bound.sessionID, mode) }
            )
            if outcome == .targetChanged {
                presentationState.showTransientFeedback(
                    TerminalSessionLifecycleRouter.targetChangedMessage,
                    for: bound.sessionID
                )
            }
        }
    }
}

/// Native iOS action sheet (`confirmationDialog`) for terminal lifecycle decisions.
/// Passes the exact `activeItem` captured when the dialog opened directly to `onAction`
/// so callers never re-read mutable presentation state after dismissal.
/// Enforces Prototype Defect 1 fix: for active "Forget", the non-destructive "仅删除历史（进程继续运行）"
/// choice stays the default option while "结束进程并删除" is marked `.destructive` and never default.
/// Zero haptics are fired on confirmation presentation (`interaction-motion.md` §3).
struct TerminalLifecycleConfirmationModifier<Item: TerminalLifecycleConfirmationPresenting>: ViewModifier {
    @Binding var item: Item?
    let onAction: (TerminalLifecycleConfirmationSpec.ActionKind, Item) -> Void

    func confirm(_ action: TerminalLifecycleConfirmationSpec.ActionKind, for activeItem: Item) {
        item = nil
        onAction(action, activeItem)
    }

    func body(content: Content) -> some View {
        content.background {
            Color.clear.confirmationDialog(
                item?.confirmationSpec.title ?? "",
                isPresented: Binding(
                    get: { item != nil },
                    set: { if !$0 { item = nil } }
                ),
                titleVisibility: .visible,
                presenting: item
            ) { activeItem in
                ForEach(activeItem.confirmationSpec.actions) { action in
                    if action.isCancel {
                        Button(action.title, role: .cancel) {
                            confirm(.cancel, for: activeItem)
                        }
                    } else if action.isDestructive {
                        Button(action.title, role: .destructive) {
                            confirm(action.kind, for: activeItem)
                        }
                    } else {
                        Button(action.title) {
                            confirm(action.kind, for: activeItem)
                        }
                    }
                }
            } message: { activeItem in
                Text(verbatim: activeItem.confirmationSpec.message)
            }
        }
    }
}

extension View {
    func terminalLifecycleConfirmation<Item: TerminalLifecycleConfirmationPresenting>(
        _ item: Binding<Item?>,
        onAction: @escaping (TerminalLifecycleConfirmationSpec.ActionKind, Item) -> Void
    ) -> some View {
        modifier(TerminalLifecycleConfirmationModifier(item: item, onAction: onAction))
    }
}
