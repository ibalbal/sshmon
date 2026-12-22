import Foundation
import Observation
import SSHMonCore
import SwiftUI

// MARK: - Workspace Presentation State (B -> C & Toolbar -> Page Unified Seam)

/// Single `@MainActor` UI state shared between `TerminalTopStrip` and `TerminalSessionPage`
/// so search visibility, workspace sheets, and close-feedback notices have one owner without putting SwiftUI flags on Core controllers.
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
    private(set) var closeFeedbackBySessionID: [UUID: TerminalForgetOutcome] = [:]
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

    func closeFeedback(for sessionID: UUID) -> TerminalForgetOutcome? {
        closeFeedbackBySessionID[sessionID]
    }

    func recordCloseFeedback(_ outcome: TerminalForgetOutcome, for sessionID: UUID) {
        switch outcome {
        case .forgotten, .removalFailed:
            closeFeedbackBySessionID.removeValue(forKey: sessionID)
        case .denied, .terminationUnconfirmed:
            closeFeedbackBySessionID[sessionID] = outcome
        }
    }

    func clearCloseFeedback(for sessionID: UUID) {
        closeFeedbackBySessionID.removeValue(forKey: sessionID)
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

/// Single owner routing Close Tab & Forget requests strictly per §13.8.2 and Ruling D,
/// shared by `TerminalSessionPage` and `MobileFullScreenTerminalView`.
@MainActor
enum TerminalSessionLifecycleRouter {
    /// Returns a confirmation spec when interactive confirmation is required (active session);
    /// otherwise executes the non-destructive / confirmed action directly and records feedback.
    @discardableResult
    static func performClose<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation,
        presentationState: TerminalWorkspacePresentationState,
        onDetach: @escaping () async -> Void,
        onForget: @escaping (Bool) async -> TerminalForgetOutcome
    ) async -> TerminalLifecycleConfirmationSpec? {
        switch presentation.closeBehavior {
        case .confirmAndTerminate:
            return .closeActive(title: session.title, canDetach: presentation.canDetach)
        case .forgetConfirmedExit:
            let outcome = await onForget(false)
            presentationState.recordCloseFeedback(outcome, for: session.id)
            return nil
        case .preserveUnconfirmedExit:
            let outcome = await onForget(true)
            presentationState.recordCloseFeedback(outcome, for: session.id)
            return nil
        case .closeHistoryOnlyPreservingRecord:
            presentationState.clearCloseFeedback(for: session.id)
            await onDetach()
            return nil
        }
    }

    static func forgetConfirmationSpec<Session: MobileTerminalSessionDriving>(
        for session: Session,
        presentation: TerminalSessionHeaderPresentation
    ) -> TerminalLifecycleConfirmationSpec {
        switch presentation.forgetBehavior {
        case .running:
            return .forgetRunning(title: session.title)
        case .historyOnly:
            return .forgetHistoryOnly(title: session.title)
        case .confirmedEnded:
            return .forgetHistory(title: session.title)
        }
    }
}

/// Native iOS action sheet (`confirmationDialog`) for terminal lifecycle decisions.
/// Enforces Prototype Defect 1 fix: for active "Forget", the non-destructive "仅删除历史（进程继续运行）"
/// choice stays the default option while "结束进程并删除" is marked `.destructive` and never default.
/// Zero haptics are fired on confirmation presentation (`interaction-motion.md` §3).
private struct TerminalLifecycleConfirmationModifier: ViewModifier {
    @Binding var spec: TerminalLifecycleConfirmationSpec?
    let onAction: (TerminalLifecycleConfirmationSpec.ActionKind) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            spec?.title ?? "",
            isPresented: Binding(
                get: { spec != nil },
                set: { if !$0 { spec = nil } }
            ),
            titleVisibility: .visible,
            presenting: spec
        ) { activeSpec in
            ForEach(activeSpec.actions) { action in
                if action.isCancel {
                    Button(action.title, role: .cancel) {
                        spec = nil
                        onAction(.cancel)
                    }
                } else if action.isDestructive {
                    Button(action.title, role: .destructive) {
                        spec = nil
                        onAction(action.kind)
                    }
                } else {
                    Button(action.title) {
                        spec = nil
                        onAction(action.kind)
                    }
                }
            }
        } message: { activeSpec in
            Text(verbatim: activeSpec.message)
        }
    }
}

extension View {
    func terminalLifecycleConfirmation(
        _ spec: Binding<TerminalLifecycleConfirmationSpec?>,
        onAction: @escaping (TerminalLifecycleConfirmationSpec.ActionKind) -> Void
    ) -> some View {
        modifier(TerminalLifecycleConfirmationModifier(spec: spec, onAction: onAction))
    }
}
