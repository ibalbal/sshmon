import SSHMonCore
import SwiftTerm
import SwiftUI
import UIKit

/// Single terminal pane view strictly consuming `MobileTerminalSessionDriving` (zero live `Terminal` reads,
/// zero duplicate state, zero terminal-content animation).
struct TerminalSessionPage<Session: MobileTerminalSessionDriving, TerminalContent: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private struct DeferredAttachTaskID: Equatable, Hashable {
        let sessionID: UUID
        let isVisible: Bool
        let isAwaitingDeferredAttach: Bool
    }

    let session: Session
    let isActive: Bool
    let isVisible: Bool
    var compactPane: Bool = false
    var previewShowFontHUD: Bool = false
    let presentationState: TerminalWorkspacePresentationState
    let onFocusRequested: () -> Void
    let onRequestDetach: () async -> Void
    let onRequestForget: (TerminalForgetMode) async -> TerminalForgetOutcome
    let onRequestReconnectAsNew: () async -> Result<UUID, AirTTYConnError>
    @ViewBuilder let terminalContent: () -> TerminalContent

    @State private var showingFontSizeHUD = false
    @State private var fontHUDDismissTask: Task<Void, Never>?
    @State private var disconnectWarningTrigger = 0
    @State private var fontBoundaryTrigger = 0
    @State private var copyFeedbackTrigger = 0

    @State private var searchQuery: String = ""
    @State private var searchCaseSensitive: Bool = false
    @State private var searchRegex: Bool = false
    @State private var searchTask: Task<Void, Never>?
    @State private var dismissedPortBannerPort: Int?
    @State private var dismissedInputDeniedNotice = false
    @State private var showingCheckpointDetail = false
    @State private var showingRestoreGapDetail = false
    @State private var confirmationCoordinator: TerminalSessionConfirmationCoordinator

    init(
        session: Session,
        isActive: Bool,
        isVisible: Bool,
        compactPane: Bool = false,
        previewShowFontHUD: Bool = false,
        presentationState: TerminalWorkspacePresentationState,
        confirmationCoordinator: TerminalSessionConfirmationCoordinator = TerminalSessionConfirmationCoordinator(),
        onFocusRequested: @escaping () -> Void,
        onRequestDetach: @escaping () async -> Void,
        onRequestForget: @escaping (TerminalForgetMode) async -> TerminalForgetOutcome,
        onRequestReconnectAsNew: @escaping () async -> Result<UUID, AirTTYConnError>,
        @ViewBuilder terminalContent: @escaping () -> TerminalContent
    ) {
        self.session = session
        self.isActive = isActive
        self.isVisible = isVisible
        self.compactPane = compactPane
        self.previewShowFontHUD = previewShowFontHUD
        self.presentationState = presentationState
        _confirmationCoordinator = State(initialValue: confirmationCoordinator)
        self.onFocusRequested = onFocusRequested
        self.onRequestDetach = onRequestDetach
        self.onRequestForget = onRequestForget
        self.onRequestReconnectAsNew = onRequestReconnectAsNew
        self.terminalContent = terminalContent
    }

    static func makeConfirmationModifier(
        coordinator: TerminalSessionConfirmationCoordinator,
        presentationState: TerminalWorkspacePresentationState,
        onRequestForget: @escaping (TerminalForgetMode) async -> TerminalForgetOutcome
    ) -> TerminalLifecycleConfirmationModifier<BoundTerminalLifecycleConfirmation> {
        TerminalLifecycleConfirmationModifier(
            item: Bindable(coordinator).pendingConfirmation
        ) { action, bound in
            coordinator.performConfirmation(
                action,
                bound: bound,
                presentationState: presentationState,
                onForget: { _, mode in await onRequestForget(mode) }
            )
        }
    }

    private var presentation: TerminalSessionHeaderPresentation {
        TerminalSessionHeaderPresentation.make(
            from: session,
            dismissedInputDeniedNotice: dismissedInputDeniedNotice
        )
    }

    private var isEndedLink: Bool {
        if case .ended = session.state.link { return true }
        return false
    }

    private var isSearchBarVisible: Bool {
        presentationState.isSearchVisible(for: session.id)
    }

    private var scrolledLinesFromBottom: Int {
        max(0, session.state.scroll.bottomLine - session.state.scroll.topLine)
    }

    private var showsJumpToLatestButton: Bool {
        session.state.scroll.isUserScrolling || scrolledLinesFromBottom > 0 || session.state.scroll.unseenLinesBelow > 0
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if isSearchBarVisible {
                    TerminalSearchBar(
                        query: $searchQuery,
                        caseSensitive: $searchCaseSensitive,
                        useRegex: $searchRegex,
                        summary: session.searchSummary,
                        onPrevious: { Task { _ = await session.moveSearch(.previous) } },
                        onNext: { Task { _ = await session.moveSearch(.next) } },
                        onClose: { closeSearchBar() }
                    )
                }

                if let pending = session.pendingMultilinePaste {
                    TerminalMultilinePasteBar(
                        item: pending,
                        onConfirm: { session.confirmPendingMultilinePaste() },
                        onCancel: { session.cancelPendingMultilinePaste() }
                    )
                }

                if case .clipboardCopyRequest(let requestID, let preview) = session.pendingPresentationEvent?.kind {
                    TerminalOSC52ClipboardBar(
                        preview: preview,
                        onConfirm: {
                            session.confirmClipboardCopy(id: requestID)
                            copyFeedbackTrigger += 1
                        },
                        onCancel: { session.cancelClipboardCopy(id: requestID) }
                    )
                }

                if let port = session.state.detectedLocalhostPort,
                   port != dismissedPortBannerPort,
                   !isEndedLink,
                   !session.state.isHistoryOnly {
                    TerminalLocalhostPortBanner(
                        port: port,
                        onPreview: { presentationState.dispatch(.openPortForward(port: port), to: session.id) },
                        onDismiss: { dismissedPortBannerPort = port }
                    )
                }

                TerminalSessionHeaderBar(
                    presentation: presentation,
                    sessionTitle: session.title,
                    routeSource: session.routeSource,
                    compactPane: compactPane,
                    onRequestControl: { Task { _ = await session.requestControl() } },
                    onReconnectNow: { session.reconnectNow() },
                    onReconnectAsNew: { handleReconnectAsNew() },
                    onOpenCheckpointDetail: { showingCheckpointDetail = true },
                    onDetach: { Task { await onRequestDetach() } },
                    onRequestClose: { handleRequestClose() },
                    onRequestForget: { handleRequestForget() }
                )

                if let feedback = presentationState.transientFeedback(for: session.id) {
                    TerminalTransientFeedbackBar(message: feedback) {
                        presentationState.clearTransientFeedback(for: session.id)
                    }
                }

                if let notice = presentation.notice {
                    TerminalSessionNoticeStrip(
                        notice: notice,
                        onPrimaryAction: { handleNoticePrimaryAction(notice.kind) },
                        onDismiss: { handleNoticeDismiss(notice.kind) }
                    )
                }

                AirTTYWaitingForAuthentication(owner: session.id)

                if let denial = presentation.streamDenial {
                    AirTTYConnectionStatusView(
                        state: .streamDenied(denial.reason ?? .notPermitted, .terminal),
                        host: session.title,
                        denialDetail: denial.detail
                    )
                    .padding(8)
                }

                // Opaque terminal canvas: zero animations on terminal content (`interaction-motion.md` §2).
                ZStack(alignment: .bottomTrailing) {
                    terminalContent()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .simultaneousGesture(TapGesture().onEnded { onFocusRequested() })

                    if showsJumpToLatestButton {
                        jumpToLatestButton
                            .padding(12)
                            .transition(.opacity)
                    }
                }
                .animation(TerminalMotion.statusFade(reduceMotion: reduceMotion), value: showsJumpToLatestButton)

                if session.state.isHistoryOnly {
                    TerminalHistoryReadOnlyBar(
                        canReconnectAsNew: session.canReconnectAsNew,
                        onToggleSearch: { toggleSearchBar() },
                        onCopySelection: { copyCurrentSelection() },
                        onReconnectAsNew: { handleReconnectAsNew() }
                    )
                }
            }

            if showingFontSizeHUD || previewShowFontHUD {
                TerminalFontSizeHUD(
                    effectiveFontSize: session.effectiveFontSize,
                    temporaryFontSizeOffset: session.temporaryFontSizeOffset
                )
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .animation(TerminalMotion.statusFade(reduceMotion: reduceMotion), value: showingFontSizeHUD)
        .task(id: DeferredAttachTaskID(
            sessionID: session.id,
            isVisible: isVisible,
            isAwaitingDeferredAttach: session.isAwaitingDeferredAttach && session.directoryActions.contains(.attach)
        )) {
            if isVisible && session.isAwaitingDeferredAttach && session.directoryActions.contains(.attach) {
                _ = await session.attachIfDeferred()
            }
        }
        .onChange(of: session.pendingPresentationEvent, initial: true) { _, event in
            guard let event else { return }
            handlePresentationEvent(event)
        }
        .onChange(of: isSearchBarVisible) { _, visible in
            if !visible {
                searchTask?.cancel()
                searchQuery = ""
            }
        }
        .onChange(of: searchQuery) { _, _ in scheduleSearch() }
        .onChange(of: searchCaseSensitive) { _, _ in scheduleSearch() }
        .onChange(of: searchRegex) { _, _ in scheduleSearch() }
        .onChange(of: isEndedLink) { wasEnded, nowEnded in
            if !wasEnded && nowEnded && isActive {
                disconnectWarningTrigger += 1
            }
        }
        .onChange(of: session.state.inputNotice) { _, _ in dismissedInputDeniedNotice = false }
        .onChange(of: session.fontHUDRevision) { _, _ in presentFontHUD() }
        .onChange(of: session.fontBoundaryHitCount) { _, _ in fontBoundaryTrigger += 1 }
        .onDisappear {
            searchTask?.cancel()
            fontHUDDismissTask?.cancel()
        }
        .sensoryFeedback(.warning, trigger: disconnectWarningTrigger)
        .sensoryFeedback(.impact(flexibility: .rigid), trigger: fontBoundaryTrigger)
        .sensoryFeedback(.success, trigger: copyFeedbackTrigger)
        .modifier(
            Self.makeConfirmationModifier(
                coordinator: confirmationCoordinator,
                presentationState: presentationState,
                onRequestForget: onRequestForget
            )
        )
        .sheet(isPresented: $showingCheckpointDetail) {
            TerminalCheckpointDetailSheet(
                sessionTitle: session.title,
                status: session.state.checkpoint,
                policy: session.checkpointPolicy,
                onSaveNow: { await session.saveCheckpoint() },
                onDismiss: { showingCheckpointDetail = false }
            )
        }
        .sheet(isPresented: $showingRestoreGapDetail) {
            TerminalRestoreGapDetailSheet(
                sessionTitle: session.title,
                onDismiss: { showingRestoreGapDetail = false }
            )
        }
    }

    private var jumpToLatestButton: some View {
        let unseen = session.state.scroll.unseenLinesBelow
        let labelText = if unseen > 0 {
            "回到最新 (+\(unseen))"
        } else if scrolledLinesFromBottom > 0 {
            "回到最新 (-\(scrolledLinesFromBottom))"
        } else {
            "回到最新"
        }
        return Button {
            session.scrollToBottom()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.to.line.compact")
                    .accessibilityHidden(true)
                Text(verbatim: labelText)
            }
            .font(MobileType.captionStrong)
            .monospacedDigit()
            .padding(.horizontal, 13)
            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
            .background(MobilePalette.surface.opacity(0.96), in: Capsule())
            .foregroundStyle(MobilePalette.text)
            .overlay(
                Capsule().strokeBorder(
                    contrast == .increased ? MobilePalette.strongLine : MobilePalette.line,
                    lineWidth: contrast == .increased ? 1.25 : 0.75
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(Text(verbatim: labelText))
    }

    private func handlePresentationEvent(_ event: MobileTerminalPresentationEvent) {
        switch event.kind {
        case .toggleSearch:
            toggleSearchBar()
            session.consumePresentationEvent(id: event.id)
        case .openTextSnapshot:
            presentationState.dispatch(.openTextSnapshot, to: session.id)
            session.consumePresentationEvent(id: event.id)
        case .openSnippets(let parameterSnippet):
            presentationState.dispatch(.openSnippets(parameterSnippet: parameterSnippet), to: session.id)
            session.consumePresentationEvent(id: event.id)
        case .openPortForward(let port):
            presentationState.dispatch(.openPortForward(port: port), to: session.id)
            session.consumePresentationEvent(id: event.id)
        case .clipboardCopyRequest:
            // Remains active until confirmed, cancelled, or timed out by the controller.
            break
        case .deliveryFailed(let reason):
            presentationState.showTransientFeedback(reason, for: session.id)
            session.consumePresentationEvent(id: event.id)
        }
    }

    private func toggleSearchBar() {
        if isSearchBarVisible {
            closeSearchBar()
        } else {
            presentationState.setSearchVisible(true, for: session.id)
        }
    }

    private func closeSearchBar() {
        searchTask?.cancel()
        searchQuery = ""
        presentationState.setSearchVisible(false, for: session.id)
        Task { _ = await session.search(nil) }
        if !session.state.isHistoryOnly {
            _ = session.requestHostFocus()
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let queryText = searchQuery
        let caseSensitive = searchCaseSensitive
        let regex = searchRegex
        searchTask = Task { @MainActor in
            if queryText.isEmpty {
                _ = await session.search(nil)
            } else {
                _ = await session.search(TerminalSearchQuery(text: queryText, caseSensitive: caseSensitive, isRegex: regex))
            }
        }
    }

    private func copyCurrentSelection() {
        Task { @MainActor in
            if let text = await session.selectedText(), !text.isEmpty {
                UIPasteboard.general.string = text
                copyFeedbackTrigger += 1
            } else {
                presentationState.dispatch(.openTextSnapshot, to: session.id)
            }
        }
    }

    private func handleReconnectAsNew() {
        Task {
            if case .failure(let error) = await onRequestReconnectAsNew() {
                let msg = error.message.isEmpty ? "无法开启新会话，请检查网络连接。" : error.message
                presentationState.showTransientFeedback(msg, for: session.id)
            }
        }
    }

    func handleRequestClose() {
        confirmationCoordinator.requestClose(
            for: session,
            presentation: presentation,
            onDetach: onRequestDetach
        )
    }

    func handleRequestForget() {
        confirmationCoordinator.requestForget(for: session, presentation: presentation)
    }

    private func handleNoticePrimaryAction(_ kind: TerminalSessionNotice.Kind) {
        switch kind {
        case .removalFailed:
            Task { _ = await onRequestForget(.historyOnly) }
        case .terminationUnconfirmed:
            confirmationCoordinator.requestForgetHistoryOnly(sessionID: session.id, title: session.title)
        case .readOnlyInputHint:
            Task { _ = await session.requestControl() }
        case .restoreGap:
            showingRestoreGapDetail = true
        case .reconnectFailed:
            session.reconnectNow()
        case .closeDenied, .shellReplaced, .inputDiscarded:
            break
        }
    }

    private func handleNoticeDismiss(_ kind: TerminalSessionNotice.Kind) {
        switch kind {
        case .restoreGap:
            session.clearRestoreGap()
        case .shellReplaced:
            session.clearShellReplacedNotice()
        case .reconnectFailed:
            session.clearReconnectFailure()
        case .readOnlyInputHint:
            dismissedInputDeniedNotice = true
            session.clearInputNotice()
        case .inputDiscarded:
            session.clearInputNotice()
        case .closeDenied, .terminationUnconfirmed:
            session.clearCloseOutcome()
        case .removalFailed:
            break
        }
    }

    private func presentFontHUD() {
        showingFontSizeHUD = true
        fontHUDDismissTask?.cancel()
        fontHUDDismissTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(800))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            showingFontSizeHUD = false
        }
    }
}
