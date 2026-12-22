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
    let onRequestForget: (Bool) async -> TerminalForgetOutcome
    let onRequestReconnectAsNew: () async -> Void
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
    @State private var dismissedCloseNotice = false
    @State private var dismissedInputDeniedNotice = false
    @State private var showingCheckpointDetail = false
    @State private var showingRestoreGapDetail = false
    @State private var confirmationSpec: TerminalLifecycleConfirmationSpec?

    private var presentation: TerminalSessionHeaderPresentation {
        TerminalSessionHeaderPresentation.make(
            from: session,
            closeFeedbackFallback: presentationState.closeFeedback(for: session.id),
            dismissedCloseNotice: dismissedCloseNotice,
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

                if let port = session.state.detectedLocalhostPort,
                   port != dismissedPortBannerPort,
                   !isEndedLink,
                   !session.state.isHistoryOnly {
                    localhostPortBanner(port: port)
                }

                TerminalSessionHeaderBar(
                    presentation: presentation,
                    sessionTitle: session.title,
                    routeSource: session.routeSource,
                    compactPane: compactPane,
                    onRequestControl: { Task { _ = await session.requestControl() } },
                    onReconnectNow: { session.reconnectNow() },
                    onReconnectAsNew: { Task { await onRequestReconnectAsNew() } },
                    onOpenCheckpointDetail: { showingCheckpointDetail = true },
                    onDetach: { Task { await onRequestDetach() } },
                    onRequestClose: { handleRequestClose() },
                    onRequestForget: { handleRequestForget() }
                )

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
                        onToggleSearch: { toggleSearchBar() },
                        onCopySelection: { copyCurrentSelection() },
                        onReconnectAsNew: { Task { await onRequestReconnectAsNew() } }
                    )
                }
            }

            if showingFontSizeHUD || previewShowFontHUD {
                fontSizeHUD
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(TerminalMotion.statusFade(reduceMotion: reduceMotion), value: showingFontSizeHUD)
        .task(id: DeferredAttachTaskID(
            sessionID: session.id,
            isVisible: isVisible,
            isAwaitingDeferredAttach: session.isAwaitingDeferredAttach
        )) {
            if isVisible && session.isAwaitingDeferredAttach {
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
        .onChange(of: session.lastCloseOutcome) { _, _ in dismissedCloseNotice = false }
        .onChange(of: presentationState.closeFeedback(for: session.id)) { _, _ in dismissedCloseNotice = false }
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
        .terminalLifecycleConfirmation($confirmationSpec) { action in
            handleConfirmationAction(action)
        }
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

    private func localhostPortBanner(port: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .accessibilityHidden(true)
            Text("检测到本地服务 :\(port)")
                .font(MobileType.captionStrong)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                presentationState.dispatch(.openPortForward(port: port), to: session.id)
            } label: {
                Text("转发预览")
                    .font(MobileType.captionStrong)
                    .padding(.horizontal, 12)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .background(MobilePalette.ctaFill, in: Capsule())
                    .foregroundStyle(MobilePalette.ctaForeground)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())

            Button {
                dismissedPortBannerPort = port
            } label: {
                Image(systemName: "xmark")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.muted)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭端口转发提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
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

    private var fontSizeHUD: some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(formattedFontSize(session.effectiveFontSize)) pt")
                .font(MobileType.tileMetric)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
            if abs(session.temporaryFontSizeOffset) >= 0.25 {
                let sign = session.temporaryFontSizeOffset > 0 ? "+" : "-"
                Text(verbatim: "临时缩放 \(sign)\(formattedFontSize(abs(session.temporaryFontSizeOffset))) pt")
                    .font(MobileType.captionStrong)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(MobilePalette.surface.opacity(0.94), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(MobilePalette.strongLine, lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
    }

    private func handlePresentationEvent(_ event: MobileTerminalPresentationEvent) {
        switch event.kind {
        case .toggleSearch:
            toggleSearchBar()
        case .openTextSnapshot:
            presentationState.dispatch(.openTextSnapshot, to: session.id)
        case .openSnippets(let parameterSnippet):
            presentationState.dispatch(.openSnippets(parameterSnippet: parameterSnippet), to: session.id)
        case .openPortForward(let port):
            presentationState.dispatch(.openPortForward(port: port), to: session.id)
        }
        session.consumePresentationEvent(id: event.id)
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

    private func handleRequestClose() {
        dismissedCloseNotice = false
        Task {
            if let spec = await TerminalSessionLifecycleRouter.performClose(
                for: session,
                presentation: presentation,
                presentationState: presentationState,
                onDetach: onRequestDetach,
                onForget: onRequestForget
            ) {
                confirmationSpec = spec
            }
        }
    }

    private func handleRequestForget() {
        confirmationSpec = TerminalSessionLifecycleRouter.forgetConfirmationSpec(for: session, presentation: presentation)
    }

    private func handleConfirmationAction(_ action: TerminalLifecycleConfirmationSpec.ActionKind) {
        switch action {
        case .confirmCloseAndTerminate, .forgetAndTerminate:
            dismissedCloseNotice = false
            Task {
                let outcome = await onRequestForget(true)
                presentationState.recordCloseFeedback(outcome, for: session.id)
            }
        case .forgetHistoryOnly, .forgetEndedHistory:
            Task {
                let outcome = await onRequestForget(false)
                presentationState.recordCloseFeedback(outcome, for: session.id)
            }
        case .confirmTerminateRemote, .confirmRevokeShare, .cancel:
            break
        }
    }

    private func handleNoticePrimaryAction(_ kind: TerminalSessionNotice.Kind) {
        switch kind {
        case .removalFailed:
            Task {
                let outcome = await onRequestForget(false)
                presentationState.recordCloseFeedback(outcome, for: session.id)
            }
        case .terminationUnconfirmed:
            confirmationSpec = .forgetHistoryOnly(title: session.title)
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
            dismissedCloseNotice = true
            presentationState.clearCloseFeedback(for: session.id)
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

    private func formattedFontSize(_ size: CGFloat) -> String {
        let rounded = (size * 2).rounded() / 2
        if abs(rounded.rounded() - rounded) < 0.05 {
            return String(Int(rounded.rounded()))
        }
        return String(format: "%.1f", rounded)
    }
}
